# Escenario de rendimiento y escalabilidad 1 · Load Balancer Pattern (salas del Lobby)

| | |
|---|---|
| Atributo de calidad | **Rendimiento** (tiempo de respuesta y throughput bajo carga) y **escalabilidad** del servicio de salas |
| Tácticas | Gestionar recursos: **programar recursos** (política de balanceo `leastconn`), **mantener múltiples copias de cómputo** (réplicas). Detectar fallas: monitor (chequeo de salud por réplica). Prevenir fallas: retirar del servicio |
| Patrón | **Load Balancer**: un balanceador dedicado (HAProxy, `lobby-lb`) delante de N réplicas iguales de `lobby-manager` |
| Rama | `feature/p4-load-balancer` (desde `main` @ `0b1cd65`) |
| Responsable | Esteban |
| Evidencia | [`docs/p4/evidencia/lb/`](evidencia/lb/) · prueba de rendimiento en [`perf/caso6-lobby/`](../../perf/caso6-lobby/) |
| Escenario hermano | [Escalamiento horizontal](escalamiento-horizontal.md) (escenario 2): qué cambió dentro del Lobby para poder replicarlo |

## Contenido

1. [Estado antes del cambio](#1-estado-antes-del-cambio)
2. [Escenario de calidad](#2-escenario-de-calidad)
3. [El patrón aplicado a Bololó](#3-el-patrón-aplicado-a-bololó)
4. [Opciones evaluadas y decisión](#4-opciones-evaluadas-y-decisión)
5. [Implementación](#5-implementación)
6. [Qué cambia en la arquitectura](#6-qué-cambia-en-la-arquitectura)
7. [Evidencia y prueba de rendimiento](#7-evidencia-y-prueba-de-rendimiento)
8. [Compromisos](#8-compromisos)
9. [Riesgos residuales y trabajo futuro](#9-riesgos-residuales-y-trabajo-futuro)
10. [Cómo usarlo (equipo)](#10-cómo-usarlo-equipo)
11. [Guion de la demo (3 a 4 minutos)](#11-guion-de-la-demo-3-a-4-minutos)
12. [Referencias](#12-referencias)

---

## 1. Estado antes del cambio

`bololo_lobby` (`lobby-manager`) maneja todo lo que pasa antes de la partida: sesiones, salas, la sala de espera en tiempo real (SSE) y el inicio. Cada sala tiene como máximo 4 jugadores, así que el número de salas crece con el número de jugadores: es el servicio que más crece con la demanda. En `main`:

| Hecho | Por qué importa | Evidencia |
|---|---|---|
| Un solo contenedor con **un solo proceso** de uvicorn. El `Dockerfile` lo fija a propósito: las suscripciones SSE viven en la memoria del proceso | Toda la carga del Lobby cae en un núcleo. No hay otra instancia que atienda si ese proceso se cae o se satura | `lobby-manager/Dockerfile`, `app/events.py` (P3) |
| Un tope de **10 salas activas** (`max_lobbies`), con un candado global para contarlas | El reglamento limitaba a 40 jugadores simultáneos, por diseño y no por capacidad medida | [`antes/03-sin-tope-de-salas.txt`](evidencia/lb/antes/03-sin-tope-de-salas.txt) |
| Si se escala a mano (`--scale lobby-manager=3`), Traefik reparte en *round robin*, pero el anfitrión **no ve** los cambios que atienden las otras réplicas | Replicar sin rediseñar rompe la sala de espera. Las docs del P3 lo registraban: "hoy no se pueden replicar sin cambiar el diseño" | [`antes/02-sse-entre-replicas.txt`](evidencia/lb/antes/02-sse-entre-replicas.txt), `docs/deployment-view.md` (P3) |
| `bot-service` llamaba directo a `lobby-manager:8000`, sin pasar por el gateway | Con réplicas, el DNS de Docker reparte sin saber cuál está sana | `docker-compose.yml` (P3) |

## 2. Escenario de calidad

| | |
|---|---|
| **Fuente** | Jugadores desde el navegador y los bots de `bot-service` |
| **Estímulo** | Carga creciente de usuarios concurrentes que crean salas, entran por código, las consultan y salen (6 peticiones por usuario cada ~1 s), mientras otros siguen su sala por SSE. En un caso aparte, una réplica cae abruptamente (`SIGKILL`) con streams y peticiones en curso |
| **Artefacto** | `bololo_lobby` y su punto de entrada: conectores C4 (gateway → Lobby) y C8 (bots → Lobby) de la vista C&C, ahora terminados en `bololo_lobby_lb` |
| **Entorno** | Operación normal y carga pico, en un host Docker con 12 CPU |
| **Respuesta** | El balanceador reparte cada petición y cada stream SSE entre las réplicas sanas con `leastconn`. Una réplica caída sale del grupo en ~6 s y sus streams se cortan para que el navegador reconecte en otra. Clientes y bots no conocen la topología: siguen usando `/api/` y `lobby-lb:8000` |
| **Medida** | Prueba de rendimiento (§7.3): con 3 réplicas el Lobby atiende hasta **384 peticiones exitosas/s frente a 217** con 1 (×1,8), el p95 baja entre 1,4 y 5 veces hasta 600 usuarios y los errores aparecen a 800 usuarios en lugar de 600. Las 3 réplicas atienden tráfico. Caída de la réplica con el SSE del anfitrión: **0 cambios perdidos** (80 de 80 vistos), **0 peticiones fallidas**, **1 reconexión** del stream, réplica fuera en **~6 s**, el anfitrión sigue en su sala. `e2e.sh`: las comprobaciones nuevas pasan |
| **Táctica** | §3.2 |
| **Patrón** | Load Balancer (balanceador dedicado + réplicas sin estado propio) |
| **Implementación** | `lobby-lb` (HAProxy 3.2.28) y `lobby-manager` con `deploy.replicas` en `docker-compose.yml`. Configuración en `lobby-manager/haproxy.cfg`. Detalle en §5 |
| **Evidencia** | Topología, SSE entre réplicas, sin tope de salas, caída de una réplica, escalado en caliente y seguridad, antes y después; barrido de carga con 1 y 3 réplicas. Detalle en §7 |
| **Compromisos** | Se gana capacidad y tolerancia a la caída de una réplica. Cuesta un salto de red más, un contenedor más y que el Lobby deje de ser un solo proceso con estado en memoria (escenario 2). Detalle en §8 |

## 3. El patrón aplicado a Bololó

### 3.1 Balanceo y no clúster

Las diapositivas del curso separan los dos casos: si el elemento **tiene estado** hay que replicarlo en un clúster; si **no tiene estado**, basta un balanceador delante de copias iguales. El Cluster Pattern ya se aplicó a `bololo_mq` (escenario de confiabilidad 3, [`cluster_tested.md`](cluster_tested.md)).

`bololo_lobby` guarda su estado de dominio en PostgreSQL (`bololo_lobby_db`) y todas sus reglas de concurrencia son candados de la base (`FOR UPDATE`). Lo único que tenía en memoria eran los streams SSE abiertos y los temporizadores de presencia. El [escenario 2](escalamiento-horizontal.md) saca ese estado del proceso: los eventos viajan por un fanout de RabbitMQ y la presencia queda en PostgreSQL. Con eso las réplicas son intercambiables y el patrón que corresponde es el **Load Balancer**.

### 3.2 Tácticas

| Categoría | Táctica | Dónde |
|---|---|---|
| Gestionar recursos | **Mantener múltiples copias de cómputo** | N réplicas iguales de `lobby-manager` (`deploy.replicas`, 3 por defecto) |
| Gestionar recursos | **Programar recursos** (política de planificación) | `balance leastconn` en HAProxy: cada petición va a la réplica con menos conexiones abiertas. Los SSE duran minutos y `roundrobin` dejaría una réplica con muchos más streams que otra |
| Gestionar recursos | Aumentar recursos | Cada réplica es un proceso con su núcleo. Con 3 réplicas el Lobby puede usar 3 núcleos en lugar de 1 |
| Detectar fallas | Monitor | `option httpchk GET /healthz` cada segundo, con 3 s para contestar (`timeout check`). `/healthz` de cada réplica prueba PostgreSQL |
| Prevenir fallas | Retirar del servicio | Tras 3 chequeos fallidos la réplica sale del grupo y se cierran sus sesiones (`on-marked-down shutdown-sessions`). El `EventSource` del navegador reconecta solo y recibe la foto de la sala |
| Recuperarse | Reintento | `retries 2` con `option redispatch 1`: si la réplica elegida no acepta la conexión, se intenta en otra. Solo fallos de conexión, nunca un POST ya enviado |

### 3.3 Descubrimiento de réplicas

> Desde `feature/p4-service-discovery` las réplicas salen del registro `bololo_registry`, y el DNS de Docker que describe esta sección queda como respaldo. Ver [`service-discovery.md`](service-discovery.md).

HAProxy no tiene una lista fija de servidores: `server-template lobby 10 lobby-manager:8000` reserva 10 plazas y las llena con lo que responde el DNS de Docker para `lobby-manager`, que da una IP por réplica. Al escalar (`--scale lobby-manager=5`) las réplicas nuevas aparecen en el grupo en pocos segundos, sin reiniciar ni reconfigurar el balanceador ([`despues/05`](evidencia/lb/despues/05-escalar-en-caliente.txt)).

## 4. Opciones evaluadas y decisión

### 4.1 Qué servicio balancear

| Opción | A favor | En contra | Decisión |
|---|---|---|---|
| **A. `lobby-manager`** | Crece con los jugadores (una sala cada 4). Su estado de dominio ya está en PostgreSQL y su concurrencia en candados de la base. Lo que le impedía replicarse (SSE y presencia en memoria) se puede externalizar sin cambiar la API | Hay que rediseñar la difusión SSE (escenario 2) | **Elegida** |
| B. `ratings-service` | Sin estado en memoria: escala sin rediseño. Fue el cuello del ranking en P3 | Ya tiene un escenario propio en P4 (replicación en Ratings, de otro integrante) | Descartada para este escenario |
| C. `frontend` (SSR) | Fue el cuello del menú en P3 | La carga real del menú es lectura del ranking: se resuelve mejor con caché (P3, Tabla 31) | Descartada |
| D. `game-logic` | Las partidas son el límite real del juego en P3 (~4 partidas) | Cada partida vive en la memoria de un proceso (runner y WebSockets). Haría falta enrutar por `gameId` y migrar partidas | Descartada (§9) |

### 4.2 Qué balanceador

| Opción | En contra | Decisión |
|---|---|---|
| **HAProxy dedicado (`lobby-lb`)** | Un contenedor y un salto más (§8) | **Elegida**. Es la misma pieza y convención que `rabbitmq-lb`. `leastconn`, chequeo HTTP de salud, corte de sesiones de la réplica caída y descubrimiento por DNS. Traefik y `bot-service` pasan por él, y aparece como elemento propio en las vistas |
| Balanceo de Traefik (labels en cada réplica) | Traefik ya reparte en *round robin* entre contenedores con las mismas labels. Pero `bot-service` no pasa por Traefik, y los bots tendrían que entrar por el gateway. `round robin` reparte mal las conexiones largas. El patrón queda escondido dentro del gateway | Descartada |
| DNS de Docker (alias compartido) | Reparte por nombre sin saber si una réplica está sana. Los clientes guardan la IP resuelta | Descartada |
| Nginx (`reverse-proxy`) | Está en la red `edge` y no ve los servicios (escenario 3 del P3). Ponerlo en `services` rompe la segmentación | Descartada |

## 5. Implementación

| Archivo | Cambio |
|---|---|
| `docker-compose.yml` | Servicio nuevo `lobby-lb` (`haproxy:3.2.28-alpine`, igual que `rabbitmq-lb`): solo en la red `services` con IP fija `10.251.0.3`, `read_only`, `cap_drop: ALL`, `no-new-privileges`, healthcheck. Las labels de Traefik del router `lobby` (`/api/`) pasan de `lobby-manager` a `lobby-lb`. `lobby-manager` tiene `deploy.replicas: ${LOBBY_REPLICAS:-3}`, `FORWARDED_ALLOW_IPS: 10.251.0.3` y `DB_POOL_MAX: 5`. `bot-service` usa `LOBBY_URL: http://lobby-lb:8000` y depende de `lobby-lb` |
| `lobby-manager/haproxy.cfg` | `:8000` en modo HTTP hacia las réplicas: `leastconn`, `option http-no-delay`, chequeo `GET /healthz` cada segundo (`timeout check 3s`, `fall 3`), `server-template` de 10 plazas por DNS, `on-marked-down shutdown-sessions`, `retries 2` + `redispatch 1`. Log sin *query string* (el SSE lleva el token en `?token=`). Salud y estadísticas solo en `127.0.0.1:8404` |
| `lobby-manager/app/*` | Lo que hace al Lobby replicable y quita el tope de salas: escenario 2, [§5](escalamiento-horizontal.md#5-implementación) |
| `scripts/e2e.sh` | Revisa la salud de cada réplica. Sección nueva con 12 comprobaciones del balanceador y del escalamiento. Los tokens no quedan en el log de `lobby-lb` |
| `scripts/p4-lb-probe.py`, `scripts/p4-lb-evidence.sh` | Sonda de SSE entre réplicas y de salas, y generador de la evidencia (§7) |
| `perf/caso6-lobby/` | Caso de carga nuevo (k6) para las salas, con el mismo método que los casos del P3 |

**Orden de arranque.** Las réplicas arrancan en paralelo después de PostgreSQL y del broker. `lobby-lb` espera a que estén sanas, y `bot-service` espera a `lobby-lb`.

## 6. Qué cambia en la arquitectura

### 6.1 Antes y después

| Aspecto | Antes (`main`) | Después (`feature/p4-load-balancer`) |
|---|---|---|
| Instancias del Lobby | 1 proceso | N réplicas (3 por defecto), escalables en caliente |
| Punto de entrada al Lobby | Traefik → `lobby-manager`; bots → `lobby-manager` | Traefik → `lobby-lb` → réplicas; bots → `lobby-lb` → réplicas |
| Réplicas que pueden caer sin cortar la sala de espera | 0 | N − 1 |
| Salas activas | Máximo 10 | Sin tope |
| Contenedores | 16 | 19 (`lobby-lb` + 3 réplicas) |

### 6.2 Cambios en las vistas

| Vista | Cambio | Archivo |
|---|---|---|
| Despliegue | Contenedor `lobby-lb` (HAProxy) en la red `services` con IP fija `10.251.0.3`, y `bololo_lobby_lb` (`haproxy.cfg`) `«deployed_in»` en él. `lobby-manager` se dibuja como grupo `«replicas ×N»`, con `bololo_lobby` `«deployed_in»` en cada réplica. Rutas Traefik → `lobby-lb`, `bot-service` → `lobby-lb` y `lobby-lb` → réplicas | [`deployment-view.drawio`](../deployment-view.drawio), [`deployment-view.md`](../deployment-view.md), [`deployment-view-descripcion.md`](../deployment-view-descripcion.md) |
| Capas | En el T2, `bololo_lobby` lleva arriba una capa de balanceo (`lobby-lb`) y se marca como `×N réplicas`. En Datos e integración aparece el segmento "Fanout SSE (AMQP)" | [`layered-view.drawio`](../layered-view.drawio), [`layered-view.md`](../layered-view.md) |
| C&C | La actualiza otro integrante en el entregable. Cambios: (1) componente nuevo `bololo_lobby_lb` (balanceador, HAProxy). (2) C4 (gateway → Lobby) y C8 (bots → Lobby) terminan en `bololo_lobby_lb`. (3) Conector nuevo `bololo_lobby_lb → bololo_lobby` (HTTP, REST y SSE), con `bololo_lobby` marcado `×N`. (4) C13 (Lobby ↔ broker) suma el fanout `lobby.sse` (publica y consume eventos de sala). (5) La descripción de `bololo_lobby` deja de decir "un solo proceso" | — |
| Descomposición | Sin cambios: las funcionalidades del módulo `lobby` son las mismas | — |

## 7. Evidencia y prueba de rendimiento

La evidencia funcional se generó el 10 de diciembre de 2026 con `scripts/p4-lb-evidence.sh`, en Windows 11 con Docker Desktop (VM de 12 CPU y 3,6 GB). Ver [el README de la evidencia](evidencia/lb/README.md).

### 7.1 Reparto y SSE entre réplicas (`02-sse-entre-replicas.txt`)

El anfitrión sigue su sala por SSE y un visitante entra y sale 20 veces. Cada cambio es una petición nueva que el balanceador manda a cualquier réplica.

| Medida | Antes (`main` escalado a 3) | Después |
|---|---|---|
| Cambios que ve el anfitrión | **12 de 40** (28 perdidos: los atendió una réplica que no tenía su stream) | **40 de 40** |
| Latencia del evento (p50 / máx.) | 26 ms / 120 ms (solo de los que llegaron) | **20 ms / 128 ms** |
| Réplicas que atendieron peticiones | 3 | 3 |

### 7.2 Caída de la réplica con el SSE (`04-caida-replica.txt`)

Una sonda cambia la sala una vez por segundo durante 40 rondas (80 cambios). A los 10 s se mata con `SIGKILL` la réplica que tiene el stream del anfitrión (la que HAProxy muestra con una conexión abierta), y vuelve 20 s después.

| Medida | Resultado |
|---|---|
| Cambios aplicados / vistos por el anfitrión | **80 / 80**, 0 perdidos |
| Reconexiones del SSE | 1 (el stream pasó a otra réplica; la foto al reconectar cubre lo que pasó en el hueco) |
| Peticiones fallidas | 0. En una corrida anterior (con `fall 2`) falló 1 `join` que estaba en vuelo en la réplica que murió (`502`), y por eso el `leave` siguiente (`403`): ninguna política de reintento puede salvar un POST ya enviado |
| Latencia máxima de un evento | 1,7 s (el cambio que llegó durante la reconexión) |
| Tiempo hasta sacar la réplica | ~6 s (`UP` → `UP 2/3` → `UP 1/3` → `MAINT (resolution)` cuando su nombre sale del DNS). Con el chequeo anterior (1 s, `fall 2`) eran ~3 s; §7.5 explica el cambio |
| ¿El anfitrión sigue en la sala? | Sí: la presencia vive en PostgreSQL y el stream nuevo la renovó |
| Al volver la réplica | Reaparece `UP` sola, sin tocar el balanceador |

### 7.3 Prueba de rendimiento (`perf/caso6-lobby/`)

Caso nuevo `perf/caso6-lobby/lobby.js` (k6 2.4.0), con el método de los casos del Prototipo 3: cada usuario virtual crea una sala, un segundo jugador entra por código, el anfitrión la consulta, el visitante lista las salas y los dos salen (6 peticiones), y espera 1 s. Rampa de 15 s y 60 s sostenidos por nivel, `RATE_LIMIT=off` en el proxy, k6 en 4 CPU aparte. Mismo barrido con `--scale lobby-manager=1` y con 3, y la tabla de salas vacía al empezar cada configuración. Resultados en [`perf/caso6-lobby/resultados/`](../../perf/caso6-lobby/resultados/); la gráfica y la tabla salen de `perf/caso6-lobby/comparar.py`.

![Caso 6: 1 réplica frente a 3](../../perf/caso6-lobby/resultados/comparacion.png)

| Usuarios | Exitosas/s (1 → 3) | p95 ms (1 → 3) | Errores % (1 → 3) | CPU de la réplica más cargada % (1 → 3) | CPU de PostgreSQL % (1 → 3) |
|---|---|---|---|---|---|
| 50 | 150 → 269 | 652 → 122 | 0 → 0 | 105 → 104 | 68 → 84 |
| 100 | 164 → 303 | 1563 → 555 | 0 → 0 | 129 → 149 | 49 → 125 |
| 150 | 205 → **384** | 1408 → 569 | 0 → 0 | 104 → 123 | 54 → 129 |
| 200 | 212 → 307 | 2102 → 1388 | 0 → 0 | 107 → 157 | 54 → 121 |
| 300 | 203 → 347 | 3324 → 1844 | 0 → 0 | 138 → 140 | 46 → 125 |
| 400 | **217** → 317 | 4427 → 3279 | 0 → 0 | 120 → 156 | 48 → 163 |
| 600 | 178 → 340 | 6160 → 3974 | **42,5** → 0 | 131 → 153 | 55 → 143 |
| 800 | 82 → 300 | 6344 → 7012 | 84,1 → **8,5** | 104 → 130 | 59 → 156 |

"Exitosas/s" descuenta las respuestas con error. Con 1 réplica el total por segundo sigue subiendo a 800 usuarios (867 req/s), pero el 97 % son `503`: el proxy contesta rápido que no hay réplica.

**Lectura.**

- **1 réplica se satura en ~210 peticiones exitosas/s.** Su proceso está al 100 % de un núcleo desde 50 usuarios (Python con un solo *worker*) y el p95 crece con la cola. A 600 usuarios, HAProxy la saca por no contestar `/healthz` a tiempo y aparecen los `503`.
- **3 réplicas sostienen 300 a 384 exitosas/s hasta 800 usuarios**: ×1,6 a ×1,8 según el nivel. El p95 es 1,5 a 5 veces menor entre 50 y 300 usuarios. La rodilla (primer nivel con errores) pasa de 600 a 800 usuarios.
- **No escala ×3 porque el cuello pasa a PostgreSQL.** Con 1 réplica la base usa ~50 % de un núcleo; con 3 sube a 120 a 160 %, y la réplica más cargada sigue cerca del 100 % pero ya no es la única que trabaja. La base es una sola para todas las réplicas (§9).
- **Mismo host para todo.** k6, Nginx, Traefik, HAProxy, las réplicas y la base comparten la VM de 12 CPU. En producción cada réplica iría en otro nodo.
- **Una corrida por nivel.** Hay variación entre corridas: en una corrida anterior, 1 réplica con 50 usuarios dio 211 req/s y en esta 150. Las conclusiones se apoyan en la tendencia de todo el barrido, no en un nivel suelto.

### 7.4 Hallazgo: HAProxy retrasaba los eventos SSE

La primera medición con el balanceador dio una latencia de evento de **~240 ms**, frente a ~20 ms directo a una réplica. La causa: en modo HTTP, HAProxy agrupa los envíos pequeños (`MSG_MORE`) a la espera de más datos, y un evento SSE es justo eso, un envío pequeño. Con `option http-no-delay`, que el manual recomienda para tráfico interactivo, la latencia bajó a ~20 ms en los tres caminos (réplica directa, `lobby-lb` y Traefik). Se dejó comentado en `haproxy.cfg`.

### 7.5 Hallazgo: el chequeo de salud sacaba réplicas vivas

En la primera corrida del barrido, `lobby-lb` registró 201 bajas de réplicas, todas por `Layer7 timeout`: una réplica ocupada tardaba más de 1 s en contestar `/healthz`. Con `fall 2` salía del grupo y `shutdown-sessions` cortaba sus peticiones en curso, que llegaban al cliente como `502`; sin réplicas sanas, el resto recibía `503`. El monitor convertía la sobrecarga en caída. Se dejó `timeout check 3s` y `fall 3`: una réplica viva pero lenta sigue en el grupo, y una caída sale en ~6 s en lugar de ~3 s (§7.2).

### 7.6 Hallazgo: sin tope de salas, la lista crecía sin límite

La misma corrida dejó 4215 salas `WAITING` huérfanas: cuando una petición fallaba, el usuario virtual no alcanzaba a salir. `GET /api/lobbies` devolvía todas en cada llamada, con un `GROUP BY` sobre la tabla y 4000 objetos serializados en Python. Era una consecuencia directa de quitar el tope de 10. Ahora la lista trae solo las 50 salas en espera más recientes, con un índice parcial (`lobbies_waiting_created`); a las demás se entra por código. Los números de §7.3 son de la corrida repetida con ambos arreglos y con la tabla vacía al empezar cada configuración.

### 7.7 Seguridad del Prototipo 3 (`06-seguridad.txt`)

| Escenario del P3 | Cómo se mantiene |
|---|---|
| 1 · Secure Channel (T12, tokens en logs) | El log de `lobby-lb` usa `%HPO` (ruta sin *query string*): `/api/lobbies/<id>/events` sin el `?token=`. 0 apariciones de `token=`. `e2e.sh` lo comprueba |
| 2 · Reverse Proxy | Ni `lobby-lb` ni las réplicas publican puertos. El proxy expuesto no resuelve `lobby-lb` ni `lobby-manager` (`bad address`) |
| 3 · Network Segmentation | `lobby-lb` está solo en `services`, con IP fija. No entra en `lobby-data` ni en `messaging`. Las réplicas solo confían en `X-Forwarded-*` de `10.251.0.3` |
| 5 · Rate Limiting | Sin cambios: el límite por IP sigue en Nginx, delante de todo. `e2e.sh` pasa la sección completa |
| Endurecimiento | `lobby-lb` corre como `rabbitmq-lb`: disco de solo lectura, `cap_drop: ALL`, `no-new-privileges`, usuario `haproxy` (uid 99) |

## 8. Compromisos

| Se gana | Cuesta |
|---|---|
| Capacidad del Lobby: ×1,8 con 3 réplicas en el caso 6 (384 frente a 217 peticiones exitosas/s), hasta el siguiente cuello (PostgreSQL) | **Un salto de red más** en cada petición al Lobby (Traefik → HAProxy → réplica), ~1 a 3 ms |
| La sala de espera sobrevive a la caída de una réplica: 0 cambios perdidos | **Un contenedor más** (~10 MiB), que es instancia única (§9) |
| Escalar en caliente sin tocar el balanceador (hasta 10 réplicas) | **Conexiones a PostgreSQL**: cada réplica abre hasta 5. Con 10 réplicas son 50 de las 100 que admite la base |
| Sin tope de salas | **Una petición en vuelo** en la réplica que muere se pierde (`502`): reintentar un POST ya enviado podría aplicarlo dos veces |
| | **El rediseño del escenario 2**: eventos por RabbitMQ y presencia en la base, en lugar de memoria |

## 9. Riesgos residuales y trabajo futuro

1. **`lobby-lb` es una instancia única.** No guarda estado y Docker lo reinicia en menos de un segundo, pero mientras tanto no hay Lobby. En producción: dos balanceadores con IP virtual (keepalived) o el balanceador del proveedor.
2. **Las réplicas corren en el mismo host.** El balanceo reparte núcleos de una máquina. En producción cada réplica iría en otro nodo.
3. **El siguiente cuello es compartido.** Todas las réplicas usan el mismo PostgreSQL (`bololo_lobby_db`) y el mismo `game-logic`. Más salas no significa más partidas bien atendidas: la rodilla de `game-logic` en el P3 era ~4 partidas simultáneas.
4. **El `server-template` tiene 10 plazas.** Para más réplicas hay que subir el número en `haproxy.cfg`.

## 10. Cómo usarlo (equipo)

```bash
docker compose up -d --build --wait                         # 3 réplicas por defecto (LOBBY_REPLICAS)
docker compose ps lobby-lb lobby-manager
docker compose exec lobby-lb wget -qO- 'http://127.0.0.1:8404/stats;csv'   # réplicas vistas por HAProxy
docker compose up -d --no-recreate --scale lobby-manager=5 lobby-manager   # escalar en caliente
docker compose exec -T lobby-manager python - --rondas 10 --salas 15 < scripts/p4-lb-probe.py
./scripts/e2e.sh                                            # sección "Load Balancer y escalamiento horizontal"
./scripts/p4-lb-evidence.sh despues                         # regenera la evidencia (~3 min)
bash scripts/live-reliability.sh                            # compara caída con 1 réplica y tolerancia con 3
```

- Para simular una caída: `docker kill <id de una réplica>` (`docker compose ps -q lobby-manager`). Para que vuelva: `docker start <id>`.
- `docker compose exec lobby-manager ...` entra a la réplica 1. Para otra: `--index 2`.
- Prueba de carga: ver [`perf/caso6-lobby/`](../../perf/caso6-lobby/) y §7.3.
- `live-reliability.sh` necesita `k6` instalado y ejecutarse desde Bash. Con 1 réplica detiene la única instancia antes de la carga y espera que fallen todas las operaciones del Lobby; con 3, mata una durante la carga y espera que las otras dos sigan atendiendo. Usa `RATE_LIMIT=off` temporalmente y restaura la escala y la configuración al terminar. `VUS` y `DURATION` ajustan la carga (por defecto 20 y `30s`).

## 11. Guion de la demo (3 a 4 minutos)

1. **El problema (30 s).** `antes/02`: con 3 réplicas sin rediseño, el anfitrión no ve parte de los cambios. `antes/03`: al llegar a 10 salas activas, las siguientes reciben `409 lobby_limit_reached`.
2. **El balanceador (45 s).** Estadísticas de HAProxy: 3 réplicas `UP` con peticiones repartidas. Escalar a 5 en vivo y ver aparecer `lobby4` y `lobby5` sin reiniciar nada.
3. **Caída en vivo (60 s).** Abrir la sala de espera en el navegador, matar la réplica que tiene el stream (`docker kill`) y hacer entrar a otro jugador: el navegador reconecta y lo ve.
4. **Rendimiento (60 s).** Gráficas del caso 6: throughput y p95 con 1 y con 3 réplicas.

## 12. Referencias

- Diapositivas del curso: Load Balancer Pattern; balanceo de carga frente a clúster.
- Bass, Clements y Kazman, *Software Architecture in Practice*, 4.ª ed., cap. 9: tácticas de rendimiento (gestionar recursos).
- HAProxy 3.2: [Configuration Manual](https://docs.haproxy.org/3.2/configuration.html) (`balance leastconn`, `server-template`, `option http-no-delay`, `option redispatch`, `on-marked-down`).
