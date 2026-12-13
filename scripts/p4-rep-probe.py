"""Sonda del escenario de replicación (docs/p4/replication.md). Corre dentro de ratings-service:

  docker compose exec -T ratings-service python - --segundos 60 < scripts/p4-rep-probe.py

A ritmo constante, durante --segundos:
  menus      GET /menu/ a frontend y mira si trae el ranking (bololo_web_ssr -> Ratings)
  api        GET /api/ratings/leaderboard por el gateway, como lo pide el navegador
  partidas   publica game.finished en RabbitMQ, con dos cuentas de prueba

Al final espera a que el ranking cuente todas las partidas y las compara: de menos, se perdieron; de
más, se contaron dos veces. Las cuentas de prueba empiezan por "sonda-".
"""

import argparse
import asyncio
import json
import os
import time
from datetime import UTC, datetime
from urllib.error import URLError
from urllib.request import urlopen
from uuid import uuid4

import aio_pika

SIN_RANKING = "El ranking no está disponible por ahora."


def get(url: str, timeout: float = 5) -> str | None:
    try:
        with urlopen(url, timeout=timeout) as response:
            return response.read().decode()
    except (URLError, OSError):
        return None


async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--segundos", type=int, default=60)
    parser.add_argument("--por-segundo", type=float, default=5)
    parser.add_argument("--partidas-por-segundo", type=float, default=2)
    parser.add_argument("--esperar", type=int, default=120, help="máximo para que el ranking se ponga al día")
    parser.add_argument("--gateway", default="http://traefik:8000")
    args = parser.parse_args()

    run = f"sonda-{uuid4().hex[:8]}"
    results: dict[str, list[tuple[float, bool, float]]] = {"menus": [], "api": []}
    published: list[float] = []
    leaderboard = f"{args.gateway}/api/ratings/leaderboard?mode=CLASSIC&limit=10"
    start = time.monotonic()
    wall = time.time()

    async def ask(kind: str, url: str) -> None:
        sent = time.monotonic()
        body = await asyncio.to_thread(get, url)
        results[kind].append((sent - start, body is not None and SIN_RANKING not in body, (time.monotonic() - sent) * 1000))

    async def every(rate: float, action) -> None:
        tasks = []
        for i in range(int(args.segundos * rate)):
            await asyncio.sleep(max(0, start + i / rate - time.monotonic()))
            tasks.append(asyncio.create_task(action()))
        await asyncio.gather(*tasks)

    connection = await aio_pika.connect_robust(os.environ["RABBITMQ_URL"])
    channel = await connection.channel()
    exchange = await channel.get_exchange("bololo.events")

    async def publish() -> None:
        event = {
            "gameId": f"{run}-{uuid4().hex}", "lobbyId": "l_sonda", "mode": "CLASSIC", "endReason": "completed",
            "finishedAt": datetime.now(UTC).isoformat(), "winners": ["p_a"],
            "players": [
                {"playerId": f"p_{who}", "accountId": f"{run}-{who}", "nickname": f"{run}-{who}", "rank": rank}
                for who, rank in (("a", 1), ("b", 2))
            ],
        }
        await exchange.publish(
            aio_pika.Message(json.dumps(event).encode(), delivery_mode=aio_pika.DeliveryMode.PERSISTENT),
            routing_key="game.finished",
        )
        published.append(time.monotonic() - start)

    loop = asyncio.get_running_loop()
    from concurrent.futures import ThreadPoolExecutor
    loop.set_default_executor(ThreadPoolExecutor(64))
    await asyncio.gather(
        every(args.por_segundo, lambda: ask("menus", "http://frontend:3000/menu/")),
        every(args.por_segundo, lambda: ask("api", leaderboard)),
        every(args.partidas_por_segundo, publish),
    )

    def counted() -> int:
        body = get(f"{args.gateway}/api/ratings/players/{run}-a")
        ratings = json.loads(body)["ratings"] if body else []
        return ratings[0]["games"] if ratings else 0

    deadline = time.monotonic() + args.esperar
    while (games := await asyncio.to_thread(counted)) < len(published) and time.monotonic() < deadline:
        await asyncio.sleep(1)
    # Un segundo conteo, por si alguna llegara dos veces.
    await asyncio.sleep(3)
    games = max(games, await asyncio.to_thread(counted))
    await connection.close()

    for second in range(args.segundos):
        parts = []
        for kind, label in (("menus", "sin_ranking"), ("api", "fallidas")):
            window = [r for r in results[kind] if second <= r[0] < second + 1]
            bad = sum(not good for _, good, _ in window)
            slowest = max((ms for _, _, ms in window), default=0)
            parts.append(f"{kind}={len(window)} {label}={bad} más_lento={slowest:.0f} ms")
        at = datetime.fromtimestamp(wall + second, UTC).strftime("%H:%M:%S")
        print(f"  [{at}] {' | '.join(parts)}")

    print(json.dumps({
        "menus": len(results["menus"]),
        "menus_sin_ranking": sum(not good for _, good, _ in results["menus"]),
        "api": len(results["api"]),
        "api_fallidas": sum(not good for _, good, _ in results["api"]),
        "partidas_publicadas": len(published),
        "partidas_en_el_ranking": games,
    }, ensure_ascii=False))


asyncio.run(main())
