"""Sonda del escenario de Service Discovery (docs/p4/service-discovery.md).

Pide el menú a frontend (SSR) a ritmo constante y mira si trae el ranking, que frontend le pide a
ratings-service. Imprime una línea por segundo (hora UTC) y un resumen en JSON.

Con otra --url mide si responde 200 (por ejemplo http://lobby-lb:8000/healthz).

Antes de medir hace --calentar segundos de peticiones que no se cuentan: las primeras consultas de
un stack recién levantado superan los 800 ms que espera frontend, con o sin fallas.

  docker run --rm -i --network bololo-integrado_services <imagen de lobby-manager> \
    python - --segundos 40 < scripts/p4-sd-probe.py
"""

import argparse
import asyncio
import json
import time
from datetime import UTC, datetime

import httpx

SIN_RANKING = "El ranking no está disponible por ahora."


async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://frontend:3000/menu/")
    parser.add_argument("--segundos", type=float, default=40)
    parser.add_argument("--por-segundo", type=float, default=5)
    parser.add_argument("--calentar", type=float, default=0)
    args = parser.parse_args()

    total, bad_label = ("menus", "sin_ranking") if "/menu/" in args.url else ("peticiones", "fallidas")
    results: list[tuple[float, bool, float]] = []
    start = time.monotonic() + args.calentar
    wall = time.time() + args.calentar

    async def ask(client: httpx.AsyncClient) -> None:
        sent = time.monotonic()
        try:
            response = await client.get(args.url)
            good = response.status_code == 200 and SIN_RANKING not in response.text
        except httpx.HTTPError:
            good = False
        results.append((sent - start, good, (time.monotonic() - sent) * 1000))

    async with httpx.AsyncClient(timeout=10) as client:
        tasks = []
        for i in range(int(-args.calentar * args.por_segundo), int(args.segundos * args.por_segundo)):
            await asyncio.sleep(max(0, start + i / args.por_segundo - time.monotonic()))
            tasks.append(asyncio.create_task(ask(client)))
        await asyncio.gather(*tasks)

    results = sorted(r for r in results if r[0] >= 0)
    for second in range(int(args.segundos)):
        window = [r for r in results if second <= r[0] < second + 1]
        if window:
            bad = sum(not good for _, good, _ in window)
            slowest = max(ms for _, _, ms in window)
            at = datetime.fromtimestamp(wall + second, UTC).strftime("%H:%M:%S")
            print(f"  [{at}] {total}={len(window)} {bad_label}={bad} más_lento={slowest:.0f} ms")

    times = sorted(ms for _, _, ms in results)
    failed = sum(not good for _, good, _ in results)
    slow = sum(ms > 500 for _, _, ms in results)
    print(json.dumps({
        total: len(results),
        bad_label: failed,
        "lentos_mas_de_500_ms": slow,
        "p50_ms": round(times[len(times) // 2]),
        "p95_ms": round(times[int(len(times) * 0.95)]),
        "max_ms": round(times[-1]),
    }, ensure_ascii=False))


asyncio.run(main())
