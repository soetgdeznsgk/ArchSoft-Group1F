"""Publicación de eventos en RabbitMQ. El contrato está en docs/ratings-service.md."""

from __future__ import annotations

import asyncio
import json
import logging
import secrets
import socket
from collections.abc import Callable
from typing import Any, Protocol

import aio_pika
from aio_pika.abc import AbstractExchange, AbstractIncomingMessage, AbstractRobustConnection

log = logging.getLogger("lobby.broker")

EXCHANGE = "bololo.events"
ROUTING_KEY = "game.finished"
SSE_EXCHANGE = "lobby.sse"
PUBLISH_TIMEOUT_S = 5
SSE_PUBLISH_TIMEOUT_S = 1


class ResultBroker(Protocol):
    async def publish(self, event: dict[str, Any]) -> None: ...

    async def aclose(self) -> None: ...


class RabbitResultBroker:
    def __init__(self, url: str) -> None:
        self._url = url
        self._connection: AbstractRobustConnection | None = None
        self._exchange: AbstractExchange | None = None

    async def publish(self, event: dict[str, Any]) -> None:
        """Retorna cuando RabbitMQ confirmó el mensaje y lo entregó a una cola; si no, lanza una excepción."""
        exchange = await self._connected_exchange()
        message = aio_pika.Message(
            json.dumps(event).encode(),
            content_type="application/json",
            delivery_mode=aio_pika.DeliveryMode.PERSISTENT,
            message_id=event["gameId"],
        )
        await exchange.publish(message, routing_key=ROUTING_KEY, mandatory=True, timeout=PUBLISH_TIMEOUT_S)

    async def aclose(self) -> None:
        if self._connection:
            await self._connection.close()

    async def _connected_exchange(self) -> AbstractExchange:
        if self._exchange is None:
            self._connection = await aio_pika.connect_robust(self._url, timeout=PUBLISH_TIMEOUT_S)
            # on_return_raises: sin cola enlazada (Ratings aún no arrancó) el mensaje vuelve y debe contar como fallo.
            channel = await self._connection.channel(publisher_confirms=True, on_return_raises=True)
            self._exchange = await channel.declare_exchange(EXCHANGE, aio_pika.ExchangeType.TOPIC, durable=True)
        return self._exchange


class RabbitFanout:
    """Backplane de los eventos SSE entre réplicas (docs/p4/escalamiento-horizontal.md).

    Cada réplica tiene una cola propia, exclusiva y temporal, enlazada al fanout lobby.sse: todo
    evento publicado por cualquier réplica llega a todas. Los eventos no se persisten; si se pierde
    alguno mientras se reconecta, `on_reconnect` hace que cada stream reenvíe la foto de su sala.
    """

    def __init__(
        self,
        url: str,
        on_message: Callable[[dict[str, Any]], None],
        on_reconnect: Callable[[], None],
        retry_s: float = 2,
    ) -> None:
        self._url = url
        self._on_message = on_message
        self._on_reconnect = on_reconnect
        self._retry_s = retry_s
        # Nombre propio (no amq.gen-*): aio-pika solo puede redeclarar la cola al reconectar si el nombre es de cliente.
        self._queue_name = f"{SSE_EXCHANGE}.{socket.gethostname()}.{secrets.token_hex(3)}"
        self._exchange: AbstractExchange | None = None

    async def publish(self, message: dict[str, Any]) -> None:
        if self._exchange is None:
            raise ConnectionError("fanout lobby.sse aún sin conexión")
        # Timeout corto: la petición HTTP ya hizo commit y espera esta publicación para responder.
        await self._exchange.publish(
            aio_pika.Message(json.dumps(message).encode(), content_type="application/json"),
            routing_key="",
            timeout=SSE_PUBLISH_TIMEOUT_S,
        )

    async def run(self) -> None:
        """Conecta, declara y consume; ante cualquier falla vuelve a empezar, hasta que se cancele la tarea."""
        while True:
            connection: AbstractRobustConnection | None = None
            try:
                connection = await aio_pika.connect_robust(self._url, timeout=PUBLISH_TIMEOUT_S)
                connection.reconnect_callbacks.add(lambda _connection: self._on_reconnect())
                channel = await connection.channel()
                exchange = await channel.declare_exchange(SSE_EXCHANGE, aio_pika.ExchangeType.FANOUT, durable=True)
                # Clásica a propósito: una cola exclusiva no puede ser quorum, y no necesita réplicas.
                queue = await channel.declare_queue(
                    self._queue_name, exclusive=True, auto_delete=True, arguments={"x-queue-type": "classic"}
                )
                await queue.bind(exchange)
                await queue.consume(self._handle, no_ack=True)
                self._exchange = exchange
                log.info("Fanout lobby.sse listo; cola %s", self._queue_name)
                # Lo publicado antes de este momento por otras réplicas no llegó: cada stream reenvía su foto.
                self._on_reconnect()
                await asyncio.Future()
            except Exception as exc:
                log.warning("Fanout lobby.sse sin conexión (%r); reintento", exc)
            finally:
                self._exchange = None
                if connection is not None:
                    await connection.close()
            await asyncio.sleep(self._retry_s)

    async def _handle(self, message: AbstractIncomingMessage) -> None:
        try:
            self._on_message(json.loads(message.body))
        except Exception:
            log.exception("Evento SSE inválido en lobby.sse")
