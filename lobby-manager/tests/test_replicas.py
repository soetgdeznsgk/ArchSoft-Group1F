"""Varias réplicas detrás de lobby-lb: los eventos y la presencia no dependen de la réplica.

Un fanout falso hace de exchange lobby.sse de RabbitMQ (docs/p4/escalamiento-horizontal.md).
"""

from __future__ import annotations

import json
from dataclasses import replace

from app.events import RESYNC, LobbyEvents

from .conftest import make_settings, running


class FakeFanout:
    """Entrega cada mensaje a todas las réplicas, serializado como viajaría por RabbitMQ."""

    def __init__(self) -> None:
        self.replicas: list[LobbyEvents] = []
        self.down = False

    def attach(self, events: LobbyEvents) -> LobbyEvents:
        events.fanout = self
        self.replicas.append(events)
        return events

    async def publish(self, message: dict) -> None:
        if self.down:
            raise ConnectionError("broker caído")
        for events in self.replicas:
            events.deliver(json.loads(json.dumps(message)))


def two_replicas() -> tuple[FakeFanout, LobbyEvents, LobbyEvents]:
    fanout = FakeFanout()
    build = lambda lobby, game, mode, player: {"gameId": game, "for": player}  # noqa: E731
    return fanout, fanout.attach(LobbyEvents(build)), fanout.attach(LobbyEvents(build))


async def test_un_evento_publicado_en_una_replica_llega_a_los_streams_de_todas():
    _, a, b = two_replicas()
    on_a, on_b, other_lobby = a.subscribe("l1", "p1"), b.subscribe("l1", "p2"), b.subscribe("l2", "p3")

    await a.publish("l1", "lobby", {"n": 1})

    assert on_a.queue.get_nowait() == ("lobby", {"n": 1})
    assert on_b.queue.get_nowait() == ("lobby", {"n": 1})
    assert other_lobby.queue.empty()


async def test_cada_replica_firma_el_inicio_de_partida_de_sus_propios_jugadores():
    _, a, b = two_replicas()
    on_a, on_b = a.subscribe("l1", "p1"), b.subscribe("l1", "p2")

    await b.game_starting("l1", "g1", "CLASSIC")

    assert on_a.queue.get_nowait() == ("game_starting", {"gameId": "g1", "for": "p1"})
    assert on_b.queue.get_nowait() == ("game_starting", {"gameId": "g1", "for": "p2"})


async def test_cerrar_termina_los_streams_en_cualquier_replica():
    _, a, b = two_replicas()
    ana, beto = a.subscribe("l1", "p1"), b.subscribe("l1", "p2")

    await b.close("l1", "p1")
    assert ana.queue.get_nowait() is None and beto.queue.empty()

    await a.close("l1")
    assert beto.queue.get_nowait() is None


async def test_con_el_broker_caido_el_evento_llega_al_menos_a_la_replica_local():
    fanout, a, b = two_replicas()
    on_a, on_b = a.subscribe("l1", "p1"), b.subscribe("l1", "p2")
    fanout.down = True

    await a.publish("l1", "lobby", {"n": 1})

    assert on_a.queue.get_nowait() == ("lobby", {"n": 1})
    assert on_b.queue.empty()
    b.resync()  # al reconectar, cada stream reenvía la foto de su sala
    assert on_b.queue.get_nowait() == RESYNC


async def test_dos_replicas_reales_comparten_los_eventos():
    # Latido de 15 s (por defecto): lo que llega antes solo pudo venir por el fanout.
    async with running(make_settings()) as a, running(make_settings()) as b:
        fanout = FakeFanout()
        fanout.attach(a.app.state.events)
        fanout.attach(b.app.state.events)
        lobby, (ana,) = await a.lobby_with(1)
        caro = await b.login("Caro")

        async with a.events(ana, lobby["id"]) as stream:
            await stream.next()
            # Ana escucha en la réplica A y Caro entra por la B.
            assert (await b.client.post(f"/api/lobbies/{lobby['id']}/join", headers=caro.headers)).status_code == 200
            name, data = await stream.next(timeout=2)
            assert name == "lobby" and [p["id"] for p in data["players"]] == [ana.id, caro.id]


async def test_dos_replicas_reales_comparten_la_presencia():
    settings = replace(make_settings(), presence_grace_s=0.3)
    async with running(settings) as a, running(settings) as b:
        fanout = FakeFanout()
        fanout.attach(a.app.state.events)
        fanout.attach(b.app.state.events)
        lobby, (ana, beto) = await a.lobby_with(2)

        async with a.events(ana, lobby["id"]) as stream:
            await stream.next()
            # Beto abre la sala de espera en la B y cierra la página: lo saca cualquier réplica,
            # y Ana no sale aunque su stream esté en otra réplica que la de la limpieza.
            async with b.events(beto, lobby["id"]) as beto_stream:
                await beto_stream.next()
            await stream.until_players([ana.id])
