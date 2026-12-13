"""El consumidor de game.finished declara sus colas igual que rabbitmq/topology.json.

bololo_mq es un clúster de 3 nodos con colas quorum (docs/p4/cluster_tested.md). RabbitMQ compara los
argumentos de cada redeclaración con los de la cola existente y cierra el canal con
PRECONDITION_FAILED si difieren, así que el consumidor nunca podría conectarse. Estas pruebas
no necesitan RabbitMQ ni PostgreSQL: un canal falso registra lo que el consumidor declara.
"""
from __future__ import annotations

import json
from pathlib import Path

import pytest

from app import consumer
from app.consumer import ResultConsumer

TOPOLOGY = Path(__file__).resolve().parents[2] / "rabbitmq" / "topology.json"


class FakeQueue:
    def __init__(self, name: str) -> None:
        self.name = name
        self.bindings: list[tuple[object, str | None]] = []

    async def bind(self, exchange, routing_key: str | None = None) -> None:
        self.bindings.append((exchange, routing_key))


class FakeChannel:
    def __init__(self) -> None:
        self.queues: dict[str, dict] = {}

    async def set_qos(self, prefetch_count: int) -> None:
        self.prefetch_count = prefetch_count

    async def declare_exchange(self, name: str, kind, durable: bool) -> str:
        return name

    async def declare_queue(self, name: str, durable: bool, arguments: dict | None = None) -> FakeQueue:
        self.queues[name] = {"durable": durable, "arguments": arguments or {}}
        return FakeQueue(name)


class FakeConnection:
    def __init__(self) -> None:
        self.channel_obj = FakeChannel()

    async def channel(self) -> FakeChannel:
        return self.channel_obj


async def declared() -> dict[str, dict]:
    connection = FakeConnection()
    queue = await ResultConsumer._declare_topology(connection)
    assert queue.name == consumer.QUEUE
    assert queue.bindings == [(consumer.EXCHANGE, consumer.ROUTING_KEY)]
    return connection.channel_obj.queues


async def test_las_colas_de_ratings_son_quorum_y_durables():
    queues = await declared()
    assert set(queues) == {consumer.QUEUE, consumer.DEAD_QUEUE}
    for name, queue in queues.items():
        assert queue["durable"], name
        assert queue["arguments"]["x-queue-type"] == "quorum", name
    assert queues[consumer.QUEUE]["arguments"]["x-dead-letter-exchange"] == consumer.DEAD_EXCHANGE


@pytest.mark.skipif(not TOPOLOGY.exists(), reason="rabbitmq/topology.json no está en este checkout")
async def test_los_argumentos_coinciden_con_topology_json():
    expected = {q["name"]: q["arguments"] for q in json.loads(TOPOLOGY.read_text())["queues"]}
    for name, queue in (await declared()).items():
        assert queue["arguments"] == expected[name], name
