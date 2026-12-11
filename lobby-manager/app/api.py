"""Rutas HTTP, todas bajo /api/ (Traefik no recorta el prefijo).

El Lobby no emite sesiones: las emite Auth (POST /auth/guest, /auth/login, /auth/register).
Aquí solo se verifican, y el jugador se crea la primera vez que llega con una sesión válida.
"""

from __future__ import annotations

import asyncio
import contextlib
import logging
from collections.abc import AsyncIterator
from typing import Annotated

import anyio
from fastapi import APIRouter, Depends, Query, Request, Response
from fastapi.responses import StreamingResponse
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer

from . import errors, security
from .events import RESYNC, format_sse
from .modes import DEFAULT_MODE
from .schemas import (
    ChangeLobbyModeIn,
    CreateLobbyIn,
    ErrorOut,
    JoinByCodeIn,
    Lobby,
    LobbySummary,
    MeOut,
    Player,
)
from .service import LobbyService, game_starting_event, lobby_event

public = APIRouter(prefix="/api")

log = logging.getLogger(__name__)
bearer = HTTPBearer(auto_error=False, description="Token de sesión emitido por Auth (POST /auth/guest o /auth/login).")


def _error(*statuses: int) -> dict:
    return {status: {"model": ErrorOut} for status in statuses}


def get_service(request: Request) -> LobbyService:
    return request.app.state.service


Service = Annotated[LobbyService, Depends(get_service)]


async def _player_from(request: Request, token: str | None) -> Player:
    if not token:
        raise errors.invalid_session()
    session = security.read_session_token(request.app.state.settings, token)
    player = await request.app.state.service.resolve_player(session)
    if player is None:
        raise errors.invalid_session()
    return player


async def current_player(
    request: Request, credentials: Annotated[HTTPAuthorizationCredentials | None, Depends(bearer)]
) -> Player:
    return await _player_from(request, credentials.credentials if credentials else None)


async def current_player_sse(
    request: Request,
    credentials: Annotated[HTTPAuthorizationCredentials | None, Depends(bearer)],
    token: Annotated[
        str | None, Query(description="Token de sesión. EventSource no permite enviar cabeceras.")
    ] = None,
) -> Player:
    return await _player_from(request, credentials.credentials if credentials else token)


CurrentPlayer = Annotated[Player, Depends(current_player)]


# --- sesión (RF-01) ----------------------------------------------------------


@public.get("/session", tags=["sesión"], responses=_error(401))
async def get_session(player: CurrentPlayer, service: Service) -> MeOut:
    """Quién soy y en qué sala estoy.

    Los clientes la llaman después de recibir la sesión de Auth: el `player` de aquí es el que
    aparece en las salas. También sirve para restaurar la pantalla tras recargar la página.
    """
    return MeOut(player=player, lobby=await service.current_lobby(player.id))


# --- salas (RF-02 a RF-09) ---------------------------------------------------


@public.get("/lobbies", tags=["salas"], responses=_error(401))
async def list_lobbies(player: CurrentPlayer, service: Service) -> list[LobbySummary]:
    """Las 50 salas en espera más recientes, con su código y cantidad de jugadores. Las llenas traen playerCount == maxPlayers."""
    return await service.list_lobbies()


@public.post("/lobbies", status_code=201, tags=["salas"], responses=_error(401, 409, 422))
async def create_lobby(player: CurrentPlayer, service: Service, body: CreateLobbyIn | None = None) -> Lobby:
    """Crea una sala del modo elegido y deja al jugador dentro.

    El cuerpo es opcional: sin él la sala es CLASSIC. No hay tope de salas.
    """
    return await service.create_lobby(player, body.mode if body else DEFAULT_MODE)


@public.post("/lobbies/join", tags=["salas"], responses=_error(401, 404, 409))
async def join_by_code(body: JoinByCodeIn, player: CurrentPlayer, service: Service) -> Lobby:
    """Entra a una sala escribiendo su código (no distingue mayúsculas)."""
    return await service.join_lobby(player, code=body.code)


@public.get("/lobbies/{lobby_id}", tags=["salas"], responses=_error(401, 404))
async def get_lobby(lobby_id: str, player: CurrentPlayer, service: Service) -> Lobby:
    """Estado de la sala. Si la partida ya inició y eres jugador, `game` trae tu acceso al WebSocket."""
    return await service.get_lobby(lobby_id, viewer=player.id)


@public.post("/lobbies/{lobby_id}/join", tags=["salas"], responses=_error(401, 404, 409))
async def join_lobby(lobby_id: str, player: CurrentPlayer, service: Service) -> Lobby:
    """Entra a una sala de la lista. 409 `lobby_full`, `lobby_started` o `already_in_lobby`."""
    return await service.join_lobby(player, lobby_id=lobby_id)


@public.post("/lobbies/{lobby_id}/leave", status_code=204, tags=["salas"], responses=_error(401, 403, 404, 409))
async def leave_lobby(lobby_id: str, player: CurrentPlayer, service: Service) -> Response:
    """Sale de la sala antes de que inicie la partida. La sala se elimina si queda vacía."""
    await service.leave_lobby(player.id, lobby_id)
    return Response(status_code=204)


