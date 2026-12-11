# Escenario de rendimiento y escalabilidad 2 · Escalamiento horizontal del Lobby

| | |
|---|---|
| Atributo de calidad | **Escalabilidad** (capacidad que crece al agregar instancias) del servicio de salas |
| Tácticas | Gestionar recursos: **introducir concurrencia** (N procesos atienden a la vez), **mantener múltiples copias de cómputo** (réplicas sin estado propio). Estado compartido fuera del proceso: **publicar-suscribir** para los eventos y la base de datos para la presencia |
| Patrón | **Escalamiento horizontal** (*scale-out*) con réplicas sin estado y un *backplane* de eventos en el broker |
| Rama | `feature/p4-load-balancer` (desde `main` @ `0b1cd65`) |
| Responsable | Esteban |
| Evidencia | [`docs/p4/evidencia/lb/`](evidencia/lb/) · prueba de rendimiento en [`perf/caso6-lobby/`](../../perf/caso6-lobby/) |
| Escenario hermano | [Load Balancer](load-balancer.md) (escenario 1): cómo se reparte el tráfico entre las réplicas |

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
11. [Guion de la demo (2 a 3 minutos)](#11-guion-de-la-demo-2-a-3-minutos)
12. [Referencias](#12-referencias)

---

## 1. Estado antes del cambio

El escenario 1 pone un balanceador delante del Lobby. Eso solo sirve si las réplicas son intercambiables, y en `main` no lo eran. Las reglas de dominio ya estaban en PostgreSQL (candados `FOR UPDATE`, consumidor idempotente de `game.ended`, barrido con `UPDATE … RETURNING`). Lo que ataba el Lobby a un proceso era esto:

| Estado en memoria | Qué falla con 2 réplicas | Dónde estaba |
|---|---|---|
| **Suscripciones SSE** (`_subs`): cada evento se difundía solo a los streams abiertos en el mismo proceso | El anfitrión tiene su stream en la réplica A. Un `join`, `start_game` o `lobby_closed` atendido por B no le llega. La sala de espera se queda congelada y el jugador no se entera de que la partida empezó | `app/events.py` (P3) |
| **Presencia**: un temporizador de 30 s por jugador sin stream, en el proceso que tenía su SSE | A puede sacar por "ausente" a un jugador que reconectó en B. Si A muere, sus temporizadores desaparecen y nadie saca a los ausentes | `app/events.py` (P3) |
| **Outbox de resultados**: leer pendientes, publicar y marcar, en pasos separados | Dos réplicas leen el mismo resultado pendiente y publican `game.finished` dos veces | `app/main.py`, `app/service.py` (P3) |
| **Tope de 10 salas** con un candado global para contarlas | Limitaba a 40 jugadores por diseño. Con réplicas, el candado además serializa todas las creaciones | `app/service.py`, `app/config.py` (P3) |

`docs/deployment-view.md` del P3 lo dejó escrito como limitación: el Lobby "hoy no se puede replicar sin cambiar el diseño".

## 2. Escenario de calidad

| | |
|---|---|
| **Fuente** | Operador de la plataforma (decide cuántas réplicas correr) y la carga de jugadores |
| **Estímulo** | Aumenta la demanda de salas y el operador agrega réplicas en caliente (`--scale lobby-manager=5`), o una réplica desaparece |
| **Artefacto** | `bololo_lobby`: su difusión de eventos, su presencia y su outbox |
| **Entorno** | Operación normal, con el sistema en uso y salas de espera abiertas |
| **Respuesta** | Las réplicas nuevas reciben tráfico sin reiniciar nada. Cualquier réplica atiende cualquier petición y cualquier stream: un cambio hecho en una llega a los SSE de todas. La presencia y los resultados quedan consistentes sin importar cuántas réplicas haya. No hay tope de salas |
| **Medida** | 3 → 5 → 3 réplicas sin reiniciar `lobby-lb` y con las 5 atendiendo tráfico. **40 de 40** cambios vistos con 3 réplicas (p50 20 ms), frente a 12 de 40 en `main` escalado igual. **15 de 15** salas creadas. Con 3 réplicas, **×1,8** peticiones exitosas por segundo frente a 1 (384 frente a 217) y la rodilla pasa de 600 a 800 usuarios (§7.4) |
| **Táctica** | §3.2 |
| **Patrón** | Escalamiento horizontal con réplicas sin estado y *backplane* de eventos |
| **Implementación** | Exchange fanout `lobby.sse` en el clúster RabbitMQ, columna `lobby_players.last_seen` en PostgreSQL, outbox con `SKIP LOCKED`, `deploy.replicas` en `docker-compose.yml`. Detalle en §5 |
| **Evidencia** | SSE entre réplicas, sin tope de salas, escalado en caliente, pruebas automáticas con dos réplicas reales y barrido de carga 1 frente a 3. Detalle en §7 |
| **Compromisos** | Cada evento de sala hace un viaje de ida y vuelta al broker, y la presencia escribe en la base cada pocos segundos. Detalle en §8 |

## 3. El patrón aplicado a Bololó

### 3.1 Sacar el estado del proceso

El escalamiento horizontal agrega instancias iguales en lugar de una más grande. Para eso cada instancia tiene que poder atender cualquier petición, así que el estado compartido sale del proceso:

| Estado | Antes | Después |
|---|---|---|
| Salas, jugadores, partidas | PostgreSQL | PostgreSQL (sin cambio) |
| Difusión de eventos de sala | Memoria del proceso | **Exchange fanout `lobby.sse`** en el clúster RabbitMQ. Cada réplica publica ahí y escucha con una cola propia |
| Presencia (quién tiene la sala abierta) | Temporizadores en memoria | **`lobby_players.last_seen`** en PostgreSQL, renovada por cada stream |
| Resultados pendientes de publicar | Leer y marcar en pasos separados | Una transacción con `FOR UPDATE … SKIP LOCKED` |
| Streams SSE abiertos | Memoria del proceso | Memoria del proceso (es una conexión TCP; si la réplica muere, el navegador reconecta en otra) |

### 3.2 Tácticas

| Categoría | Táctica | Dónde |
|---|---|---|
| Gestionar recursos | **Introducir concurrencia** | N procesos de uvicorn en paralelo. Antes, uno solo por diseño |
| Gestionar recursos | **Mantener múltiples copias de cómputo** | `deploy.replicas: ${LOBBY_REPLICAS:-3}` y `--scale` en caliente |
| Gestionar recursos | Reducir la contención | Se quita el candado global del tope de salas. El código de sala único se garantiza con la restricción `UNIQUE` y un reintento |
| Integración | **Publicar-suscribir** | Fanout `lobby.sse`: el emisor no sabe cuántas réplicas hay ni cuál tiene el stream |
| Confiabilidad | Resincronización | Cada stream reenvía la foto de su sala en cada latido, y todos la reenvían cuando su réplica conecta o reconecta el fanout. Un evento perdido se repara en 15 s como máximo |

### 3.3 Cómo viaja un evento

```
jugador → lobby-lb → réplica B: POST /api/lobbies/join
  réplica B: commit en PostgreSQL
  réplica B: publica {lobby, evento, datos} en el fanout lobby.sse
  RabbitMQ copia el mensaje a la cola de cada réplica (A, B, C)
  cada réplica lo entrega a sus streams abiertos de esa sala
  la réplica A tiene el SSE del anfitrión → event: lobby
```

El token de partida (`game_starting`) es una excepción: el broker no lo lleva. El mensaje dice qué partida empezó y cada réplica firma el token de cada jugador que tiene conectado, con la clave privada que ya montaban. Así un token nunca pasa por la red del broker ni queda en una cola.

Si el broker no responde en 1 s, la réplica entrega el evento a sus propios streams y registra una advertencia. Ningún evento perdido queda perdido: en cada latido (cada 15 s) el stream reenvía la foto de la sala leída de PostgreSQL, y al conectar o reconectar el fanout cada réplica la reenvía a todos sus streams.

## 4. Opciones evaluadas y decisión

### 4.1 Por dónde difundir los eventos entre réplicas

| Opción | A favor | En contra | Decisión |
|---|---|---|---|
| **A. Fanout en RabbitMQ** | El clúster ya existe, es de 3 nodos (escenario de confiabilidad 3) y el Lobby ya tiene conexión y credenciales. Una cola exclusiva por réplica se borra sola al morir | Un salto más por evento. Si el publish falla tras el commit, el evento se pierde (lo cubre la foto al reconectar) | **Elegida** |
| B. `LISTEN/NOTIFY` de PostgreSQL | Mismo sistema que el estado | Necesita una conexión dedicada por réplica fuera del pool. Carga del notificador en la base que ya es el siguiente cuello. Límite de 8 KB por mensaje | Descartada |
| C. Redis pub/sub | Hecho para esto | Un contenedor y una dependencia nuevos, con su endurecimiento y segmentación | Descartada |
| D. Afinidad de sesión (cada sala en una réplica) | Sin backplane | Los jugadores de una sala entran por peticiones distintas. HAProxy tendría que enrutar por sala leyendo la URL y el cuerpo. Si muere la réplica, la sala se pierde | Descartada |

### 4.2 Presencia

| Opción | Decisión |
|---|---|
| **Columna `last_seen` + barrido** | **Elegida**. Cualquier réplica la renueva y cualquier réplica la barre. Sobrevive a la caída de la réplica que tenía el stream |
| Temporizadores en memoria con el fanout avisando las reconexiones | Descartada: si muere la réplica, los temporizadores mueren con ella |

## 5. Implementación

| Archivo | Cambio |
|---|---|
| `rabbitmq/topology.json` | Exchange `lobby.sse` (fanout, durable). `test_broker_topology.py` lo comprueba |
| `lobby-manager/app/broker.py` | `RabbitFanout`: con `connect_robust` declara una cola exclusiva y *auto-delete* (`lobby.sse.<host>.<hex>`), la liga al fanout y entrega cada mensaje a `LobbyEvents.deliver`. Si algo falla vuelve a empezar. Al conectar y al reconectar llama a `LobbyEvents.resync`. Publica con 1 s de timeout |
| `lobby-manager/app/events.py` | `LobbyEvents` publica cada evento al fanout y solo entrega localmente lo que recibe de él, también en la réplica de origen: un solo camino. `game_starting` firma por jugador en la réplica que lo entrega. Se quitan los temporizadores de presencia |
| `lobby-manager/app/api.py` | El SSE marca presencia al conectar, en cada latido (`min(15 s, gracia / 2)`) y al cerrarse, para que la gracia cuente desde el cierre. En cada latido y en cada resincronización reenvía la foto de la sala, y termina si el jugador ya no está en ella. Un error de la BD en el latido no corta el stream |
| `lobby-manager/app/service.py` | `touch_presence` y `leave_absent_players` (salas `WAITING` con `last_seen` vencido). La salida por ausencia vuelve a revisar `last_seen` bajo el candado de la sala, así que no saca a quien volvió mientras otra réplica barría. `publish_pending_results`: un resultado por transacción con `FOR UPDATE OF r SKIP LOCKED`. `create_lobby` sin candado ni conteo: el `INSERT` va en un *savepoint* y reintenta si el código choca. `list_lobbies` devuelve solo las 50 salas en espera más recientes (sin tope, la lista no tendría fin) |
| `lobby-manager/app/main.py` | Barrido cada `gracia / 3` (10 s): ausentes y partidas vencidas |
| `lobby-manager/app/schema.sql` | Índice parcial `lobbies_waiting_created` para la lista. `ALTER TABLE lobby_players ADD COLUMN IF NOT EXISTS last_seen TIMESTAMPTZ`. Nula hasta que el jugador abre el SSE por primera vez, para no sacar a quien nunca lo abrió (como en el P3) |
| `lobby-manager/app/config.py`, `db.py`, `errors.py` | Se quitan `max_lobbies`, el candado del tope y el error `lobby_limit_reached`. Pool configurable (`DB_POOL_MAX`, 5 por defecto) |
| `lobby-manager/tests/test_replicas.py` | Pruebas nuevas: dos `LobbyEvents` sobre un fanout falso (entrega cruzada, token por réplica, cierre, respaldo local y resincronización) y dos apps uvicorn reales sobre la misma base (un cambio en una llega al SSE de la otra; la presencia es compartida) |
| `docker-compose.yml` | `deploy.replicas: ${LOBBY_REPLICAS:-3}` en `lobby-manager` |

Pruebas: **88 pasan** (`pytest` en `lobby-manager/` contra PostgreSQL 16).

## 6. Qué cambia en la arquitectura

### 6.1 Antes y después

| Aspecto | Antes (`main`) | Después |
|---|---|---|
| Procesos del Lobby | 1, por diseño | N (3 por defecto), escalables en caliente |
| Difusión SSE | En memoria del proceso | Fanout `lobby.sse` en el clúster RabbitMQ |
| Presencia | Temporizadores en memoria | `last_seen` en PostgreSQL + barrido cada 10 s |
| Tope de salas | 10 | Ninguno |
| Colas en RabbitMQ | Fijas | Las fijas + una temporal por réplica (`lobby.sse.*`) |

### 6.2 Cambios en las vistas

Los cambios de vista de los dos escenarios van juntos en [`load-balancer.md` §6.2](load-balancer.md#62-cambios-en-las-vistas). Los que vienen de este escenario: `bololo_lobby` marcado `×N` en despliegue y capas, el segmento "Fanout SSE (AMQP)" en la vista de capas y, en la C&C, el conector C13 con el fanout `lobby.sse`.

## 7. Evidencia y prueba de rendimiento

### 7.1 SSE entre réplicas (`02-sse-entre-replicas.txt`)

Con 3 réplicas, el anfitrión vio **40 de 40** cambios hechos por peticiones repartidas entre ellas (p50 20 ms, máx. 128 ms). En `main` escalado a 3 sin rediseño vio **12 de 40**: los otros 28 los atendieron réplicas que no tenían su stream.

### 7.2 Sin tope de salas (`03-sin-tope-de-salas.txt`)

15 jugadores crean 15 salas: **15 de 15** creadas, con 15 códigos distintos. En `main` se crearon 8 y las otras 7 recibieron `409 lobby_limit_reached`: el tope cuenta todas las salas activas del sistema y ya había 2 abiertas, así que se llegó a 10 con la octava. La prueba `test_quince_creaciones_simultaneas_crean_quince_salas_con_codigos_distintos` lo hace con las 15 en paralelo.

### 7.3 Escalar en caliente (`05-escalar-en-caliente.txt`)

| Paso | Resultado |
|---|---|
| `--scale lobby-manager=5` | 5 réplicas `healthy`; HAProxy las muestra `UP` en segundos; el fanout tiene 5 colas ligadas |
| Tráfico después de escalar | Las 5 réplicas atienden peticiones (`stot` crece en todas) |
| Volver a 3 | Las 2 sobrantes salen del grupo y sus colas se borran solas |
| `lobby-lb` | No se reinició (mismo `StartedAt`) |

### 7.4 Prueba de rendimiento: 1 réplica frente a 3 (`perf/caso6-lobby/`)

El barrido completo y su lectura están en [`load-balancer.md` §7.3](load-balancer.md#73-prueba-de-rendimiento-perfcaso6-lobby). En resumen: con 3 réplicas, **×1,6 a ×1,8** peticiones exitosas por segundo (pico de 384 frente a 217), p95 de 1,5 a 5 veces menor hasta 300 usuarios, y errores desde 800 usuarios en lugar de 600. El aumento no llega a ×3 porque el siguiente cuello es la base compartida: la CPU de PostgreSQL pasa de ~50 % a 120 a 160 %.

![Caso 6: 1 réplica frente a 3](../../perf/caso6-lobby/resultados/comparacion.png)

## 8. Compromisos

| Se gana | Cuesta |
|---|---|
| El Lobby escala agregando réplicas, en caliente | **Cada evento va y vuelve del broker**: el evento lo ve el anfitrión en ~20 ms (p50), frente a ~1 ms en memoria. Una acción espera hasta 1 s si el broker no responde |
| Una réplica puede morir sin que la sala de espera se congele ni saque a nadie | **Carga de los latidos en la base**: por stream, un `UPDATE` de presencia y una lectura de la sala cada 15 s. Con 1000 jugadores en salas de espera son ~67 escrituras y ~67 lecturas por segundo |
| Sin tope de salas ni candado global en la creación | **Un evento puede llegar tarde** si el commit funciona y el publish falla: lo trae la foto del siguiente latido, hasta 15 s después |
| Resultados publicados una sola vez con N réplicas | **Dependencia del broker para la sala de espera**: sin RabbitMQ, los cambios llegan al instante solo a los streams de la misma réplica, y a los demás con el latido (≤ 15 s). Lo atenúa el clúster de 3 nodos |
| | **Salida por ausencia menos precisa**: entre 30 y 40 s (gracia + intervalo del barrido), antes 30 s exactos |
| | **La lista de salas es parcial**: `GET /api/lobbies` trae las 50 más recientes. Con el tope de 10 siempre estaban todas |

## 9. Riesgos residuales y trabajo futuro

1. **PostgreSQL es compartido.** Más réplicas del Lobby suman conexiones y escrituras sobre una sola base. El barrido muestra que la base es el siguiente cuello (§7.4): con 3 réplicas su CPU pasa de ~50 % a 120 a 160 %. El siguiente paso es un pool externo (PgBouncer) o réplicas de lectura para `GET /api/lobbies`.
2. **`game-logic` no escala igual.** Cada partida vive en la memoria de un proceso con sus WebSockets. Escalarlo pide enrutar por `gameId` (afinidad en el balanceador) y no se hizo en este prototipo.
3. **Sin tope de salas, el abuso lo frena solo el límite por IP** de Nginx (escenario 5 del P3). Una sala abandonada se cierra cuando su último jugador sale por ausencia.

## 10. Cómo usarlo (equipo)

```bash
LOBBY_REPLICAS=5 docker compose up -d --wait                              # arrancar con 5
docker compose up -d --no-recreate --scale lobby-manager=5 lobby-manager  # o escalar en caliente
docker compose exec rabbitmq-1 rabbitmqctl -q list_bindings source_name destination_name | grep lobby.sse   # una cola por réplica
cd lobby-manager && pytest tests/test_replicas.py                         # necesita DATABASE_URL de pruebas
```

- `LOBBY_REPLICAS` admite hasta 10 (plazas del `server-template` de `lobby-lb`).
- Cada réplica abre hasta `DB_POOL_MAX` conexiones a PostgreSQL (5 por defecto, la base admite 100).

## 11. Guion de la demo (2 a 3 minutos)

1. **Por qué no bastaba escalar (30 s).** `antes/02`: `main` con 3 réplicas, el anfitrión no ve parte de los cambios.
2. **Escalar en caliente (45 s).** `--scale lobby-manager=5`: aparecen 5 colas `lobby.sse.*` en RabbitMQ y 5 servidores en HAProxy.
3. **Una sala, muchas réplicas (45 s).** Dos navegadores en la misma sala: cada acción entra por una réplica distinta y ambos la ven.
4. **Números (30 s).** Gráficas del caso 6: 1 réplica frente a 3.

## 12. Referencias

- Bass, Clements y Kazman, *Software Architecture in Practice*, 4.ª ed., cap. 9: tácticas de rendimiento (introducir concurrencia, mantener múltiples copias de cómputo).
- Diapositivas del curso: escalabilidad horizontal y vertical; publicar-suscribir.
- RabbitMQ: [Exchanges (fanout)](https://www.rabbitmq.com/docs/exchanges), [Queues (exclusive, auto-delete)](https://www.rabbitmq.com/docs/queues).
- PostgreSQL 16: [`SELECT … FOR UPDATE SKIP LOCKED`](https://www.postgresql.org/docs/16/sql-select.html#SQL-FOR-UPDATE-SHARE).
