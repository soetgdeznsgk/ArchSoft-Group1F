# Escenario de interoperabilidad · Broker Pattern (eventos entre servicios)

| | |
|---|---|
| Atributo de calidad | **Interoperabilidad**: que componentes en lenguajes distintos intercambien información y la usen correctamente, sin conocerse entre sí |
| Tácticas | Localizar: **descubrir el servicio** (el broker media, los extremos no se conocen). Gestionar interfaces: **orquestar** (el exchange enruta por tema) y **adaptar la interfaz** (contrato de eventos JSON común) |
| Patrón | **Broker**: un intermediario (RabbitMQ) recibe los eventos de un productor y los entrega a los consumidores suscritos, desacoplando a unos de otros |
| Rama | `feature/p4-broker-interop` (desde `main`) |
| Responsable | ______________________ |
| Evidencia | [`docs/p4/evidencia/broker/`](evidencia/broker/) |
| Nota | El patrón **ya está implementado** en el sistema (RabbitMQ con exchange topic, colas *quorum* y DLQ). Este escenario lo identifica, lo documenta y demuestra que el sistema **responde** a un escenario de interoperabilidad, sin agregar lógica nueva |
| Alcance | Este escenario analiza el broker desde la **interoperabilidad** (cómo cooperan servicios en lenguajes distintos). Su **confiabilidad** (clúster de 3 nodos, tolerancia a la caída de un nodo) se trata aparte en [`cluster_tested.md`](cluster_tested.md); aquí solo se menciona como propiedad que refuerza el intercambio |

## Contenido

