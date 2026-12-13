# Evidencia · Escenario de confiabilidad 3 (Cluster Pattern)

Salidas de comandos del 2 de diciembre de 2026. Cada archivo muestra el comando (`$ ...`) y su salida. El análisis está en [`../../cluster_tested.md` §7](../../cluster_tested.md#7-evidencia-antes-y-después).

| Carpeta | Stack | Cómo se regenera |
|---|---|---|
| [`antes/`](antes/) | `main` @ `5abf04c`: un solo contenedor `rabbitmq`, colas clásicas | `./scripts/p4-cluster-evidence.sh antes` (genera 01 a 03) |
| [`despues/`](despues/) | `feature/p4-cluster`: `rabbitmq-lb` (HAProxy) + `rabbitmq-1..3`, colas quorum | `./scripts/p4-cluster-evidence.sh despues` (genera 01 a 06) |

**Entorno.** Fedora 44 con Podman 5.8 rootless y Docker Compose 5.5 sobre el socket de Podman. Docker pedía sudo en esa máquina. Por eso se usó un override local, que no está en el repositorio:

- puertos 8080 y 8443 en lugar de 80 y 443;
- el socket de Podman montado en Traefik;
- `label=disable` por SELinux;
- el `resolver` de Nginx apuntando al DNS de Podman, porque no existe el 127.0.0.11 de Docker.

Ninguno de estos cambios toca el broker ni los clientes. Con Docker Engine o Docker Desktop, los scripts corren sin override y con `BASE_URL=https://localhost`.

**La sonda** (`scripts/p4-cluster-probe.py`) corre dentro de `lobby-manager`, así que llega al broker por la misma `RABBITMQ_URL` que el sistema. Cada vez usa una cola propia (`cluster.probe.<epoch>`), clásica en `antes` y quorum en `despues`, y la borra al terminar.

| Archivo | Qué muestra |
|---|---|
| `01-topologia.txt` | Contenedores, `cluster_status`, tipo y réplicas de cada cola y, en `despues`, el estado de los nodos en HAProxy |
| `02-caida-nodo.txt` | 75 s de tráfico (20 mensajes/s) con un nodo muerto por `SIGKILL` entre los segundos 15 y 45. En `despues` se mata el peor nodo: el que tiene el líder de la cola de prueba y la conexión del publicador. Muestra el estado durante la caída y el informe de la sonda (confirmados, recibidos, perdidos, duplicados, huecos) |
| `02-caida-nodo-corridas-1-2.txt` (despues) | Las otras 2 corridas de la misma prueba, para reportar un rango |
| `03-flujo-resultado.txt` | Partida real entre dos cuentas. Cae el nodo líder de `lobby.game-ended` y 5 s después se publica `game.ended` con la política de reintentos de Game Logic. Muestra el estado de la sala y el puntaje del ganador |
| `04-e2e.txt` (antes) | `scripts/e2e.sh` en `main`, como línea base del entorno |
| `04-reincorporacion.txt` (despues) | El nodo que cayó vuelve al clúster, las colas recuperan sus 3 réplicas al día (`quorum_status`) y HAProxy lo marca `UP` |
| `05-seguridad.txt` (despues) | Sin puertos publicados, solo en la red `messaging`, `frontend` no resuelve el broker, `404` en el proxy, cookie como secreto con permisos `400`, balanceador endurecido |
| `06-sin-mayoria.txt` (despues) | Con 2 de 3 nodos caídos, el que queda se pausa, `/healthz` da `503` y el publicador no obtiene confirmación. Al volver los nodos, el clúster se recupera solo |
| `07-e2e.txt` (despues) | `scripts/e2e.sh` completo, con la sección "Cluster Pattern" |

Las 18 fallas de `07-e2e.txt` aparecen también en `antes/04-e2e.txt` y vienen del entorno: 6 esperan los puertos 80 y 443, y 12 son de *rate limiting*, porque con Podman rootless el atacante no tiene IP propia frente al proxy. Están explicadas en `cluster_tested.md` §7.6.
