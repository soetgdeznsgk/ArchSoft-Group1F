"""Sonda de disponibilidad del broker (Prototipo 4, Cluster Pattern: docs/p4/cluster_tested.md).

Mide lo que ven los clientes de bololo_mq mientras un nodo de RabbitMQ cae:

* Un publicador envía un mensaje persistente cada 1/RATE s a la cola de prueba y espera la
  confirmación del broker (publisher confirms + mandatory), igual que game-logic y
  lobby-manager. Si falla, reconecta y reenvía el mismo número de secuencia.
* Un consumidor lee la cola, confirma (ack) y anota cada número recibido.

Peor caso en el clúster: la cola quorum se declara con x-queue-leader-locator=client-local
desde la conexión del publicador, así que su líder queda en el mismo nodo que el publicador.
Al matar ese nodo caen a la vez el líder de la cola y la conexión del cliente. Las conexiones
se nombran (p4-probe-publisher, p4-probe-consumer) para encontrar su nodo en la API de
administración.

Al final imprime cuántos mensajes se confirmaron, cuántos llegaron, cuántos se perdieron
(confirmados que nunca llegaron) y las ventanas sin servicio (huecos sin confirmaciones o
sin entregas de más de 1 s).

Corre dentro de un contenedor que ya está en la red messaging y tiene aio-pika (la imagen
de lobby-manager), leyendo este archivo por la entrada estándar:

    docker compose exec -T lobby-manager python - --seconds 60 --queue-type quorum \
        < scripts/p4-cluster-probe.py

La URL sale de RABBITMQ_URL, así que pasa por el mismo camino que el sistema: el broker
único en main y el balanceador del clúster en esta rama.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import logging
import os
import time
import warnings

import aio_pika

GAP_S = 1.0  # un hueco más largo que esto cuenta como ventana sin servicio
RECONNECT_S = 0.5  # pausa entre intentos de reconexión
OP_TIMEOUT_S = 3.0  # límite para conectar y para cada publicación


def queue_arguments(queue_type: str) -> dict:
    """Argumentos de la cola de prueba: quorum en el clúster (líder en el nodo de quien la
    declara primero, el publicador), clásica en el broker único."""
    if queue_type == "quorum":
        return {"x-queue-type": "quorum", "x-queue-leader-locator": "client-local"}
    return {}


def gaps(times: list[float], start: float, end: float) -> list[dict[str, float]]:
    """Ventanas de más de GAP_S sin eventos entre start y end: desde cuándo y cuánto duraron."""
    found = []
    previous = start
    for t in sorted(times) + [end]:
        if t - previous > GAP_S:
            found.append({"desde_s": round(previous - start, 2), "duracion_s": round(t - previous, 2)})
        previous = t
    return found


def max_gap(times: list[float], start: float, end: float) -> float:
    """El intervalo más largo sin eventos entre start y end (en segundos)."""
    points = [start] + sorted(times) + [end]
    return round(max(b - a for a, b in zip(points, points[1:])), 3)


class Probe:
    def __init__(self, url: str, queue: str, queue_type: str, rate: float) -> None:
        self.url = url
        self.queue = queue
        self.arguments = queue_arguments(queue_type)
        self.interval = 1 / rate
        self.confirmed: dict[int, float] = {}  # secuencia -> instante de la confirmación
        self.received: dict[int, float] = {}  # secuencia -> primera entrega
        self.duplicates = 0  # entregas repetidas (at-least-once tras una reconexión)
        self.publish_errors: list[str] = []
        self.consume_errors: list[str] = []
        self.publish_reconnects = 0
        self.consume_reconnects = 0
        self.ready = asyncio.Event()  # la cola ya existe: el consumidor puede empezar

    async def _declare(self, channel: aio_pika.abc.AbstractChannel) -> aio_pika.abc.AbstractQueue:
        return await channel.declare_queue(self.queue, durable=True, arguments=self.arguments)

    async def publish(self, stop_at: float) -> None:
        seq = 1
        connection = None
        channel = None
        next_at = time.monotonic()
        while time.monotonic() < stop_at:
            try:
                if connection is None or connection.is_closed:
                    connection = await aio_pika.connect(
                        self.url, timeout=OP_TIMEOUT_S, client_properties={"connection_name": "p4-probe-publisher"}
                    )
                    channel = await connection.channel(publisher_confirms=True, on_return_raises=True)
                    await self._declare(channel)
                    self.publish_reconnects += 1
                    self.ready.set()
                message = aio_pika.Message(
                    str(seq).encode(), delivery_mode=aio_pika.DeliveryMode.PERSISTENT, message_id=str(seq)
                )
                await channel.default_exchange.publish(
                    message, routing_key=self.queue, mandatory=True, timeout=OP_TIMEOUT_S
                )
                self.confirmed[seq] = time.monotonic()
                seq += 1
                # Ritmo fijo: tras una caída no se intenta "recuperar" lo que no se envió.
                next_at = max(next_at + self.interval, time.monotonic() - self.interval)
                await asyncio.sleep(max(0.0, next_at - time.monotonic()))
            except Exception as exc:  # noqa: BLE001 - cualquier fallo cuenta y se reintenta
                self.publish_errors.append(f"{time.monotonic():.2f} {type(exc).__name__}")
                if connection is not None:
                    try:
                        await connection.close()
                    except Exception:  # noqa: BLE001
                        pass
                connection = None
                await asyncio.sleep(RECONNECT_S)
        if connection is not None:
            await connection.close()

    async def _on_message(self, message: aio_pika.abc.AbstractIncomingMessage) -> None:
        seq = int(message.body)
        if seq in self.received:
            self.duplicates += 1
        else:
            self.received[seq] = time.monotonic()
        await message.ack()

    async def consume(self, stop_at: float) -> None:
        """Consume hasta stop_at; si la conexión se cae, reconecta como los consumidores del sistema."""
        while time.monotonic() < stop_at:
            connection = None
            try:
                connection = await aio_pika.connect(
                    self.url, timeout=OP_TIMEOUT_S, client_properties={"connection_name": "p4-probe-consumer"}
                )
                lost = asyncio.Event()
                connection.close_callbacks.add(lambda *_: lost.set())
                self.consume_reconnects += 1
                channel = await connection.channel()
                await channel.set_qos(prefetch_count=50)
                queue = await self._declare(channel)
                await queue.consume(self._on_message)
                while time.monotonic() < stop_at and not lost.is_set():
                    await asyncio.sleep(0.1)
                if lost.is_set():
                    raise ConnectionError("conexión con el broker perdida")
            except Exception as exc:  # noqa: BLE001
                self.consume_errors.append(f"{time.monotonic():.2f} {type(exc).__name__}")
                await asyncio.sleep(RECONNECT_S)
            finally:
                if connection is not None and not connection.is_closed:
                    try:
                        await connection.close()
                    except Exception:  # noqa: BLE001
                        pass

    async def run(self, seconds: float, drain_s: float) -> dict:
        start = time.monotonic()
        publish_until = start + seconds
        publisher = asyncio.create_task(self.publish(publish_until))
        await self.ready.wait()  # el publicador declara la cola primero (líder en su nodo)
        consumer = asyncio.create_task(self.consume(publish_until + drain_s))
        await publisher
        # Deja al consumidor terminar de leer lo que ya estaba confirmado.
        deadline = publish_until + drain_s
        while time.monotonic() < deadline and not set(self.confirmed) <= set(self.received):
            await asyncio.sleep(0.2)
        consumer.cancel()
        try:
            await consumer
        except asyncio.CancelledError:
            pass
        end = time.monotonic()
        lost = sorted(set(self.confirmed) - set(self.received))
        return {
            "segundos": seconds,
            "confirmados": len(self.confirmed),
            "recibidos": len(self.received),
            "perdidos": len(lost),
            "perdidos_ejemplo": lost[:10],
            "duplicados": self.duplicates,
            "conexiones_publicador": self.publish_reconnects,
            "conexiones_consumidor": self.consume_reconnects,
            "errores_publicador": len(self.publish_errors),
            "errores_consumidor": len(self.consume_errors),
            "maximo_sin_confirmacion_s": max_gap(list(self.confirmed.values()), start, publish_until),
            "maximo_sin_entrega_s": max_gap(list(self.received.values()), start, min(end, publish_until)),
            "huecos_publicacion": gaps(list(self.confirmed.values()), start, publish_until),
            "huecos_entrega": gaps(list(self.received.values()), start, min(end, publish_until)),
        }


async def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--seconds", type=float, default=60)
    parser.add_argument("--rate", type=float, default=20, help="mensajes por segundo")
    parser.add_argument("--queue", default="cluster.probe")
    parser.add_argument("--queue-type", choices=["quorum", "classic"], default="quorum")
    parser.add_argument("--drain", type=float, default=30, help="segundos extra para recibir lo confirmado")
    parser.add_argument("--purge", action="store_true", help="borra la cola de prueba al terminar")
    args = parser.parse_args()
    # aio-pika registra cada intento de reconexión fallido; la sonda ya los cuenta.
    logging.disable(logging.CRITICAL)
    # Conexiones que nunca llegaron a abrirse avisan al recolectarse; no son errores de la sonda.
    warnings.simplefilter("ignore", RuntimeWarning)
    url = os.environ["RABBITMQ_URL"]
    probe = Probe(url, args.queue, args.queue_type, args.rate)
    report = await probe.run(args.seconds, args.drain)
    if args.purge:
        try:
            connection = await aio_pika.connect(url, timeout=OP_TIMEOUT_S)
            async with connection:
                channel = await connection.channel()
                await channel.queue_delete(args.queue)
        except Exception as exc:  # noqa: BLE001
            report["purga"] = f"no se pudo borrar la cola: {exc!r}"
    print(json.dumps(report, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    asyncio.run(main())
