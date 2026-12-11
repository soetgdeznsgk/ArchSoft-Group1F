# Evidencia · Escenarios de rendimiento 1 (Load Balancer) y 2 (Escalamiento horizontal)

Salidas de comandos del 10 de diciembre de 2026. Cada archivo muestra el comando (`$ ...`) y su salida. El análisis está en [`../../load-balancer.md` §7](../../load-balancer.md#7-evidencia-y-prueba-de-rendimiento) y [`../../escalamiento-horizontal.md` §7](../../escalamiento-horizontal.md#7-evidencia-y-prueba-de-rendimiento).

| Carpeta | Stack | Cómo se regenera |
|---|---|---|
| [`antes/`](antes/) | `main` @ `0b1cd65` escalado a mano a 3 réplicas (`--scale lobby-manager=3`). Traefik las reparte en *round robin*; no hay `lobby-lb` ni fanout | `./scripts/p4-lb-evidence.sh antes` (genera 01 a 03) |
| [`despues/`](despues/) | `feature/p4-load-balancer`: `lobby-lb` (HAProxy) + 3 réplicas de `lobby-manager` + fanout `lobby.sse` | `./scripts/p4-lb-evidence.sh despues` (genera 01 a 06) |

**Entorno.** Windows 11 con Docker Desktop (motor en WSL 2, 12 CPU y 3,6 GB de RAM para la VM), sin override: puertos 80 y 443.

**La sonda** (`scripts/p4-lb-probe.py`) corre en un contenedor aparte de la red `services`, con la imagen de `lobby-manager`, para que matar una réplica no la mate a ella. Entra por Traefik (`http://traefik:8000`), como el tráfico real del navegador. Crea invitados nuevos en cada corrida y deja sus salas cerradas.

| Archivo | Qué muestra |
|---|---|
| `01-topologia.txt` | Réplicas de `lobby-manager`, estado de cada una en HAProxy y colas ligadas al fanout `lobby.sse` (en `antes`: las réplicas sin balanceador propio y sin fanout) |
| `02-sse-entre-replicas.txt` | El anfitrión sigue su sala por SSE y un visitante entra y sale 20 veces. Cuántos de los 40 cambios ve el anfitrión y con qué latencia, y cuántas peticiones atendió cada réplica |
| `03-sin-tope-de-salas.txt` | 15 invitados crean una sala cada uno. En `antes`, al llegar a 10 salas activas en el sistema, las siguientes reciben `409 lobby_limit_reached` |
| `04-caida-replica.txt` (despues) | 80 s de cambios en una sala, uno por segundo. A los 10 s se mata con `SIGKILL` la réplica que tiene el SSE del anfitrión y vuelve 20 s después. Muestra el estado en HAProxy durante la caída y el informe de la sonda (cambios aplicados, vistos, perdidos, reconexiones, peticiones fallidas) |
| `05-escalar-en-caliente.txt` (despues) | De 3 a 5 réplicas y de vuelta a 3 sin reiniciar `lobby-lb`: estado en HAProxy, colas del fanout y peticiones atendidas por cada réplica |
| `06-seguridad.txt` (despues) | `lobby-lb` solo en `services` con IP fija, sin puertos publicados, el proxy no lo resuelve, disco de solo lectura y `cap_drop: ALL`, las réplicas confían solo en su IP, y el log no guarda el `?token=` del SSE |
| `07-e2e.txt` (despues) | `scripts/e2e.sh` completo, con la sección "Load Balancer y escalamiento horizontal del Lobby" |

**Prueba de carga.** Los resultados del barrido con 1 y 3 réplicas están en [`perf/caso6-lobby/resultados/`](../../../../perf/caso6-lobby/resultados/), con un CSV por configuración y una carpeta por corrida.

**`07-e2e.txt`: 219 OK, 1 falla, 1 omitida.** Las 12 comprobaciones de la sección nueva y todas las de seguridad del Prototipo 3 pasan, *rate limiting* incluido. La falla es "`.env` y `.env.example` tienen las mismas claves": el `.env` local de esta máquina tiene claves que ya no están en el ejemplo (`BOT_*`, `JWT_SECRET`). No depende de este cambio. La omitida es la partida simulada, que necesita `DEMO_MODE`.