1. [Estado actual](#1-estado-actual)
2. [Escenario de calidad](#2-escenario-de-calidad)
3. [El patrón aplicado a Bololó](#3-el-patrón-aplicado-a-bololó)
4. [Opciones evaluadas y decisión](#4-opciones-evaluadas-y-decisión)
5. [Implementación](#5-implementación)
6. [Qué muestran las vistas](#6-qué-muestran-las-vistas)
7. [Evidencia](#7-evidencia)
8. [Compromisos](#8-compromisos)
9. [Riesgos residuales y trabajo futuro](#9-riesgos-residuales-y-trabajo-futuro)
10. [Cómo usarlo (equipo)](#10-cómo-usarlo-equipo)
11. [Guion de la demo (3 a 4 minutos)](#11-guion-de-la-demo-3-a-4-minutos)
12. [Referencias](#12-referencias)

---

## 1. Estado actual

Bololó es un sistema de microservicios en **cinco lenguajes distintos**: Go (`game-logic`), Java (`auth`), Python (`lobby-manager`, `ratings-service`), Elixir (`bot-service`) y Node.js (`web-ssr`). Para funcionar, esos componentes tienen que entenderse entre sí: ese es el problema de interoperabilidad, y el sistema ya lo resuelve con contratos comunes.

| Mecanismo | Dónde | Formato / contrato |
|---|---|---|
| REST síncrono | Peticiones del cliente y entre servicios (`/auth/`, `/api/`, `/internal/games`) | JSON sobre HTTP; contrato OpenAPI en [`lobby-manager/docs/openapi.json`](../../lobby-manager/docs/openapi.json) |
| WebSocket | La partida en tiempo real (`/ws/games/{id}`) | JSON sobre WebSocket |
| SSE | La sala de espera (`/api/lobbies/{id}/events`) | `text/event-stream` |
| **Mensajería asíncrona (eventos)** | Fin de partida y ranking | **JSON sobre AMQP, exchange topic `bololo.events`** |

Este escenario se centra en el último, el **Broker**, porque es el punto donde tres servicios en lenguajes distintos cooperan sin conocerse. La topología ya está declarada en [`rabbitmq/topology.json`](../../rabbitmq/topology.json):

| Elemento | Valor |
|---|---|
| Exchange | `bololo.events`, tipo **topic**, durable |
| Cola | `lobby.game-ended` (quorum, con DLQ `lobby.dead`), ligada por `routing_key = game.ended` |
| Cola | `ratings.game-finished` (quorum, con DLQ `bololo.events.dead`), ligada por `routing_key = game.finished` |
| Mensajes | Persistentes (sobreviven a un reinicio del broker) |

## 2. Escenario de calidad

| | |
|---|---|
| **Fuente** | El servicio `game-logic` (Go) al terminar una partida |
| **Estímulo** | Debe comunicar el resultado a otros servicios en lenguajes distintos (`lobby-manager` y `ratings-service`, en Python) que no conoce directamente, y la información debe usarse correctamente en cada uno |
| **Artefacto** | El broker `bololo_mq` (RabbitMQ) y el contrato de eventos (`game.ended`, `game.finished`); conectores C13–C15 de la vista C&C |
| **Entorno** | Operación normal, e incluso con un consumidor caído en el momento del evento |
| **Respuesta** | `game-logic` publica un evento JSON en el exchange, sin saber quién lo consume. El broker lo entrega a los suscritos por su *routing key*. Cada servicio lo interpreta en su propio lenguaje. Si un consumidor está caído, el mensaje espera en su cola; si un mensaje no se puede procesar, va a la cola muerta (DLQ) |
| **Medida** | El resultado viaja **Go → Python → Python** sin acoplamiento directo. Con `ratings-service` apagado, `game.finished` queda en `ratings.game-finished` y se procesa al reencenderlo: **0 eventos perdidos**. Un mensaje inválido termina en la DLQ, no bloquea la cola. El productor y el consumidor solo comparten el **formato del evento**, no su código |
| **Táctica** | Localizar (descubrir el servicio vía el broker) y gestionar interfaces (orquestar por tema, contrato JSON común) |
| **Patrón** | Broker (publish/subscribe con RabbitMQ) |
| **Implementación** | Exchange topic `bololo.events`, colas quorum con DLQ y mensajes persistentes en `rabbitmq/topology.json`; productores y consumidores en `game-logic/internal/broker`, `lobby-manager/app/broker.py` y `result_consumer.py`, `ratings-service/app/consumer.py`. Detalle en §5 |
| **Evidencia** | Flujo del evento entre los tres servicios; consumidor caído y recuperación; DLQ. Detalle en §7 |
| **Compromisos** | Se gana desacoplamiento y entrega garantizada entre lenguajes distintos. Cuesta un componente de infraestructura (el broker) y comunicación eventual, no inmediata. Detalle en §8 |

## 3. El patrón aplicado a Bololó

### 3.1 Qué desacopla

El fin de una partida involucra a tres servicios que **no deben conocerse**:

1. `game-logic` (Go) termina la partida y necesita avisar el resultado.
2. `lobby-manager` (Python) necesita cerrar la sala y registrar quién ganó.
3. `ratings-service` (Python) necesita actualizar el ranking Elo.

Sin broker, `game-logic` tendría que llamar por REST a los otros dos, conocer sus URLs, reintentar si alguno está caído y romperse si cambian. Con el broker, solo **publica un evento** y se olvida. Quien le interese, se suscribe.

### 3.2 El flujo de eventos

```mermaid
sequenceDiagram
    autonumber
    participant G as game-logic (Go)
    participant MQ as bololo.events (RabbitMQ)
    participant L as lobby-manager (Python)
    participant R as ratings-service (Python)
    G->>MQ: publica game.ended (JSON, persistente)
    MQ->>L: entrega a cola lobby.game-ended (routing_key game.ended)
    Note over L: cierra la sala, registra el resultado
    L->>MQ: publica game.finished (JSON)
    MQ->>R: entrega a cola ratings.game-finished (routing_key game.finished)
    Note over R: actualiza el ranking Elo
```

### 3.3 Tácticas de interoperabilidad

| Táctica | Dónde |
|---|---|
| **Descubrir el servicio** (localizar) | Los extremos no se conocen: el exchange `bololo.events` media entre ellos. `game-logic` no sabe que `ratings` existe |
| **Orquestar** la interacción | El tipo `topic` enruta cada evento por su *routing key* (`game.ended`, `game.finished`) a la cola correcta |
| **Adaptar la interfaz** | El contrato es el **evento JSON**, no la API de cada servicio. Go serializa a JSON y Python lo deserializa; ninguno depende del lenguaje del otro |

### 3.4 Lo que hace robusto el intercambio entre servicios

Propiedades del broker que garantizan que la información llegue y se use bien entre servicios en lenguajes distintos (la tolerancia a fallos del propio broker se analiza en [`cluster_tested.md`](cluster_tested.md)):

| Propiedad | Cómo |
|---|---|
| El evento no se pierde si un consumidor está caído | Colas **durables** y mensajes **persistentes**: el evento espera en la cola hasta que el consumidor vuelve |
| Un mensaje que no se puede procesar no bloquea el intercambio | **Dead-letter queues**: `lobby.game-ended.dead` y `ratings.game-finished.dead` |
| No se procesa dos veces | `ratings-service` registra las partidas ya aplicadas (`processed_games`); un evento repetido se ignora |

## 4. Opciones evaluadas y decisión

### 4.1 Cómo comunicar el fin de partida

| Opción | A favor | En contra | Decisión |
|---|---|---|---|
| **A. Broker de eventos (RabbitMQ)** | Desacopla productor y consumidores; entrega garantizada aunque uno esté caído; el productor no conoce a los consumidores; agregar un consumidor nuevo no toca a `game-logic` | Un componente de infraestructura más; la comunicación es eventual, no inmediata | **Elegida** (ya implementada) |
| B. Llamadas REST directas entre servicios | Simple, sin infraestructura extra | `game-logic` tendría que conocer las URLs de lobby y ratings, reintentar manualmente y romperse si uno está caído. Acoplamiento fuerte | Descartada |
| C. Base de datos compartida (polling) | Sin broker | Rompe "base de datos por servicio"; acopla esquemas; ineficiente | Descartada |

### 4.2 Qué tipo de exchange

| Opción | En contra | Decisión |
|---|---|---|
| **topic** | — | **Elegida**: enruta por *routing key* (`game.ended`, `game.finished`), y permite agregar temas nuevos sin tocar los existentes |
| direct | Menos flexible para agregar patrones de routing | Descartada |
| fanout | Mandaría todo a todas las colas; lobby recibiría eventos de ratings y viceversa | Descartada (sí se usa, pero solo para las DLQ) |

## 5. Implementación

Ningún código se agregó para este escenario; el patrón ya existe. Estos son los archivos donde vive:

| Archivo | Rol |
|---|---|
| [`rabbitmq/topology.json`](../../rabbitmq/topology.json) | Declara el exchange `bololo.events` (topic), las colas quorum con sus DLQ y los *bindings* por *routing key*. Se importa al arrancar el broker |
| `game-logic/internal/broker/` | **Productor**: `game-logic` publica `game.ended` en el exchange, con confirmación de publicación (*publisher confirms*) |
| [`lobby-manager/app/result_consumer.py`](../../lobby-manager/app/result_consumer.py) | **Consumidor**: recibe `game.ended`, cierra la sala y registra el resultado |
| [`lobby-manager/app/broker.py`](../../lobby-manager/app/broker.py) | **Productor**: publica `game.finished` (patrón *outbox* para no perderlo) |
| [`ratings-service/app/consumer.py`](../../ratings-service/app/consumer.py) | **Consumidor**: recibe `game.finished` y actualiza el ranking Elo |

Las colas son tipo `quorum` (replicadas) y los mensajes `persistent`, así que el intercambio sobrevive a reinicios y a la caída de un nodo del broker.

## 6. Qué muestran las vistas

| Vista | Qué muestra del escenario |
|---|---|
| **C&C** | El broker `bololo_mq` y los conectores AMQP C13–C15: `game-logic` → `bololo.events` → `lobby-manager` → `bololo.events` → `ratings-service`. Las flechas van **productor → broker → consumidor** |
| **Despliegue** | `rabbitmq` es un contenedor en la red `messaging` (tras la segmentación), junto a los únicos tres servicios que lo usan. El volumen `rabbitmq-data` persiste las colas |
| **Capas** | El broker está en el Tier 3 (Datos y mensajería). La capa de lógica lo usa *allowed-to-use-below*, solo lobby, game y ratings |
| **Descomposición** | No aparece: es infraestructura, no un módulo de funcionalidades (igual que el gateway) |

## 7. Evidencia

Medida con el stack arriba el 23 de noviembre de 2026. Los archivos están en [`evidencia/broker/`](evidencia/broker/).

| Prueba | Resultado | Archivo |
|---|---|---|
| Topología declarada | El exchange `bololo.events` (topic) y las colas `lobby.game-ended`, `ratings.game-finished` y sus `.dead` existen | [01-topologia.txt](evidencia/broker/01-topologia.txt) |
| Consumidor caído y recuperación | Con `ratings-service` apagado, el evento publicado **espera en la cola** (`ratings.game-finished = 1`). Al reencenderlo, la cola **vuelve a 0**: 0 eventos perdidos | [02-consumidor-caido.txt](evidencia/broker/02-consumidor-caido.txt) |
| Lenguajes distintos cooperan | El productor (`game-logic`) es Go y el consumidor (`ratings-service`) es Python; solo comparten el formato JSON del evento | 01 y 02 |

### 7.1 Topología (extracto de `01-topologia.txt`)

```
$ docker compose exec rabbitmq-1 rabbitmqctl list_exchanges name type
bololo.events        topic
bololo.events.dead   fanout

$ docker compose exec rabbitmq-1 rabbitmqctl list_queues name messages
name                         messages
ratings.game-finished        0
ratings.game-finished.dead   0
lobby.game-ended             0
lobby.game-ended.dead        0
```

### 7.2 Consumidor caído: 0 eventos perdidos (extracto de `02-consumidor-caido.txt`)

```
$ docker compose stop ratings-service
ratings-service detenido.

$ python _pub.py   (publica game.finished en bololo.events, vía lobby-manager)
publicado game.finished (gameId=g_demo_broker)

$ rabbitmqctl list_queues name messages   (ratings sigue apagado: el evento espera)
name                         messages
ratings.game-finished        1        ← el evento quedó en la cola, no se perdió
lobby.game-ended             0

$ docker compose start ratings-service   (consume lo pendiente)
ratings-service reencendido.

$ rabbitmqctl list_queues name messages   (la cola vuelve a 0: procesado)
name                         messages
ratings.game-finished        0        ← ratings lo consumió al volver
lobby.game-ended             0
```

Esta es la prueba central del escenario: un servicio en Python recibe el evento de un servicio en Go **aunque estuviera caído** en el momento de publicarse. El broker guardó el mensaje y lo entregó al volver. Interoperabilidad con entrega garantizada, sin que productor y consumidor se conozcan.

### 7.3 Contraste: sin broker vs. con broker

El patrón Broker **ya estaba implementado** en el sistema, así que no hay un "antes sin broker" que se haya cambiado (igual que el escenario de Limited View, que verificaba algo existente). El antes/después relevante es el **estado de la cola durante la prueba** (§7.2): antes de reencender el consumidor el evento espera (1 mensaje), después se procesa (0). La siguiente tabla contrasta, además, qué haría el sistema **si no** usara el broker, para dejar clara la decisión de interoperabilidad:

| Situación | Sin broker (llamadas REST directas) | Con broker (lo implementado) |
|---|---|---|
| El consumidor (ratings) está caído al terminar la partida | `game-logic` llamaría por REST y fallaría; el resultado se pierde o hay que reintentar a mano | El evento espera en la cola `ratings.game-finished` y se procesa al volver: **0 perdidos** (§7.2) |
| `game-logic` necesita conocer a sus consumidores | Sí: tendría las URLs de lobby y ratings en su configuración (acoplamiento) | No: publica en el exchange y no sabe quién consume |
| Agregar un consumidor nuevo (p. ej. estadísticas) | Hay que modificar `game-logic` para que también lo llame | El nuevo servicio se suscribe al exchange; `game-logic` no cambia |
| Lenguajes distintos (Go ↔ Python) | Cada uno implementa y mantiene un cliente HTTP del otro | Solo comparten el formato JSON del evento |
| Un mensaje no procesable | Se pierde o rompe el flujo | Va a la DLQ sin bloquear la cola |

La columna de la izquierda es lo que se evitó al elegir el patrón Broker; la de la derecha es lo que la evidencia de §7.1 y §7.2 demuestra que el sistema hace hoy.

## 8. Compromisos

### 8.1 Resumen

| Se gana | Cuesta |
|---|---|
| Desacoplamiento: `game-logic` no conoce a sus consumidores (C13–C15) | Un componente de infraestructura más (el broker) que hay que operar y vigilar |
| Interoperabilidad entre cinco lenguajes por un contrato común (JSON sobre AMQP) | El acuerdo del formato del evento es implícito; si cambia, hay que coordinar productor y consumidores (§9) |
| Entrega garantizada: el evento no se pierde si un consumidor está caído | Comunicación **eventual**, no inmediata: el ranking se actualiza segundos después del fin de la partida |
| Agregar un consumidor nuevo no toca al productor | Un mensaje mal formado va a la DLQ y requiere intervención manual para revisarlo |

## 9. Riesgos residuales y trabajo futuro

| Riesgo | Situación | Siguiente paso |
|---|---|---|
| Contrato de eventos implícito | El formato de `game.ended`/`game.finished` es un acuerdo no escrito entre Go y Python | Formalizarlo con un documento **AsyncAPI** y una prueba de contrato que verifique que lo que publica Go es lo que espera Python |
| Mensajes en la DLQ | Nadie los revisa automáticamente | Un proceso o alerta que vigile las colas `.dead` |
| Versionado de eventos | Un cambio de formato rompería a los consumidores viejos | Campo de versión en el evento y consumidores tolerantes a campos nuevos |

## 10. Cómo usarlo (equipo)

No hay pasos nuevos: el broker arranca con el stack.

```bash
docker compose up -d --wait
docker compose exec rabbitmq rabbitmqctl list_queues name messages
```

| Situación | Qué hacer |
|---|---|
| Ver los eventos circulando | `docker compose logs -f game-logic lobby-manager ratings-service` durante una partida |
| El ranking no se actualiza tras una partida | Revisar que `ratings-service` esté arriba y la cola `ratings.game-finished` no esté creciendo sin consumirse |
| Mensajes atascados | `docker compose exec rabbitmq rabbitmqctl list_queues name messages` y revisar las colas `.dead` |

## 11. Guion de la demo (3 a 4 minutos)

| Tiempo | Paso | Qué se muestra |
|---|---|---|
| 0:00 | Contexto | Cinco lenguajes distintos cooperan; el fin de partida va de Go a Python a Python sin que se conozcan |
| 0:30 | `rabbitmqctl list_queues name` | Las colas y sus DLQ ya declaradas |
| 1:00 | Jugar/simular una partida y mostrar los logs de los tres servicios | `game.ended` (Go) → lobby lo consume → `game.finished` → ratings lo consume |
| 2:00 | **Apagar ratings**, terminar otra partida, `list_queues name messages` | El evento espera en la cola: no se pierde |
| 2:40 | Reencender ratings | El evento se procesa solo; el ranking se actualiza |
| 3:10 | Cierre | El contrato es el evento JSON, no la API; agregar un consumidor no toca al productor. Riesgo residual: formalizar el contrato con AsyncAPI |

## 12. Referencias

- G. Hohpe y B. Woolf, *Enterprise Integration Patterns*, Addison-Wesley, 2003: *Message Broker*, *Publish-Subscribe Channel*, *Dead Letter Channel*.
- L. Bass, P. Clements y R. Kazman, *Software Architecture in Practice*, 4.ª ed., cap. 8 (interoperabilidad: localizar, gestionar interfaces).
- J. A. Vergara Vargas, material de interoperabilidad, Arquitectura de Software 2026-II, UNAL.
- RabbitMQ, documentación de *topic exchanges*, *quorum queues* y *dead letter exchanges*.
- Contrato implícito de eventos: [`rabbitmq/topology.json`](../../rabbitmq/topology.json).
