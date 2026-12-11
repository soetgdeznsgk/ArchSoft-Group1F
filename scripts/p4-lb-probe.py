"""Sonda del Load Balancer y del escalamiento horizontal del Lobby (Prototipo 4).

Diseño: docs/p4/load-balancer.md y docs/p4/escalamiento-horizontal.md.

Corre dentro de la red services, en la imagen de lobby-manager (tiene httpx), y entra por
Traefik como el tráfico real: Traefik -> lobby-lb -> réplicas. No pasa por Nginx, así que no
consume el límite por IP del host.

    docker compose exec -T lobby-manager python - --rondas 10 < scripts/p4-lb-probe.py
    docker compose exec -T lobby-manager python - --salas 15 < scripts/p4-lb-probe.py

--rondas K: el anfitrión abre el SSE de su sala y un visitante entra y sale K veces. Cada cambio
es una petición nueva que el balanceador puede mandar a cualquier réplica; el anfitrión debe ver
los 2K cambios aunque su stream esté en otra. Un cambio cuenta como visto cuando llega un evento
`lobby` con la cantidad de jugadores correcta (la foto que se recibe al reconectar también vale,
como en el navegador). Imprime vistos, perdidos, reconexiones y la latencia desde el envío.

--salas N: N invitados crean una sala cada uno (antes del Prototipo 4 el tope era 10) y salen.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import statistics
import time
from collections import Counter

import httpx


async def player(client: httpx.AsyncClient, nickname: str) -> dict[str, str]:
    r = await client.post("/auth/guest", json={"nickname": nickname})
    r.raise_for_status()
    headers = {"Authorization": f"Bearer {r.json()['token']}"}
    (await client.get("/api/session", headers=headers)).raise_for_status()
    return headers


async def rounds(client: httpx.AsyncClient, k: int, wait_s: float, pause_s: float) -> dict:
    host, visitor = await player(client, "Anfitrion"), await player(client, "Visita")
    r = await client.post("/api/lobbies", headers=host)
    r.raise_for_status()
    lobby_id = r.json()["id"]
    # (instante, playerCount) de cada evento `lobby`, incluida la foto que llega al (re)conectar.
    states: asyncio.Queue[tuple[float, int]] = asyncio.Queue()
    reconnections = 0

    async def listen() -> None:
        nonlocal reconnections
        token = host["Authorization"].split()[1]
        while True:  # como EventSource: si el stream se corta (réplica caída), reconecta
            try:
                async with client.stream(
                    "GET", f"/api/lobbies/{lobby_id}/events", params={"token": token}, timeout=None
                ) as stream:
                    event = ""
                    async for line in stream.aiter_lines():
                        if line.startswith("event:"):
                            event = line[6:].strip()
                        elif line.startswith("data:") and event == "lobby":
                            states.put_nowait((time.perf_counter(), json.loads(line[5:])["playerCount"]))
            except httpx.HTTPError:
                pass
            reconnections += 1
            await asyncio.sleep(1)

    async def seen(count: int, deadline: float) -> float | None:
        """Instante del primer evento que muestra la sala con `count` jugadores, o None si no llegó."""
        while (left := deadline - time.perf_counter()) > 0:
            try:
                arrived, player_count = await asyncio.wait_for(states.get(), left)
            except TimeoutError:
                return None
            if player_count == count:
                return arrived
        return None

    listener = asyncio.create_task(listen())
    latencies_ms, failures = [], Counter()
    try:
        await seen(1, time.perf_counter() + wait_s)  # foto inicial
        for _ in range(k):
            for action, count in (("join", 2), ("leave", 1)):
                sent = time.perf_counter()
                r = await client.post(f"/api/lobbies/{lobby_id}/{action}", headers=visitor)
                if r.status_code in (200, 204):
                    arrived = await seen(count, sent + wait_s)
                    if arrived is not None:
                        latencies_ms.append((arrived - sent) * 1000)
                else:
                    failures[f"{action} {r.status_code}"] += 1
                await asyncio.sleep(pause_s)
        # La sala actual del anfitrión según el Lobby: si la limpieza lo hubiera sacado, sería otra o ninguna.
        current = (await client.get("/api/session", headers=host)).json()["lobby"]
        still_in = current is not None and current["id"] == lobby_id
    finally:
        listener.cancel()
        await client.post(f"/api/lobbies/{lobby_id}/leave", headers=host)
    applied = 2 * k - sum(failures.values())
    return {
        "cambios_aplicados": applied,
        "vistos_por_el_anfitrion": len(latencies_ms),
        "perdidos": applied - len(latencies_ms),
        "peticiones_fallidas": dict(failures),
        "reconexiones_sse": reconnections,
        "anfitrion_sigue_en_la_sala": still_in,
        "latencia_p50_ms": round(statistics.median(latencies_ms), 1) if latencies_ms else None,
        "latencia_max_ms": round(max(latencies_ms), 1) if latencies_ms else None,
    }


async def lobbies(client: httpx.AsyncClient, n: int) -> dict:
    created, codes = [], Counter()
    for i in range(n):
        headers = await player(client, f"Sala{i}")
        r = await client.post("/api/lobbies", headers=headers)
        codes[r.status_code if r.status_code == 201 else f"{r.status_code} {r.json().get('code')}"] += 1
        if r.status_code == 201:
            created.append((headers, r.json()["id"]))
    for headers, lobby_id in created:
        await client.post(f"/api/lobbies/{lobby_id}/leave", headers=headers)
    return {"pedidas": n, "creadas": len(created), "respuestas": {str(k): v for k, v in codes.items()}}


async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", default="http://traefik:8000")
    parser.add_argument("--rondas", type=int, default=0)
    parser.add_argument("--salas", type=int, default=0)
    parser.add_argument("--espera", type=float, default=3, help="segundos máximos para ver cada cambio")
    parser.add_argument("--pausa", type=float, default=0, help="segundos entre cambios")
    args = parser.parse_args()
    async with httpx.AsyncClient(base_url=args.base, timeout=10) as client:
        out = {}
        if args.rondas:
            out["sse"] = await rounds(client, args.rondas, args.espera, args.pausa)
        if args.salas:
            out["salas"] = await lobbies(client, args.salas)
    print(json.dumps(out, ensure_ascii=False))


asyncio.run(main())
