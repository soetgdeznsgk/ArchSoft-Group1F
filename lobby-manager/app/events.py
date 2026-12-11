"""Difusión de los eventos de sala hacia los clientes SSE.

El servicio corre con varias réplicas detrás de lobby-lb (docs/p4/load-balancer.md): el SSE de un
jugador puede estar en una réplica y la petición que cambia la sala en otra. Por eso cada evento
sale por el fanout lobby.sse de RabbitMQ y cada réplica lo entrega a los streams que tiene abiertos.
Sin fanout (pruebas, desarrollo sin RabbitMQ) se entrega directo en el proceso.
"""

from __future__ import annotations

import asyncio
import json
import logging
from collections.abc import Callable
from typing import Any, Protocol

log = logging.getLogger("lobby.events")

Event = tuple[str, Any]
# Marca en la cola de un stream: volver a enviar la foto de la sala (se perdieron eventos).
RESYNC: Event = ("__resync__", None)


def format_sse(event: str, data: Any) -> str:
    return f"event: {event}\ndata: {json.dumps(data, ensure_ascii=False)}\n\n"


class Fanout(Protocol):
    async def publish(self, message: dict[str, Any]) -> None: ...


class Subscription:
    def __init__(self, lobby_id: str, player_id: str) -> None:
        self.lobby_id = lobby_id
        self.player_id = player_id
        # None es la señal de cierre del stream.
        self.queue: asyncio.Queue[Event | None] = asyncio.Queue()


class LobbyEvents:
    def __init__(self, game_starting_for: Callable[[str, str, str, str], Any]) -> None:
        # (lobby_id, game_id, mode, player_id) -> datos de game_starting. Cada réplica firma el
        # token de partida de sus propios suscriptores: el token nunca viaja por el broker.
        self._game_starting_for = game_starting_for
        self.fanout: Fanout | None = None
        self._subs: dict[str, set[Subscription]] = {}

    def subscribe(self, lobby_id: str, player_id: str) -> Subscription:
        sub = Subscription(lobby_id, player_id)
        self._subs.setdefault(lobby_id, set()).add(sub)
        return sub

    def unsubscribe(self, sub: Subscription) -> None:
        subs = self._subs.get(sub.lobby_id)
        if subs is not None:
            subs.discard(sub)
            if not subs:
                del self._subs[sub.lobby_id]

    async def publish(self, lobby_id: str, event: str, data: Any) -> None:
        await self._send({"lobbyId": lobby_id, "event": event, "data": data})

    async def game_starting(self, lobby_id: str, game_id: str, mode: str) -> None:
        await self._send({"lobbyId": lobby_id, "event": "game_starting", "gameId": game_id, "mode": mode})

    async def close(self, lobby_id: str, player_id: str | None = None) -> None:
        """Termina los streams de la sala, o solo los de un jugador, en todas las réplicas."""
        await self._send({"lobbyId": lobby_id, "close": True, "playerId": player_id})

    def deliver(self, message: dict[str, Any]) -> None:
        """Entrega un evento a los streams de esta réplica. Lo llama el consumidor del fanout."""
        lobby_id = message["lobbyId"]
        for sub in self._subs.get(lobby_id, ()):
            if message.get("close"):
                if message.get("playerId") in (None, sub.player_id):
                    sub.queue.put_nowait(None)
            elif message["event"] == "game_starting":
                data = self._game_starting_for(lobby_id, message["gameId"], message["mode"], sub.player_id)
                sub.queue.put_nowait(("game_starting", data))
            else:
                sub.queue.put_nowait((message["event"], message["data"]))

    def resync(self) -> None:
        """Pide a cada stream local que reenvíe la foto de su sala (el fanout se reconectó)."""
        for subs in self._subs.values():
            for sub in subs:
                sub.queue.put_nowait(RESYNC)

    def aclose(self) -> None:
        for subs in self._subs.values():
            for sub in subs:
                sub.queue.put_nowait(None)

    async def _send(self, message: dict[str, Any]) -> None:
        if self.fanout is not None:
            try:
                await self.fanout.publish(message)
                return
            except Exception as exc:
                # El cambio ya está en la BD: los streams de otras réplicas lo verán en su próximo latido (foto de la sala).
                log.warning("Fanout no disponible (%r); el evento solo llega a esta réplica", exc)
        self.deliver(message)
