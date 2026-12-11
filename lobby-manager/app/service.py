"""Operaciones de sala.

Cada operación es una transacción. Las que compiten por la misma sala la bloquean con
SELECT ... FOR UPDATE, así que se aplican una a una aunque lleguen a réplicas distintas.
Los eventos SSE se publican después del commit, nunca dentro de la transacción.
"""

from __future__ import annotations

import json
import logging
import secrets
from collections.abc import Awaitable, Callable
from typing import Any

import asyncpg

from . import errors, security
from .config import Settings
from .events import LobbyEvents
from .game_client import GameLogicClient, GameServiceError
from .modes import DEFAULT_MODE, GameMode, player_limits
from .schemas import GameAccess, Lobby, LobbyPlayer, LobbySummary, Player, ResultIn, ResultOut

log = logging.getLogger("lobby.service")

# Sin 0/O ni 1/I/L, que se confunden al dictar el código.
CODE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
CODE_LENGTH = 6


LOBBY_LIST_LIMIT = 50


def _new_id(prefix: str) -> str:
    return f"{prefix}_{secrets.token_hex(6)}"


def _new_code() -> str:
    return "".join(secrets.choice(CODE_ALPHABET) for _ in range(CODE_LENGTH))


def lobby_event(lobby: Lobby) -> dict[str, Any]:
    """Estado de la sala tal como se difunde a todos: nunca lleva el token de nadie."""
    return lobby.model_copy(update={"game": None}).model_dump(mode="json", by_alias=True)


def game_starting_event(lobby_id: str, access: GameAccess) -> dict[str, Any]:
    return {"lobbyId": lobby_id, **access.model_dump(by_alias=True)}


def game_access(settings: Settings, game_id: str, player_id: str, mode: GameMode) -> GameAccess:
    return GameAccess(
        game_id=game_id,
        mode=mode,
        ws_path=f"/ws/games/{game_id}",
        token=security.issue_game_token(settings, game_id, player_id),
    )


def game_starting_for(settings: Settings, lobby_id: str, game_id: str, mode: GameMode, player_id: str) -> dict[str, Any]:
    return game_starting_event(lobby_id, game_access(settings, game_id, player_id, mode))