@public.post("/lobbies/{lobby_id}/mode", tags=["salas"], responses=_error(401, 403, 404, 409))
async def change_lobby_mode(
    lobby_id: str,
    body: ChangeLobbyModeIn,
    player: CurrentPlayer,
    service: Service,
) -> Lobby:
    """Cambia el modo de una sala antes de iniciarla. Solo puede hacerlo el anfitrión."""
    return await service.change_lobby_mode(player.id, lobby_id, body.mode)


@public.post("/lobbies/{lobby_id}/start", tags=["salas"], responses=_error(401, 403, 404, 409, 502))
async def start_game(lobby_id: str, player: CurrentPlayer, service: Service) -> Lobby:
    """Inicia la partida. Cualquier jugador de la sala puede hacerlo cuando hay `minPlayers` (4 en CLASSIC, 2 en CHAMELEON).

    Los demás se enteran por el evento SSE `game_starting`, que trae el token de cada uno.
    """
    return await service.start_game(player, lobby_id)


@public.get(
    "/lobbies/{lobby_id}/events",
    tags=["salas"],
    response_class=StreamingResponse,
    responses={
        200: {"content": {"text/event-stream": {}}, "description": "Eventos `lobby`, `game_starting` y `lobby_closed`."},
        **_error(401, 403, 404),
    },
)
async def lobby_events(
    lobby_id: str, request: Request, player: Annotated[Player, Depends(current_player_sse)], service: Service
) -> StreamingResponse:
    """Sala de espera en tiempo real (SSE). Solo para jugadores de la sala.

    Al conectar llega el estado actual, así que reconectar nunca pierde información.
    """
    lobby = await service.get_lobby(lobby_id, viewer=player.id)
    if all(p.id != player.id for p in lobby.players):
        raise errors.not_in_lobby()
    return StreamingResponse(
        _event_stream(request, lobby_id, player.id),
        media_type="text/event-stream",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )


async def _snapshot(service: LobbyService, lobby_id: str, player_id: str) -> tuple[list[str], bool]:
    """Foto actual de la sala como eventos SSE, y si el stream debe terminar."""
    try:
        lobby = await service.get_lobby(lobby_id, viewer=player_id)
    except errors.ApiError:
        return [], True
    out = [format_sse("lobby", lobby_event(lobby))]
    if lobby.game is not None:
        out.append(format_sse("game_starting", game_starting_event(lobby_id, lobby.game)))
    if lobby.status == "CLOSED":
        out.append(format_sse("lobby_closed", {"lobbyId": lobby_id, "reason": "finished"}))
        return out, True
    if all(p.id != player_id for p in lobby.players):
        return [], True  # salió o lo sacaron y el cierre no llegó por el fanout
    return out, False


async def _event_stream(request: Request, lobby_id: str, player_id: str) -> AsyncIterator[str]:
    service: LobbyService = request.app.state.service
    events = request.app.state.events
    settings = request.app.state.settings
    # Cada latido mantiene viva la conexión, renueva la presencia y reenvía la foto de la sala (repara
    # cualquier evento que el fanout haya perdido). Debe caber dos veces en el plazo de gracia.
    beat = min(settings.sse_keepalive_s, settings.presence_grace_s / 2)

    # Primero suscribirse y después leer: así ningún cambio cae entre la foto inicial y el stream.
    sub = events.subscribe(lobby_id, player_id)
    try:
        await service.touch_presence(lobby_id, player_id)
        snapshot, done = await _snapshot(service, lobby_id, player_id)
        for chunk in snapshot:
            yield chunk
        if done:
            return
        loop = asyncio.get_running_loop()
        next_beat = loop.time() + beat
        while True:
            try:
                item = await asyncio.wait_for(sub.queue.get(), timeout=max(0, next_beat - loop.time()))
            except TimeoutError:
                # Plazo fijo y no "beat sin eventos": una sala con mucho movimiento también renueva la presencia.
                next_beat = loop.time() + beat
                item = RESYNC
                try:
                    await service.touch_presence(lobby_id, player_id)
                except Exception as exc:
                    # Un corte breve de la BD no debe tumbar todos los streams: se reintenta en el próximo latido.
                    log.warning("Latido SSE sin BD (%r)", exc)
                    yield ": ping\n\n"
                    continue
            if item is None:
                return
            if item == RESYNC:
                snapshot, done = await _snapshot(service, lobby_id, player_id)
                for chunk in snapshot:
                    yield chunk
                if done:
                    return
                continue
            yield format_sse(*item)
    finally:
        events.unsubscribe(sub)
        # La gracia cuenta desde que se cerró el stream, no desde el último latido. Blindado: el
        # cierre llega como cancelación.
        with anyio.move_on_after(2, shield=True), contextlib.suppress(Exception):
            await service.touch_presence(lobby_id, player_id)
