# Escenario de confiabilidad 3 · Cluster Pattern (clúster de RabbitMQ)

| | |
|---|---|
| Atributo de calidad | Confiabilidad: **alta disponibilidad** y **tolerancia a fallas** del broker de mensajes |
| Tácticas | Detectar fallas (*ping/echo*, *heartbeat*, monitor). Recuperarse de fallas: **redundancia activa**, reintento, reconfiguración, resincronización de estado. Prevenir fallas: retirar del servicio |
| Patrón | **Cluster Pattern**, tipo **Active/Active**, esquema de **3 nodos simétricos** con un balanceador delante |
| Rama | `feature/p4-cluster` (desde `main` @ `5abf04c`) |
| Responsable | ______________________ |
| Evidencia | [`docs/p4/evidencia/cluster/`](evidencia/cluster/) |
| Revisión | **Probado y revisado** el 12 de diciembre de 2026 sobre `main` @ `ba16418`: 11 pruebas, todas cumplen la medida del escenario. Sin defectos en la implementación del clúster; 6 hallazgos menores en scripts, documentación y operación. Ver [§13](#13-revisión-y-pruebas-12-de-diciembre-de-2026) y [`evidencia/cluster/revision/`](evidencia/cluster/revision/) |

## Contenido

1. [Estado antes del cambio](#1-estado-antes-del-cambio)
2. [Escenario de calidad](#2-escenario-de-calidad)
3. [El patrón aplicado a Bololó](#3-el-patrón-aplicado-a-bololó)
4. [Opciones evaluadas y decisión](#4-opciones-evaluadas-y-decisión)
5. [Implementación](#5-implementación)
6. [Qué cambia en la arquitectura](#6-qué-cambia-en-la-arquitectura)
7. [Evidencia: antes y después](#7-evidencia-antes-y-después)
8. [Compromisos](#8-compromisos)
9. [Riesgos residuales y trabajo futuro](#9-riesgos-residuales-y-trabajo-futuro)
10. [Cómo usarlo (equipo)](#10-cómo-usarlo-equipo)
11. [Guion de la demo (3 a 4 minutos)](#11-guion-de-la-demo-3-a-4-minutos)
12. [Referencias](#12-referencias)
13. [Revisión y pruebas (12 de diciembre de 2026)](#13-revisión-y-pruebas-12-de-diciembre-de-2026)

---

## 1. Estado antes del cambio

`bololo_mq` (RabbitMQ) lleva los dos eventos que cierran una partida: `game.ended` (Game Logic → Lobby) y `game.finished` (Lobby → Ratings). En `main` corre en **un solo contenedor** (`rabbitmq`) con colas clásicas. Medido el 2 de diciembre de 2026, con el stack completo arriba ([`evidencia/cluster/antes/`](evidencia/cluster/antes/)):

| Hecho | Por qué importa | Evidencia |
|---|---|---|
| El broker es un solo nodo: `cluster_status` lista solo `rabbit@rabbitmq`, y las 4 colas son `classic` | Cualquier falla de ese contenedor deja sin broker a todo el sistema | [01-topologia.txt](evidencia/cluster/antes/01-topologia.txt) |
| Si el broker cae abruptamente y vuelve a los 30 s, los clientes pasan **37,8 s** sin poder publicar ni recibir (los 30 s caído más el arranque) | Es el tiempo mínimo durante el que ningún resultado avanza. Con una falla que no se repara sola, dura hasta que alguien lo reinicia | [02-caida-nodo.txt](evidencia/cluster/antes/02-caida-nodo.txt) |
| Una partida que termina con el broker caído agota los 6 intentos de Game Logic (1, 2, 4, 8 y 16 s: 31 s en total). Después de 48 s la sala sigue `IN_GAME` y el ganador no tiene puntaje | Game Logic deja el resultado pendiente y su `/healthz` pasa a `degraded` (`app.go`, `health`). Solo lo vuelve a publicar cuando el proceso se reinicia (`RestoreActive`). Mientras tanto, el barrido del Lobby puede cerrar la sala sin resultado | [03-flujo-resultado.txt](evidencia/cluster/antes/03-flujo-resultado.txt), `game-logic/internal/server/runner.go` (`publishResult`) |
| Los mensajes ya confirmados no se pierden (748 de 748 llegaron): la cola es durable y los mensajes persistentes | El problema del broker único es de **disponibilidad**, no de durabilidad. Los datos se conservan, pero el sistema deja de funcionar mientras el nodo no vuelve | [02-caida-nodo.txt](evidencia/cluster/antes/02-caida-nodo.txt) |

## 2. Escenario de calidad

| | |
|---|---|
| **Fuente** | Falla interna de la infraestructura: el proceso o el contenedor de un nodo del broker termina abruptamente (caída, OOM, reinicio del host del nodo) |
| **Estímulo** | Un nodo de RabbitMQ cae sin apagado ordenado (`SIGKILL`) mientras hay tráfico, y en el peor caso es el nodo que lidera las colas |
| **Artefacto** | `bololo_mq` y sus conectores C13, C14 y C15 de la vista C&C (Game Logic publica `game.ended`, Lobby lo consume y publica `game.finished`, Ratings lo consume) |
| **Entorno** | Operación normal: partidas terminando y 20 mensajes por segundo de tráfico de prueba |
| **Respuesta** | El clúster sigue aceptando y entregando mensajes con los nodos que quedan. El balanceador deja de enviar conexiones al nodo caído y corta las que tenía, los clientes reconectan solos a otro nodo, y las colas eligen un líder nuevo entre sus réplicas. Cuando el nodo vuelve, se reincorpora al clúster y sus réplicas se ponen al día sin intervención manual. Si caen 2 de 3 nodos, el que queda se pausa en lugar de aceptar mensajes que no podría replicar |
| **Medida** | Con el nodo líder caído: **0 mensajes perdidos y 0 duplicados** en cada corrida (1 412 confirmados en la última), y como máximo **4,1 s** sin confirmaciones ni entregas en el peor caso (3 corridas: 2,7, 3,7 y 4,1 s; antes: 37,8 s). Objetivo: menos de 5 s. El resultado de una partida se confirma **al primer intento** y el jugador ve la sala cerrada y su puntaje en **2,2 s** (antes: no llegaba). El nodo se reincorpora con sus réplicas al día (mismo índice de commit Raft). Tolera **1 de 3** nodos caídos. `e2e.sh`: las 17 comprobaciones nuevas del clúster pasan |
| **Táctica** | §3.3 |
| **Patrón** | Cluster Pattern, Active/Active, 3 nodos simétricos y balanceador |
| **Implementación** | `rabbitmq-1..3` con colas *quorum* y `rabbitmq-lb` (HAProxy) en `docker-compose.yml`. Configuración en `rabbitmq/`. Detalle en §5 |
| **Evidencia** | Sonda de disponibilidad, flujo real de una partida y reincorporación, antes y después. Detalle en §7 |
| **Compromisos** | Se gana disponibilidad del broker sin cambiar la URL de los clientes. Cuesta 3 veces la memoria del broker, una confirmación algo más lenta (escritura en mayoría) y un balanceador más. Detalle en §8 |

## 3. El patrón aplicado a Bololó

### 3.1 Clúster y no solo balanceo de carga

Las diapositivas del curso distinguen los dos casos:

- Si el elemento **tiene estado**, el estado debe **replicarse entre las instancias** con un clúster.
- Si **no tiene estado**, basta con un balanceador de carga sin clúster.
- La configuración del clúster incluye un balanceador frente a los servidores.

`bololo_mq` tiene estado: los mensajes de cada cola son resultados de partidas que no pueden perderse. Por eso no alcanza con poner tres brokers independientes detrás de un balanceador, porque cada uno tendría colas distintas y un nodo caído se llevaría sus mensajes. En el clúster, los tres nodos forman **un solo broker lógico**: comparten exchanges, colas, usuarios y bindings, y cada mensaje se replica en la mayoría de los nodos antes de confirmarse. Para los clientes es "una sola máquina", que es la definición del patrón.

### 3.2 Tipo y esquema

| Decisión | Valor | Por qué |
|---|---|---|
| Tipo de clúster | **Active/Active** | Los tres nodos aceptan clientes al mismo tiempo (HAProxy reparte las conexiones con `leastconn`) y lideran colas distintas (`queue_leader_locator = balanced`). Ningún nodo es un pasivo que espera: si uno cae, los otros ya están atendiendo |
| Esquema | **3 nodos simétricos** | Los tres tienen la misma imagen, configuración y rol. Es el esquema de 2 nodos simétricos llevado a 3, porque el consenso (Raft) necesita mayoría: con 2 nodos, la caída de uno deja al otro sin mayoría |
| Replicación del estado | **Colas quorum** (Raft) | Cada cola tiene un líder y dos seguidores en nodos distintos. Un mensaje se confirma al publicador cuando 2 de 3 nodos lo escribieron en disco. Si el líder cae, un seguidor al día toma su lugar |
| Balanceador | **HAProxy** (`rabbitmq-lb`) | Lo exige el patrón y además resuelve que ni `aio-pika` ni `amqp091-go` aceptan una lista de nodos en la URL |
| Particiones de red | `pause_minority` | El lado con minoría se pausa. Nunca hay dos mitades aceptando mensajes distintos (*split brain*) |

### 3.3 Tácticas de disponibilidad

| Categoría | Táctica | Dónde |
|---|---|---|
| Detectar fallas | *Ping/echo* | HAProxy prueba el puerto AMQP de cada nodo cada segundo y lo saca tras 2 fallos (`check inter 1s fall 2 rise 2`) |
| Detectar fallas | *Heartbeat* | Los nodos Erlang se vigilan entre sí (`net_ticktime`), y la conexión AMQP lleva *heartbeats* (10 s en Go, 60 s en aio-pika) |
| Detectar fallas | Monitor | *Healthcheck* de Docker en cada nodo y en el balanceador. `/healthz` de HAProxy responde 503 si no queda ningún nodo sano |
| Recuperarse: preparación y reparación | **Redundancia activa** | Los 3 nodos procesan a la vez y cada cola tiene 3 réplicas al día |
| Recuperarse: preparación y reparación | Reconfiguración | Raft elige un líder nuevo para cada cola que lideraba el nodo caído. HAProxy saca el nodo del grupo y cierra sus sesiones (`on-marked-down shutdown-sessions`) |
| Recuperarse: preparación y reparación | Reintento | Los clientes ya reconectaban (`result_consumer.py`, `consumer.py`, `connect_robust` en `broker.py`, conexión perezosa en `publisher.go`). Ahora reconectan a un nodo vivo en vez de esperar a que vuelva el único |
| Recuperarse: reintroducción | Resincronización de estado | Al volver, el nodo se reincorpora a su clúster (su base Mnesia lo recuerda) y sus réplicas reciben solo lo que les faltó |
| Prevenir fallas | Retirar del servicio | Un nodo en minoría se pausa y cierra su puerto, y el balanceador deja de enviarle clientes |

## 4. Opciones evaluadas y decisión

### 4.1 Qué agrupar en clúster

| Opción | A favor | En contra | Decisión |
|---|---|---|---|
| **A. `bololo_mq`: clúster nativo de RabbitMQ con colas quorum y HAProxy** | El broker tiene estado y RabbitMQ trae el clúster y la replicación. Los clientes ya reconectan, así que solo cambian los argumentos de sus colas. No toca la seguridad del P3: todo queda en la red `messaging`. Se prueba en un solo host con Compose | El clúster corre en un solo host de Docker (§9). Cuesta 3 veces la memoria del broker | **Elegida** |
| B. Migrar todo el sistema a Kubernetes (kind, minikube) | Un clúster de nodos que "parecen una sola máquina" para todos los servicios. Trae Service y DNS propios | Hay que migrar los 13 contenedores y rehacer los escenarios de seguridad del P3: las redes `internal` pasan a NetworkPolicies, Docker secrets a Secrets, y el TLS y el límite por IP del borde hay que ajustarlos a un Ingress. Replicar los servicios sin estado sería balanceo de carga, no clúster: el estado seguiría en un broker y unas bases de datos de una sola instancia. El equipo trabaja con Compose | Descartada para este escenario |
| C. Docker Swarm | Usa el mismo formato de Compose | Swarm no admite `build`, `depends_on` con condición, IP fijas ni `network_mode`, que usan los escenarios 2 y 3. Como Kubernetes, por sí solo no replica el estado del broker | Descartada |
| D. Colas clásicas espejadas (*mirrored*) | Modelo antiguo de HA de RabbitMQ | Obsoletas desde 3.9 y eliminadas en 4.0. Sincronizan la cola completa al volver un nodo | Descartada |
| E. Redis (`bololo_game_db`) con Sentinel o Redis Cluster | El estado de las partidas activas también es crítico | Sentinel es un primario con réplicas en espera, es decir, el patrón de replicación (*spare*) del escenario 1. Redis Cluster obliga a cambiar los scripts Lua de `store.go`, que tocan dos claves (`game:<id>` y `games:active`) y fallarían con `CROSSSLOT` | Descartada para este escenario |
| F. Varias instancias de `game-logic` | Las partidas sobrevivirían a la caída de un proceso | Cada partida vive en la memoria de un proceso (*runner*, WebSockets). Haría falta repartir la propiedad de cada partida, enrutar por `gameId` y migrar partidas: un rediseño del servicio | Descartada (§9) |

### 4.2 Cómo llegan los clientes al clúster

| Opción | En contra | Decisión |
|---|---|---|
| **HAProxy en modo TCP con chequeos de salud** | Es un contenedor más (§8) | **Elegida**. Saca un nodo caído en ~2 s, corta sus sesiones y vuelve a resolver los nombres si un nodo regresa con otra IP |
| Lista de nodos en cada cliente | `aio-pika` y `amqp091-go` aceptan una sola URL. Habría que escribir la conmutación en Python y en Go | Descartada |
| Alias DNS compartido por los 3 nodos | Docker resuelve el alias en *round robin*, pero no sabe si un nodo está pausado o colgado: solo quita el nombre cuando el contenedor se detiene | Descartada |

## 5. Implementación

| Archivo | Cambio |
|---|---|
| `docker-compose.yml` | El servicio `rabbitmq` se reemplaza por `rabbitmq-lb` (HAProxy 3.2.28, alias de red `rabbitmq`) y tres nodos `rabbitmq-1..3` (RabbitMQ 3.13.7) definidos con un ancla YAML común. Cada nodo tiene su volumen (`rabbitmq-{1,2,3}-data`). Secreto nuevo `rabbitmq_erlang_cookie`. Los clientes ahora dependen de `rabbitmq-lb` |
| `rabbitmq/cluster.conf` | Se monta en `conf.d/20-cluster.conf` y se suma a la configuración por defecto de la imagen. Formación por lista de nodos (`classic_config`), `pause_minority`, reconciliación continua de réplicas hacia 3 y líderes repartidos |
| `rabbitmq/cluster-entrypoint.sh` | Copia la cookie del secreto con permisos `400`. En el **primer** arranque de `rabbitmq-2` y `rabbitmq-3` espera a que corra `rabbitmq-1`, para que se unan a su clúster en vez de formar uno propio. En los reinicios no espera. Luego importa `topology.json`, que es idempotente |
| `rabbitmq/haproxy.cfg` | `:5672` hacia los 3 nodos (`leastconn`, chequeo cada segundo, cierre de sesiones del nodo caído, DNS de Docker o Podman leído de `resolv.conf`). `:15672` hacia la API de administración, que usa `perf/caso3-cola`. Salud y estadísticas solo en `127.0.0.1:8404` |
| `rabbitmq/topology.json` | Las 4 colas pasan a `"x-queue-type": "quorum"` |
| `lobby-manager/app/result_consumer.py`, `ratings-service/app/consumer.py` | Declaran sus colas con `QUEUE_ARGUMENTS = {"x-queue-type": "quorum"}`. Sin esto RabbitMQ rechaza la redeclaración (`PRECONDITION_FAILED`) y el consumidor nunca conecta |
| `lobby-manager/tests/test_broker_topology.py`, `ratings-service/tests/test_broker_topology.py` | Comprueban, con un canal falso, que cada consumidor declara colas quorum durables con los mismos argumentos que `topology.json` |
| `bootstrap/init.sh` | Genera `secrets/rabbitmq/erlang.cookie` si falta (64 caracteres hexadecimales, `umask 077`) |
| `scripts/e2e.sh` | `rabbitmqctl` se ejecuta en `rabbitmq-1`. Sección nueva con 17 comprobaciones del clúster |
| `scripts/p4-cluster-probe.py`, `scripts/p4-cluster-evidence.sh` | Sonda de disponibilidad y generador de la evidencia (§7) |

Game Logic no cambió: su publicador ya reabría la conexión tras cualquier fallo y sigue usando `amqp://…@rabbitmq:5672/`. Tampoco cambió la URL de ningún cliente.

**Orden de arranque.** `rabbitmq-1..3` arrancan en paralelo después de `init`. Si un nodo nunca estuvo en un clúster, espera a la semilla. `rabbitmq-lb` espera a los 3 nodos sanos, para que el sistema arranque con las colas completas. Los clientes esperan al balanceador. Un `docker compose down` y `up` con los volúmenes existentes rearma el clúster en 70 s, sin intervención.

## 6. Qué cambia en la arquitectura

### 6.1 Antes y después

| Aspecto | Antes (`main`) | Después (`feature/p4-cluster`) |
|---|---|---|
| Nodos del broker | 1 (`rabbitmq`) | 3 (`rabbitmq-1..3`) en un clúster |
| Colas | Clásicas, en un solo nodo | Quorum, 3 réplicas cada una |
| Punto de entrada de los clientes | `rabbitmq:5672` (el broker) | `rabbitmq:5672` (alias de `rabbitmq-lb`, que balancea hacia los nodos) |
| Nodos que pueden caer sin cortar el servicio | 0 | 1 |
| Contenedores, volúmenes y secretos | 13 servicios, 5 volúmenes, 4 secretos | 16 servicios, 7 volúmenes, 5 secretos |

### 6.2 Cambios en las vistas

| Vista | Cambio | Archivo |
|---|---|---|
| Despliegue | La red `messaging` contiene `rabbitmq-lb` y el clúster de 3 nodos. `bololo_mq` queda `«deployed_in»` en los 3 nodos, y `bololo_mq_lb` (`haproxy.cfg`) en HAProxy. Volúmenes por nodo, secreto de la cookie, rutas de comunicación clientes → balanceador → nodos y nodo ↔ nodo | [`deployment-view.drawio`](../deployment-view.drawio), [`deployment-view.md`](../deployment-view.md), [`deployment-view-descripcion.md`](../deployment-view-descripcion.md) |
| Capas | `bololo_mq` en el T3 se dibuja como clúster (balanceador + 3 nodos con réplicas de las colas). Los servicios siguen usando un solo `bololo_mq` | [`layered-view.drawio`](../layered-view.drawio), [`layered-view.md`](../layered-view.md) |
| C&C | `bololo_mq` sigue siendo un componente con los mismos conectores (C13, C14, C15). Su descripción pasa a "clúster de 3 nodos con balanceador". El `.drawio` de la C&C no está en `docs/`, así que el cambio se hace en el entregable | — |
| Descomposición | Sin cambios: el clúster es infraestructura y no agrega funcionalidades | — |

## 7. Evidencia: antes y después

La evidencia se generó el 2 de diciembre de 2026 con `scripts/p4-cluster-evidence.sh`, en Linux con Podman rootless (puertos 8080 y 8443; ver [el README de la evidencia](evidencia/cluster/README.md)).

### 7.1 Caída de un nodo durante tráfico (`02-caida-nodo.txt`)

La sonda publica 20 mensajes persistentes por segundo con confirmación del broker (`mandatory`) y los consume, durante 75 s. A los 15 s se mata un nodo con `SIGKILL`, y a los 45 s vuelve.

En el clúster se prueba el **peor caso**. La cola de prueba se declara con `x-queue-leader-locator: client-local` desde la conexión del publicador, así que su líder queda en el mismo nodo que el publicador. La API de administración muestra en qué nodo está cada conexión, y se mata ese nodo: cae a la vez el líder de la cola y la conexión del cliente. La prueba se repitió 3 veces ([`02-caida-nodo-corridas-1-2.txt`](evidencia/cluster/despues/02-caida-nodo-corridas-1-2.txt) y `02-caida-nodo.txt`).

| Medida | Antes (broker único) | Después (clúster, 3 corridas) |
|---|---|---|
| Mensajes confirmados / recibidos | 748 / 748 | 1 441 / 1 441 · 1 422 / 1 422 · 1 412 / 1 412 |
| Perdidos | 0 | **0** en las 3 |
| Duplicados | 2 | **0** en las 3 |
| Tiempo máximo sin confirmaciones ni entregas | 37,8 s | **2,7 s · 3,7 s · 4,1 s** |
| Reconexiones del publicador / consumidor | 2 / 2 | 2 / 1 |

Durante la caída, HAProxy muestra el nodo en `MAINT (resolution)` y reparte las conexiones entre los otros dos. La cola de prueba tiene un líder nuevo con 2 réplicas en línea, y el publicador reconectó a otro nodo. El consumidor estaba en otro nodo y no se cortó. El corte es la suma de tres cosas: detectar la conexión rota, reconectar y elegir un líder nuevo en Raft. Una corrida previa con chequeos de HAProxy cada 2 s dio 4,07 s, y con chequeos cada segundo las 3 corridas quedaron entre 2,7 y 4,1 s. Es decir, la mayor parte del corte no viene del balanceador. Cuando cae solo el líder de la cola y el publicador está en otro nodo, el corte es menor: 0,49 s y 0 perdidos en dos corridas exploratorias anteriores, que no se archivaron.

### 7.2 Partida que termina con el nodo líder caído (`03-flujo-resultado.txt`)

Dos cuentas juegan una partida iniciada por la API pública. Se mata el nodo que lidera `lobby.game-ended`, y 5 s después se publica `game.ended` como lo hace Game Logic: mismo exchange y clave, confirmación, `mandatory` y hasta 6 intentos.

| Medida | Antes | Después |
|---|---|---|
| Publicación de `game.ended` | 6 intentos fallidos en 31 s | Confirmada al **1er intento** (0,2 s) |
| Estado de la sala | Sigue `IN_GAME` 48 s después | `CLOSED` |
| Puntaje del ganador | No llegó a Ratings | **1016** |
| Tiempo hasta que el jugador lo ve | — | **2,2 s** |

### 7.3 Reincorporación (`04-reincorporacion.txt`)

El nodo que cayó vuelve solo a `Running Nodes`. Las 4 colas recuperan sus 3 réplicas en línea, y en `quorum_status` los tres miembros tienen el mismo índice de commit (66), así que el seguidor que volvió está al día. HAProxy lo marca `UP` otra vez.

### 7.4 Seguridad del Prototipo 3 (`05-seguridad.txt`)

| Escenario del P3 | Cómo se mantiene |
|---|---|
| 2 · Reverse Proxy | Ningún contenedor del broker publica puertos, y `/api/rabbitmq/` y `/stats` dan `404` en el proxy |
| 3 · Network Segmentation | Los 4 contenedores del broker están solo en `messaging` (`internal: true`). `frontend` no resuelve `rabbitmq` ni los nodos |
| Secretos (decisión 5) | La cookie de Erlang llega como Docker secret, no como variable de entorno, y solo la montan los nodos. En el nodo queda con permisos `400` del usuario `rabbitmq` |
| Endurecimiento del borde | `rabbitmq-lb` corre como el proxy: disco de solo lectura, `cap_drop: ALL`, `no-new-privileges` y usuario `haproxy` (uid 99) |

### 7.5 Límite: sin mayoría (`06-sin-mayoria.txt`)

Con 2 de 3 nodos caídos, `rabbitmq-1` queda en minoría y se pausa (`check_running` falla). HAProxy marca los 3 nodos fuera de servicio, `/healthz` responde `503`, y el publicador no consigue confirmación, así que reintenta y no da nada por entregado. Al volver los dos nodos, el clúster se rearma solo con las 4 colas completas y sin mensajes. Es el comportamiento esperado: el clúster prefiere no responder a confirmar algo que no puede replicar.

### 7.6 Prueba de extremo a extremo (`07-e2e.txt`)

`e2e.sh`: 185 OK, 18 fallas. Las 17 comprobaciones nuevas del clúster pasan. Las 18 fallas también aparecen en `main` en la misma máquina ([`antes/04-e2e.txt`](evidencia/cluster/antes/04-e2e.txt)) y vienen del entorno, no del cambio:

- 6 esperan los puertos 80 y 443, y Podman rootless no puede abrirlos sin root.
- 12 son de *rate limiting*: con Podman rootless el contenedor atacante no llega al proxy con IP propia.

En `main` hubo además 3 fallas que en la rama no aparecen. Dos de WebSocket se corrigieron poniendo `ALLOWED_ORIGINS` con el puerto 8443 en el `.env` local. La tercera eran mensajes muertos que dejó una corrida anterior en el volumen viejo.

## 8. Compromisos

| Se gana | Cuesta |
|---|---|
| El broker tolera la caída de un nodo con 4,1 s de corte como máximo, en lugar de 37,8 s | **Memoria**: ~130 MiB por nodo (≈ 390 MiB en total, antes ~130 MiB), y HAProxy ~15 MiB |
| Ningún mensaje confirmado depende de un solo disco | **Latencia de confirmación**: el publicador espera la escritura en 2 nodos en vez de 1. Para Bololó, con un mensaje por partida terminada, no se nota |
| Mantenimiento sin cortar el servicio: se puede reiniciar un nodo a la vez | **Un contenedor más** en el camino (HAProxy). No guarda estado y Docker lo reinicia en menos de un segundo, pero es una instancia única (§9) |
| Los clientes no cambian su URL | **Operación**: la cookie de Erlang es un secreto más, y un nodo que pierde su volumen hay que sacarlo del clúster (`forget_cluster_node`) antes de volver a unirlo |
| | **Disponibilidad frente a consistencia**: sin mayoría el broker deja de responder (§7.5), mientras que antes un solo nodo vivo bastaba |

## 9. Riesgos residuales y trabajo futuro

1. **Los 3 nodos corren en el mismo host de Docker.** El clúster protege de la caída de un nodo, no de la del host. En producción cada nodo iría en una máquina o zona distinta: basta con cambiar los nombres de `cluster.conf` y abrir los puertos 4369 y 25672 entre ellas.
2. **HAProxy es una sola instancia.** Para quitar ese punto único se usarían dos balanceadores con una IP virtual (keepalived) o el balanceador del proveedor.
3. **Migración desde `main`.** El volumen `rabbitmq-data` queda huérfano y sus mensajes no se copian a los nodos nuevos. Antes de cambiar de rama, hay que esperar a que las colas estén vacías (`e2e.sh` lo comprueba) y luego borrar el volumen viejo: `docker volume rm bololo-integrado_rabbitmq-data`.
4. **Las partidas activas siguen en una sola instancia de `game-logic`.** Si cae, el resultado se recupera al reiniciarse (`RestoreActive`), pero la partida se interrumpe. Es candidato al escenario de confiabilidad 4.
5. **Los `compose.dev.yaml` de `game-logic` y `lobby-manager` siguen con un nodo.** Funcionan porque una cola quorum puede tener un solo miembro, aunque así no está replicada.

## 10. Cómo usarlo (equipo)

```bash
docker compose up -d --build --wait          # init genera la cookie si falta
docker compose ps rabbitmq-lb rabbitmq-1 rabbitmq-2 rabbitmq-3
docker compose exec rabbitmq-1 rabbitmqctl cluster_status
docker compose exec rabbitmq-1 rabbitmqctl list_queues name type leader online
docker compose exec rabbitmq-lb wget -qO- 'http://127.0.0.1:8404/stats;csv'   # estado de los nodos en HAProxy
./scripts/e2e.sh                             # sección "Cluster Pattern"
./scripts/p4-cluster-evidence.sh despues     # regenera toda la evidencia (~4 min)
./scripts/p4-cluster-evidence.sh despues "02 04"   # solo algunas secciones
```

- Si se viene de `main`, primero hay que hacer `docker compose down`. Si se quiere, después se borra el volumen viejo (§9.3).
- Para simular una caída: `docker compose kill -s SIGKILL rabbitmq-2`. Para que vuelva: `docker compose start rabbitmq-2`.
- Cada corrida de `p4-cluster-evidence.sh` abre salas de prueba, y en `antes` quedan `IN_GAME` porque su resultado nunca llega. El Lobby admite 10 salas activas: si `e2e.sh` falla en "partida entre dos cuentas iniciada" con `lobby_limit_reached`, hay que esperar a que el barrido las cierre (`game_ttl_s`) o cerrarlas en la base de pruebas.
- Para borrar el clúster por completo: `docker compose down` y después `docker volume rm bololo-integrado_rabbitmq-{1,2,3}-data`.

## 11. Guion de la demo (3 a 4 minutos)

1. **El problema (30 s).** Mostrar `antes/02-caida-nodo.txt`: con un solo broker, 37,8 s sin servicio. Y `antes/03`: la partida termina y el ganador nunca recibe su puntaje.
2. **El clúster (45 s).** `cluster_status` con 3 nodos y `list_queues name type leader online`: colas quorum con líderes y 3 réplicas. Estadísticas de HAProxy: 3 nodos `UP` con conexiones repartidas.
3. **Caída en vivo (90 s).** En una terminal, la sonda: `docker compose exec -T lobby-manager python - --seconds 40 < scripts/p4-cluster-probe.py`. En otra, ver el líder de la cola de prueba y matarlo: `docker compose kill -s SIGKILL rabbitmq-N`. Al terminar, la sonda muestra 0 perdidos y un corte de pocos segundos.
4. **Reincorporación (30 s).** `docker compose start rabbitmq-N` y `rabbitmq-queues quorum_status lobby.game-ended`: los tres miembros con el mismo índice de commit.
5. **El límite (30 s).** Explicar que el clúster tolera 1 de 3 y que con 2 caídos se pausa (`despues/06`).

## 12. Referencias

- Diapositivas del curso, *Architectural Patterns for Availability*: Cluster Pattern (tipos y esquemas; clúster frente a balanceo de carga).
- Bass, Clements y Kazman, *Software Architecture in Practice*, 4.ª ed., cap. 4: tácticas de disponibilidad.
- RabbitMQ 3.13: [Clustering Guide](https://www.rabbitmq.com/docs/3.13/clustering), [Cluster Formation and Peer Discovery](https://www.rabbitmq.com/docs/3.13/cluster-formation), [Quorum Queues](https://www.rabbitmq.com/docs/3.13/quorum-queues), [Partition Handling](https://www.rabbitmq.com/docs/3.13/partitions).
- HAProxy 3.2: [Configuration Manual](https://docs.haproxy.org/3.2/configuration.html) (`resolvers`, `on-marked-down`, `monitor-uri`).

## 13. Revisión y pruebas (12 de diciembre de 2026)

### 13.1 Alcance y entorno

Revisión independiente del escenario, hecha después de integrar en `main` el Load Balancer y el escalamiento horizontal del Lobby (3 réplicas de `lobby-manager` que también usan el broker por el fanout `lobby.sse`). Se ejecutó el script del escenario sin cambios (`scripts/p4-cluster-evidence.sh despues`) y se agregaron cuatro pruebas que no estaban: caída de un seguidor, mantenimiento planificado, reinicio completo del clúster y las pruebas unitarias de la topología.

| | |
|---|---|
| Código | `main` @ `ba16418`, stack completo levantado con `docker compose up -d --build --wait` (19 contenedores, todos `healthy`) |
| Entorno | Windows 11 con Docker Desktop 29.6.1 (motor Linux en WSL2) y Git Bash. La evidencia original (§7) se tomó en Linux con Podman rootless, así que esta revisión también prueba el escenario en otra plataforma |
| Evidencia | [`evidencia/cluster/revision/`](evidencia/cluster/revision/): `01` a `06` son la salida del script del escenario; `07` a `10` son pruebas nuevas; `11` es `e2e.sh` completo y `12` son los logs del Lobby durante las caídas. La carpeta `despues/` original no se modificó |

### 13.2 Resultados

| # | Prueba | Qué se espera (§2) | Resultado obtenido | ¿Cumple? | Evidencia |
|---|---|---|---|---|---|
| R1 | Topología | 3 nodos en un clúster, 4 colas quorum con 3 réplicas, balanceador con 3 nodos `UP` | 3 nodos en `Running Nodes`, sin particiones; las 4 colas `quorum` con 3 miembros en línea; HAProxy con los 3 nodos `UP` y conexiones repartidas (2, 2 y 3) | Sí | [01](evidencia/cluster/revision/01-topologia.txt) |
| R2 | Caída abrupta (`SIGKILL`) del nodo que tiene el líder de la cola **y** la conexión del publicador, con 20 mensajes/s | 0 perdidos, 0 duplicados, menos de 5 s sin servicio | 1 412 confirmados y 1 412 recibidos; **0 perdidos, 0 duplicados**; **4,07 s** sin confirmaciones ni entregas. Líder nuevo en `rabbitmq-2` con 2 réplicas en línea; el publicador reconectó a `rabbitmq-3` | Sí | [02](evidencia/cluster/revision/02-caida-nodo.txt) |
| R3 | Fin de partida con el líder de `lobby.game-ended` caído | `game.ended` confirmado al primer intento, sala `CLOSED` y puntaje en Ratings | Confirmado al **1.er intento (0,1 s)**; sala `CLOSED`; puntaje **1016**; el jugador lo ve en **1,6 s** (§7.2: 2,2 s) | Sí | [03](evidencia/cluster/revision/03-flujo-resultado.txt) |
| R4 | Reincorporación del nodo caído | Vuelve solo al clúster, réplicas al día | Vuelve a `Running Nodes` sin intervención; las 4 colas con 3 réplicas; `quorum_status` con el mismo índice de commit (**30**) en los 3 miembros; HAProxy lo marca `UP` | Sí | [04](evidencia/cluster/revision/04-reincorporacion.txt) |
| R5 | Seguridad del Prototipo 3 | Sin puertos publicados, solo red `messaging`, cookie como secreto, balanceador endurecido | Ningún contenedor del broker publica puertos; los 4 solo en `messaging`; `frontend` no resuelve `rabbitmq` ni los nodos; la cookie no está en variables de entorno, queda `400` del usuario `rabbitmq` y solo la montan los nodos; `rabbitmq-lb` con disco de solo lectura, `cap_drop: ALL`, `no-new-privileges`, uid 99. `/api/rabbitmq/` y `/stats` en el borde: **404** (verificado a mano, ver H1) | Sí | [05](evidencia/cluster/revision/05-seguridad.txt) |
| R6 | Límite: 2 de 3 nodos caídos | El nodo en minoría se pausa y no confirma nada | `rabbitmq-1` se pausa (`check_running` falla), HAProxy marca los 3 `DOWN`, `/healthz` responde **503** y el publicador falla los 3 intentos. Al volver los nodos, el clúster se rearma con las 4 colas y 0 mensajes | Sí | [06](evidencia/cluster/revision/06-sin-mayoria.txt) |
| R7 | **Nueva.** Caída de un seguidor (no lidera la cola de prueba ni tiene conexiones de la sonda) | Ningún corte | 899 / 899, 0 perdidos, 0 reconexiones; el hueco máximo fue **0,17 s**, la cadencia normal de la sonda | Sí | [07](evidencia/cluster/revision/07-caida-seguidor.txt) |
| R8 | **Nueva.** Mantenimiento planificado: parada ordenada (`docker compose stop`) del nodo líder, que también tenía el publicador y el consumidor | Sin pérdida, corte corto | 888 / 888, 0 perdidos, 0 duplicados; hueco máximo **0,72 s**. Tras la parada, la cola ya tenía líder nuevo en `rabbitmq-2` con 2 réplicas en línea | Sí | [08](evidencia/cluster/revision/08-mantenimiento.txt) |
| R9 | **Nueva.** Reinicio completo: `SIGKILL` a los 3 nodos a la vez con 500 mensajes persistentes confirmados en una cola quorum | Ningún mensaje confirmado se pierde | El clúster vuelve a estar sano en **25 s**; la cola conserva **500 / 500**, en orden y sin duplicados; `lobby.game-ended` vuelve a tener 3 consumidores y `ratings.game-finished` 1, sin reiniciar los servicios | Sí | [09](evidencia/cluster/revision/09-reinicio-completo.txt) |
| R10 | **Nueva.** Pruebas unitarias de la topología (`test_broker_topology.py`) | Los consumidores declaran colas quorum con los mismos argumentos que `topology.json` | `lobby-manager`: 3 pasan; `ratings-service`: 2 pasan | Sí | [10](evidencia/cluster/revision/10-pruebas-unitarias.txt) |
| R11 | `scripts/e2e.sh` completo | Las 17 comprobaciones del clúster pasan | **218 OK, 2 fallas, 1 omitida.** Las 17 del clúster pasan. Las 2 fallas son del escenario 5 (Rate Limiting: "el 429 es del proxy" y "el 429 trae Retry-After") y no tocan el broker. La omitida es la simulación de fin de partida, que requiere `DEMO_MODE` | Sí | [11](evidencia/cluster/revision/11-e2e.txt) |

### 13.3 Hallazgos

Ninguno cambia el veredicto. Se ordenan por importancia.

| ID | Tipo | Hallazgo | Recomendación |
|---|---|---|---|
| H1 | Script | En Git Bash (Windows), la sección 05 de `p4-cluster-evidence.sh` imprime `000` para `/api/rabbitmq/` y `/stats`. Con `MSYS_NO_PATHCONV=1`, el `curl` nativo no puede abrir `-o /dev/null` y sale con código 23. Es el mismo problema que `e2e.sh` y `esc1-evidence.sh` ya resuelven con `NULL_DEV`. Verificado a mano: las dos rutas responden `404` | Copiar el envoltorio `curl()` con `NULL_DEV` de `esc1-evidence.sh` |
| H2 | Script | La sección 03 usa `bc`, que Git Bash no trae, para imprimir el tiempo hasta que el jugador ve el resultado. En esta revisión se usó un reemplazo de `bc` hecho con `awk` | Calcular la resta con `awk` o con `printf` de bash |
| H3 | Configuración | Al primer arranque, los **4 líderes** de las colas quedan en `rabbitmq-1` ([01](evidencia/cluster/revision/01-topologia.txt)), aunque `cluster.conf` tiene `queue_leader_locator = balanced`. La topología se importa cuando la semilla todavía está sola, así que `balanced` no tiene entre quién repartir. §3.2 dice que los nodos "lideran colas distintas", y eso solo es cierto después de una caída. No afecta la disponibilidad: si cae `rabbitmq-1`, las 4 colas eligen líder nuevo, como en R2 | Ejecutar `rabbitmq-queues rebalance quorum` cuando el clúster tenga los 3 nodos (por ejemplo, al final de `cluster-entrypoint.sh` en `rabbitmq-3`), o ajustar §3.2 |
| H4 | Operación | Las conexiones no se reequilibran cuando un nodo vuelve. `leastconn` solo reparte conexiones nuevas, y los clientes mantienen las suyas. Después de R4, `rabbitmq-3` volvió con 0 conexiones; después de R6, las 8 conexiones de los servicios quedaron en `rabbitmq-1`. Los tres nodos siguen aceptando clientes, pero la carga se concentra hasta que algún cliente reconecte | Documentarlo en §9. Si hace falta, reiniciar un cliente o limitar la vida de las conexiones del lado de HAProxy |
| H5 | Interacción con el Load Balancer | Las colas `lobby.sse.<réplica>` del escalamiento horizontal son clásicas, exclusivas y no replicadas, y es a propósito. Cuando cae el nodo que las aloja, el primer reintento de `connect_robust` falla con `RESOURCE_LOCKED` porque la cola todavía figura tomada por la conexión muerta. El siguiente reintento, 5 s después, funciona. Mientras tanto, esa réplica no recibe los eventos SSE de las otras. `on_reconnect` reenvía la foto de cada sala, así que los clientes se ponen al día solos. Se vio en R3 y en R7: en R7 el nodo "seguidor" alojaba dos de estas colas. El archivo [12](evidencia/cluster/revision/12-logs-lobby-sse.txt) tiene los logs de R7, porque `e2e.sh` recreó las réplicas y se perdieron los de R3. Al terminar, las 3 colas `lobby.sse` tenían su consumidor. §1 habla de "las 4 colas" y no menciona estas | Mencionarlo en §1 y §9. Opcional: usar un nombre de cola nuevo en cada reconexión |
| H6 | Medición | El corte de 4,07 s de R2 sale igual al de la corrida original. Su mayor parte es el tiempo de espera de la propia sonda (`OP_TIMEOUT_S = 3`): el publicador espera la confirmación hasta agotar ese tiempo y solo entonces reconecta. Con la parada ordenada (R8) el corte es de 0,72 s, y si cae un seguidor (R7) no hay corte. La medida "menos de 5 s" se cumple, pero depende del tiempo de espera del cliente. Game Logic usa sus propios tiempos | En §7.1, atribuir el corte también al tiempo de espera del cliente, además de la detección, la reconexión y Raft |

Otras diferencias con el texto, sin impacto: el primer arranque de un clúster nuevo tardó unos 2 minutos en Docker Desktop, y un reinicio completo con volúmenes tardó 25 s (§5 dice 70 s). Las cifras de §6.1 (16 servicios) son anteriores al Load Balancer: hoy son 17 servicios y 19 contenedores.

### 13.4 Veredicto

El Cluster Pattern está bien implementado. Con el líder caído no se perdió ni se duplicó ningún mensaje, el corte se mantuvo por debajo de 5 s, el resultado de una partida llegó al primer intento y el nodo se reincorporó con sus réplicas al día. El clúster se pausa sin mayoría y conserva los mensajes confirmados aunque se reinicien los 3 nodos a la vez. Los controles de seguridad del Prototipo 3 se mantienen. Los hallazgos H1 y H2 afectan solo la ejecución del script en Windows; H3 a H6 piden aclarar la documentación y no requieren cambios en la arquitectura.

Pruebas reproducibles: `./scripts/p4-cluster-evidence.sh despues` (secciones 01 a 06) y los comandos que aparecen al inicio de cada archivo de `evidencia/cluster/revision/`.