class LobbyService:
    def __init__(
        self, pool: asyncpg.Pool, settings: Settings, events: LobbyEvents, game_client: GameLogicClient
    ) -> None:
        self._pool = pool
        self._settings = settings
        self._events = events
        self._game_client = game_client

    # --- jugadores -----------------------------------------------------------

    async def resolve_player(self, session: security.Session) -> Player | None:
        """Jugador de una sesión emitida por Auth. Se crea la primera vez que el Lobby lo ve.

        Las cuentas se buscan por `accountId`: así una cuenta creada antes de que Auth emitiera
        las sesiones conserva su jugador. Un invitado nunca puede tomar el jugador de una cuenta.
        """
        if session.account_id is None:
            lookup = "SELECT id, nickname, account_id FROM players WHERE id = $1"
            key = session.player_id
        else:
            lookup = "SELECT id, nickname, account_id FROM players WHERE account_id = $1"
            key = session.account_id
        row = await self._pool.fetchrow(lookup, key)
        if row is None:
            await self._pool.execute(
                "INSERT INTO players (id, nickname, account_id) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING",
                session.player_id,
                session.nickname,
                session.account_id,
            )
            row = await self._pool.fetchrow(lookup, key)
        if row is None or row["account_id"] != session.account_id:
            return None
        return Player(id=row["id"], nickname=row["nickname"])

    async def current_lobby(self, player_id: str) -> Lobby | None:
        async with self._pool.acquire() as conn:
            lobby_id = await self._active_lobby_of(conn, player_id)
            return await self._read_lobby(conn, lobby_id, viewer=player_id) if lobby_id else None

    # --- salas ---------------------------------------------------------------

    async def list_lobbies(self) -> list[LobbySummary]:
        # Sin tope de salas la lista no tiene fin: solo las LOBBY_LIST_LIMIT más recientes, de la más
        # antigua a la más nueva. A cualquier otra se entra por código.
        rows = await self._pool.fetch(
            """
            SELECT * FROM (
                SELECT l.id, l.code, l.mode, l.created_at,
                       (SELECT count(*) FROM lobby_players lp WHERE lp.lobby_id = l.id) AS player_count
                FROM lobbies l
                WHERE l.status = 'WAITING'
                ORDER BY l.created_at DESC
                LIMIT $1
            ) recent
            ORDER BY created_at
            """,
            LOBBY_LIST_LIMIT,
        )
        summaries = []
        for r in rows:
            min_players, max_players = player_limits(self._settings, r["mode"])
            summaries.append(
                LobbySummary(
                    id=r["id"],
                    code=r["code"],
                    mode=r["mode"],
                    player_count=r["player_count"],
                    min_players=min_players,
                    max_players=max_players,
                    created_at=r["created_at"],
                )
            )
        return summaries

    async def get_lobby(self, lobby_id: str, viewer: str) -> Lobby:
        async with self._pool.acquire() as conn:
            lobby = await self._read_lobby(conn, lobby_id, viewer=viewer)
        if lobby is None:
            raise errors.lobby_not_found()
        return lobby

    async def create_lobby(self, player: Player, mode: GameMode = DEFAULT_MODE) -> Lobby:
        async with self._pool.acquire() as conn, conn.transaction():
            if await self._lock_player(conn, player.id):
                raise errors.already_in_lobby()
            lobby_id = _new_id("l")
            while True:
                try:
                    # Savepoint: si otra réplica tomó el mismo código a la vez, solo se reintenta el INSERT.
                    async with conn.transaction():
                        await conn.execute(
                            "INSERT INTO lobbies (id, code, mode) VALUES ($1, $2, $3)", lobby_id, _new_code(), mode
                        )
                    break
                except asyncpg.UniqueViolationError:
                    continue
            await conn.execute(
                "INSERT INTO lobby_players (lobby_id, player_id, seat) VALUES ($1, $2, 0)", lobby_id, player.id
            )
            return await self._read_lobby(conn, lobby_id, viewer=player.id)

    async def join_lobby(self, player: Player, *, lobby_id: str | None = None, code: str | None = None) -> Lobby:
        async with self._pool.acquire() as conn, conn.transaction():
            current = await self._lock_player(conn, player.id)
            # FOR UPDATE: quien llegue después espera aquí y cuenta los cupos con el estado ya actualizado.
            if code is not None:
                row = await conn.fetchrow(
                    "SELECT id, status, mode FROM lobbies WHERE code = $1 AND status <> 'CLOSED' FOR UPDATE",
                    code.strip().upper(),
                )
            else:
                row = await conn.fetchrow(
                    "SELECT id, status, mode FROM lobbies WHERE id = $1 AND status <> 'CLOSED' FOR UPDATE", lobby_id
                )
            if row is None:
                raise errors.lobby_not_found(by_code=code is not None)
            lobby_id = row["id"]

            if current == lobby_id:  # repetir el ingreso no es un error
                return await self._read_lobby(conn, lobby_id, viewer=player.id)
            if current is not None:
                raise errors.already_in_lobby()
            if row["status"] != "WAITING":
                raise errors.lobby_started()
            seats = [r["seat"] for r in await conn.fetch("SELECT seat FROM lobby_players WHERE lobby_id = $1", lobby_id)]
            if len(seats) >= player_limits(self._settings, row["mode"])[1]:
                raise errors.lobby_full()
            await conn.execute(
                "INSERT INTO lobby_players (lobby_id, player_id, seat) VALUES ($1, $2, $3)",
                lobby_id,
                player.id,
                max(seats, default=-1) + 1,
            )
            lobby = await self._read_lobby(conn, lobby_id, viewer=player.id)

        await self._events.publish(lobby_id, "lobby", lobby_event(lobby))
        return lobby

    async def change_lobby_mode(self, player_id: str, lobby_id: str, mode: str) -> Lobby:
        async with self._pool.acquire() as conn, conn.transaction():
            row = await conn.fetchrow(
                "SELECT status, mode FROM lobbies WHERE id = $1 AND status <> 'CLOSED' FOR UPDATE",
                lobby_id,
            )
            if row is None:
                raise errors.lobby_not_found()
            if row["status"] != "WAITING":
                raise errors.lobby_started()

            members = await conn.fetch(
                "SELECT player_id, seat FROM lobby_players WHERE lobby_id = $1 ORDER BY seat",
                lobby_id,
            )
            if not members or members[0]["player_id"] != player_id:
                raise errors.only_host_can_change_mode()

            await conn.execute("UPDATE lobbies SET mode = $2 WHERE id = $1", lobby_id, mode)
            lobby = await self._read_lobby(conn, lobby_id, viewer=player_id)

        await self._events.publish(lobby_id, "lobby", lobby_event(lobby))
        return lobby

    async def leave_lobby(self, player_id: str, lobby_id: str, absent_for_s: float | None = None) -> None:
        """absent_for_s: solo sale si sigue ausente (last_seen vencido), revisado bajo el candado de la sala."""
        async with self._pool.acquire() as conn, conn.transaction():
            row = await conn.fetchrow("SELECT status FROM lobbies WHERE id = $1 FOR UPDATE", lobby_id)
            if row is None:
                raise errors.lobby_not_found()
            is_member = await conn.fetchval(
                """
                SELECT 1 FROM lobby_players WHERE lobby_id = $1 AND player_id = $2
                  AND ($3::float8 IS NULL OR last_seen < now() - make_interval(secs => $3::float8))
                """,
                lobby_id,
                player_id,
                absent_for_s,
            )
            if not is_member:
                raise errors.not_in_lobby()
            if row["status"] != "WAITING":
                raise errors.lobby_started()
            await conn.execute(
                "DELETE FROM lobby_players WHERE lobby_id = $1 AND player_id = $2", lobby_id, player_id
            )
            remaining = await conn.fetchval("SELECT count(*) FROM lobby_players WHERE lobby_id = $1", lobby_id)
            if remaining == 0:
                await conn.execute("DELETE FROM lobbies WHERE id = $1", lobby_id)
                lobby = None
            else:
                lobby = await self._read_lobby(conn, lobby_id)

        await self._events.close(lobby_id, player_id)
        if lobby is not None:
            await self._events.publish(lobby_id, "lobby", lobby_event(lobby))

    async def auto_leave(self, lobby_id: str, player_id: str) -> None:
        """Saca de la sala de espera a un jugador que cerró la página sin salir."""
        try:
            await self.leave_lobby(player_id, lobby_id, absent_for_s=self._settings.presence_grace_s)
            log.info("Jugador %s retirado de la sala %s por ausencia", player_id, lobby_id)
        except errors.ApiError:
            pass  # ya salió, volvió, la sala ya no existe o la partida inició

    async def start_game(self, player: Player, lobby_id: str) -> Lobby:
        async with self._pool.acquire() as conn, conn.transaction():
            row = await conn.fetchrow(
                "SELECT status FROM lobbies WHERE id = $1 AND status <> 'CLOSED' FOR UPDATE", lobby_id
            )
            if row is None:
                raise errors.lobby_not_found()
            lobby = await self._read_lobby(conn, lobby_id, viewer=player.id)
            if all(p.id != player.id for p in lobby.players):
                raise errors.not_in_lobby()
            if row["status"] == "IN_GAME":  # otro jugador la inició primero
                return lobby
            missing = lobby.min_players - len(lobby.players)
            if missing > 0:
                raise errors.not_enough_players(missing)

            # La llamada a Go va dentro de la transacción: si falla, o si este proceso se cae,
            # la sala sigue en WAITING y nadie pudo entrar ni salir mientras tanto.
            game_id = _new_id("g")
            roster = [{"id": p.id, "name": p.nickname} for p in lobby.players]
            try:
                await self._game_client.create_game(game_id, lobby_id, roster, lobby.mode)
            except GameServiceError:
                raise errors.game_service_unavailable() from None
            await conn.execute(
                "UPDATE lobbies SET status = 'IN_GAME', game_id = $2, started_at = now() WHERE id = $1",
                lobby_id,
                game_id,
            )
            lobby = await self._read_lobby(conn, lobby_id, viewer=player.id)

        await self._events.publish(lobby_id, "lobby", lobby_event(lobby))
        await self._events.game_starting(lobby_id, game_id, lobby.mode)
        return lobby

    # --- resultado -----------------------------------------------------------

    async def record_result(self, lobby_id: str, result: ResultIn) -> ResultOut:
        winners = result.winners or ([result.winner_id] if result.winner_id else [])
        winner_id = result.winner_id or (winners[0] if len(winners) == 1 else None)

        async with self._pool.acquire() as conn, conn.transaction():
            row = await conn.fetchrow("SELECT status, game_id FROM lobbies WHERE id = $1 FOR UPDATE", lobby_id)
            if row is None:
                raise errors.lobby_not_found()
            if row["game_id"] != result.game_id:
                raise errors.game_mismatch()
            roster = {
                r["player_id"]
                for r in await conn.fetch("SELECT player_id FROM lobby_players WHERE lobby_id = $1", lobby_id)
            }
            unknown = sorted(set(winners) - roster)
            if unknown:
                raise errors.invalid_result(f"Ganador que no pertenece a la sala: {', '.join(unknown)}")

            # ON CONFLICT DO NOTHING: un reintento de Go no crea un segundo registro (RNF-04).
            recorded = await conn.fetchval(
                """
                INSERT INTO game_results (game_id, lobby_id, winner_id, end_reason, payload)
                VALUES ($1, $2, $3, $4, $5::jsonb)
                ON CONFLICT (game_id) DO NOTHING
                RETURNING true
                """,
                result.game_id,
                lobby_id,
                winner_id,
                result.end_reason,
                json.dumps(result.model_dump(by_alias=True)),
            )
            closed_now = row["status"] != "CLOSED"
            if closed_now:
                await conn.execute("UPDATE lobbies SET status = 'CLOSED', closed_at = now() WHERE id = $1", lobby_id)

        if closed_now:
            await self._publish_closed(
                lobby_id,
                {
                    "gameId": result.game_id,
                    "reason": "finished",
                    "winnerId": winner_id,
                    "winners": winners,
                    "endReason": result.end_reason,
                },
            )
        return ResultOut(game_id=result.game_id, lobby_id=lobby_id, recorded=bool(recorded))

    async def publish_pending_results(
        self, publish: Callable[[dict[str, Any]], Awaitable[None]], limit: int = 50
    ) -> int:
        """Publica los game.finished que aún no llegaron al broker (docs/ratings-service.md §3).

        Un resultado por transacción, con SKIP LOCKED: con varias réplicas cada uno lo publica una
        sola, y si publish falla solo ese vuelve a quedar pendiente.
        """
        published = 0
        while published < limit:
            async with self._pool.acquire() as conn, conn.transaction():
                row = await conn.fetchrow(
                    """
                    SELECT r.game_id, r.lobby_id, r.end_reason, r.payload, r.recorded_at, l.mode
                    FROM game_results r JOIN lobbies l ON l.id = r.lobby_id
                    WHERE r.published_at IS NULL
                    ORDER BY r.recorded_at
                    LIMIT 1
                    FOR UPDATE OF r SKIP LOCKED
                    """
                )
                if row is None:
                    break
                await publish(await self._game_finished_event(conn, row))
                await conn.execute("UPDATE game_results SET published_at = now() WHERE game_id = $1", row["game_id"])
            published += 1
        return published

    async def touch_presence(self, lobby_id: str, player_id: str) -> None:
        """Marca que el jugador tiene la sala de espera abierta (lo llama su stream SSE, en cualquier réplica)."""
        await self._pool.execute(
            "UPDATE lobby_players SET last_seen = now() WHERE lobby_id = $1 AND player_id = $2", lobby_id, player_id
        )

    async def leave_absent_players(self) -> int:
        """Saca de las salas en espera a quien cerró su SSE hace más de presence_grace_s sin volver.

        Solo cuenta a quien alguna vez abrió el SSE (last_seen no nulo), como antes con los temporizadores.
        """
        rows = await self._pool.fetch(
            """
            SELECT lp.lobby_id, lp.player_id FROM lobby_players lp
            JOIN lobbies l ON l.id = lp.lobby_id
            WHERE l.status = 'WAITING' AND lp.last_seen < now() - make_interval(secs => $1)
            """,
            float(self._settings.presence_grace_s),
        )
        for row in rows:
            await self.auto_leave(row["lobby_id"], row["player_id"])
        return len(rows)

    async def expire_stale_games(self) -> int:
        """Cierra las salas cuya partida nunca reportó resultado, para que no ocupen cupo."""
        rows = await self._pool.fetch(
            """
            UPDATE lobbies SET status = 'CLOSED', closed_at = now()
            WHERE status = 'IN_GAME' AND started_at < now() - make_interval(secs => $1)
            RETURNING id, game_id
            """,
            float(self._settings.game_ttl_s),
        )
        for row in rows:
            log.warning("Sala %s cerrada: la partida %s no reportó resultado", row["id"], row["game_id"])
            await self._publish_closed(row["id"], {"gameId": row["game_id"], "reason": "expired"})
        return len(rows)

    # --- internos ------------------------------------------------------------

    async def _game_finished_event(self, conn: asyncpg.Connection, row: asyncpg.Record) -> dict[str, Any]:
        result = json.loads(row["payload"])
        standings = result.get("standings") or []
        winners = result.get("winners") or ([result["winnerId"]] if result.get("winnerId") else [])
        players = await conn.fetch(
            "SELECT id, nickname, account_id FROM players WHERE id = ANY($1::text[])",
            [standing["player"] for standing in standings],
        )
        by_id = {player["id"]: player for player in players}
        return {
            "gameId": row["game_id"],
            "lobbyId": row["lobby_id"],
            "mode": row["mode"],
            "endReason": row["end_reason"],
            "finishedAt": row["recorded_at"].isoformat(),
            "winners": winners,
            "players": [
                {
                    "playerId": standing["player"],
                    "accountId": by_id[standing["player"]]["account_id"],
                    "nickname": by_id[standing["player"]]["nickname"],
                    "rank": standing["rank"],
                }
                for standing in standings
                if standing["player"] in by_id
            ],
        }

    async def _publish_closed(self, lobby_id: str, data: dict[str, Any]) -> None:
        await self._events.publish(lobby_id, "lobby_closed", {"lobbyId": lobby_id, **data})
        await self._events.close(lobby_id)

    async def _active_lobby_of(self, conn: asyncpg.Connection, player_id: str) -> str | None:
        return await conn.fetchval(
            """
            SELECT l.id FROM lobby_players lp
            JOIN lobbies l ON l.id = lp.lobby_id
            WHERE lp.player_id = $1 AND l.status <> 'CLOSED'
            """,
            player_id,
        )

    async def _lock_player(self, conn: asyncpg.Connection, player_id: str) -> str | None:
        """Bloquea al jugador y devuelve la sala viva en la que está, si hay alguna.

        El candado impide que dos peticiones simultáneas del mismo jugador lo metan en dos salas.
        """
        await conn.execute("SELECT 1 FROM players WHERE id = $1 FOR UPDATE", player_id)
        return await self._active_lobby_of(conn, player_id)

    async def _read_lobby(self, conn: asyncpg.Connection, lobby_id: str, viewer: str | None = None) -> Lobby | None:
        row = await conn.fetchrow(
            "SELECT id, code, mode, status, game_id, created_at FROM lobbies WHERE id = $1", lobby_id
        )
        if row is None:
            return None
        members = await conn.fetch(
            """
            SELECT p.id, p.nickname, lp.seat FROM lobby_players lp
            JOIN players p ON p.id = lp.player_id
            WHERE lp.lobby_id = $1
            ORDER BY lp.seat
            """,
            lobby_id,
        )
        players = [LobbyPlayer(id=m["id"], nickname=m["nickname"], seat=m["seat"]) for m in members]
        game = None
        if row["status"] == "IN_GAME" and any(p.id == viewer for p in players):
            game = game_access(self._settings, row["game_id"], viewer, row["mode"])
        min_players, max_players = player_limits(self._settings, row["mode"])
        return Lobby(
            id=row["id"],
            code=row["code"],
            mode=row["mode"],
            status=row["status"],
            players=players,
            player_count=len(players),
            min_players=min_players,
            max_players=max_players,
            created_at=row["created_at"],
            game=game,
        )
