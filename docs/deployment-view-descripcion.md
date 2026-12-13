# Estructura de despliegue · Descripción

| | |
|---|---|
| Estructura | De asignación (*allocation*): despliegue (Bass, Clements y Kazman) |
| Diagrama | [`deployment-view.drawio`](deployment-view.drawio) (exportado en [`deployment-view.png`](deployment-view.png); **pendiente de actualizar:** todavía muestra Docker DNS como Service Discovery y no incluye `registry`) · catálogo técnico completo en [`deployment-view.md`](deployment-view.md) |
| Fuente | `docker-compose.yml`, `reverse-proxy/`, `api-gateway/traefik.yml`, `rabbitmq/topology.json`, `rabbitmq/cluster.conf`, `rabbitmq/haproxy.cfg` y el `Dockerfile` de cada componente, en `main` @ `ba16418` (Cluster Pattern: [`p4/cluster_tested.md`](p4/cluster_tested.md); Load Balancer y escalamiento horizontal: [`p4/load-balancer.md`](p4/load-balancer.md); Service Discovery: [`p4/service-discovery.md`](p4/service-discovery.md)), más la vista C&C del Prototipo 4 (conectores C1 a C22) |
| Elementos del Prototipo 4 tomados de la vista C&C | `bololo_ratings_read` con una réplica de solo lectura de `bololo_ratings_db` (Replication Pattern). Los contenedores `ratings-read` y `ratings-postgres-replica` están **planeados: todavía no están en `docker-compose.yml`**. Mientras tanto, `frontend` lee el ranking de las réplicas de `ratings-service`. En los contenedores planeados, su imagen, puerto y configuración siguen las de `ratings-service` y `ratings-postgres`, y hay que confirmarlos cuando se integre esa rama |

## Contenido

1. [La vista de despliegue](#1-la-vista-de-despliegue)
2. [Elementos arquitectónicos](#2-elementos-arquitectónicos)
3. [Relaciones](#3-relaciones)
4. [Patrones arquitectónicos](#4-patrones-arquitectónicos)
5. [Fuentes](#5-fuentes)

---

## 1. La vista de despliegue

En Bass, Clements y Kazman la estructura de despliegue es una **estructura de asignación**: muestra cómo los elementos de software se asignan al entorno en el que se ejecutan. Responde dos preguntas:

- **Dónde** se ejecuta cada elemento de software, y qué necesita ese entorno (imagen, runtime, puertos, redes, almacenamiento).
- **Qué nodos están conectados** entre sí y por qué canal.

No responde **cómo interactúan** los componentes. Protocolos, mensajes y direcciones son conectores y pertenecen a la vista de componentes y conectores (C&C). Por eso esta vista toma los elementos de software de la vista C&C, los ubica en el entorno y une los nodos solo con caminos de comunicación que indican el canal.

En BOLOLó el entorno es un único host con Docker Engine y Docker Compose v2. Ahí corren 21 contenedores de 18 servicios (el Lobby con 3 réplicas y Ratings con 2), conectados a 8 redes Docker (segmentadas en el escenario 3), con 7 volúmenes y 8 secretos. En el Prototipo 4, tres contenedores forman el clúster del broker, el Lobby corre en réplicas detrás de un balanceador y un registro (`registry`, Consul) hace el descubrimiento de servicios. Está planeada una réplica de solo lectura para la base de Ratings: con ella serían 20 servicios, 23 contenedores y 8 volúmenes. El dispositivo del jugador queda fuera del sistema.

## 2. Elementos arquitectónicos

Un elemento arquitectónico tiene un conjunto claro de **responsabilidades**, una **frontera** definida y un conjunto de **interfaces**. En esta vista hay dos clases de elementos: los de software, que se asignan, y los del entorno, que reciben la asignación.

### 2.1 Elementos de software

Son los mismos de la vista C&C y en el diagrama se dibujan **fuera** de la infraestructura.

| Elemento | Tipo | Responsabilidad | Tecnología |
|---|---|---|---|
| `bololo_web_ssr` | Componente (presentación) | Único componente de presentación de la vista C&C: genera el HTML inicial y sirve las páginas del lobby y de la mesa (p5.js 1.10.0) | JavaScript sobre Node.js |
| `bololo_reverse_proxy` | Componente (borde) | Único punto expuesto: TLS, filtrado de rutas y límite de tasa | Configuración de Nginx |
| `bololo_gat` | Componente (borde) | Enruta cada petición al servicio que corresponde | Configuración de Traefik |
| `bololo_auth` | Componente (lógica) | Cuentas, contraseñas y emisión de sesiones | Java 21, Spring Boot 3.5.5 |
| `bololo_lobby` | Componente (lógica) | Sesiones, salas, inicio de partidas y resultados | Python 3.12, FastAPI 0.143.0 |
| `bololo_game` | Componente (lógica) | Reglas y estado de las partidas | Go, gorilla/websocket 1.5.3 |
| `bololo_bots` | Componente (lógica) | Llena salas con bots y los hace jugar | Elixir 1.17.3 |
| `bololo_ratings` | Componente (lógica) | Ranking Elo por modo: consume `game.finished` y escribe en la base primaria | Python 3.12, FastAPI 0.143.0 |
| `bololo_ratings_read` (planeado) | Componente (lógica) | Lado de lectura de Ratings: atiende las consultas de `bololo_web_ssr` (ranking y perfiles) sobre la réplica | Python 3.12 (como `bololo_ratings`) |
| Docker DNS | Componente (plataforma) | Resuelve el nombre de cada servicio a las IP de todas sus réplicas, solo dentro de las redes compartidas y sin saber cuáles están sanas. Respaldo de `bololo_registry` | Servidor DNS embebido de Docker Engine (`127.0.0.11`) |
| `bololo_mq` | Componente (mensajería) | Exchange, colas y bindings de los eventos, replicados en los 3 nodos del clúster | RabbitMQ 3.13.7, colas quorum, `topology.json` y `cluster.conf` |
| `bololo_mq_lb` | Componente (balanceador) | Punto de entrada único del clúster: reparte las conexiones AMQP entre los nodos sanos | HAProxy 3.2.28, `haproxy.cfg` |
| `bololo_lobby_lb` | Componente (balanceador) | Punto de entrada único del Lobby: reparte peticiones y streams SSE entre las réplicas sanas | HAProxy 3.2.28, `lobby-manager/haproxy.cfg` |
| `bololo_auth_db`, `bololo_lobby_db`, `bololo_ratings_db` | Almacén de datos | Datos persistentes de cada servicio. Planeada: una réplica de solo lectura de `bololo_ratings_db` | PostgreSQL 16.15 |
| `bololo_game_db` | Almacén de datos | Estado de las partidas en curso | Redis 7.4.11 |
| Certificado TLS | Especificación de despliegue | Identidad del servidor en HTTPS | `certs/bololo.crt` + `.key` |
| `docker-compose.yml` + `.env` + secretos | Especificación de despliegue | Declara contenedores, redes, volúmenes, puertos y secretos | Docker Compose v2 |
| Navegador web | Componente externo | Permite al jugador interactuar con el sistema. No es parte de BOLOLó ni lo asigna el sistema | Chrome, Firefox, Edge |

### 2.2 Elementos del entorno

**Nodos.** Equipos y contenedores donde se ejecuta el software.

| Elemento | Tipo | Responsabilidad | Frontera | Interfaces |
|---|---|---|---|---|
| PC, portátil o teléfono del jugador | «device», externo | Ejecutar el navegador del jugador | Fuera del sistema, en Internet o la LAN | Conexión TCP/IP hacia los puertos 80 y 443 del host |
| Host Docker | «device» | Alojar todos los contenedores, redes, volúmenes y secretos | La máquina física. Solo los puertos 80 y 443 son visibles desde fuera | Puertos 80 y 443 |
| `reverse-proxy` | «container» | Alojar `bololo_reverse_proxy` y el certificado | Redes `public` y `edge`. Sistema de archivos de solo lectura y capacidades mínimas | Puertos de host 80 y 443 |
| `traefik` | «container» | Alojar `bololo_gat` | Redes `edge` (10.250.0.3) y `services` (10.251.0.2). Sin puertos en el host | 8000/tcp; socket de Docker |
| `frontend` | «container» | Alojar `bololo_web_ssr` y los archivos de sus páginas | Red `services` | 3000/tcp |
| `auth` | «container» | Alojar `bololo_auth` | Redes `services` y `auth-data`; usuario sin privilegios | 8080/tcp |
| `lobby-lb` | «container» | Alojar el balanceador del Lobby | Red `services` con IP fija 10.251.0.3; solo lectura, `cap_drop: ALL` | 8000/tcp, sin publicar |
| `lobby-manager` ×N | «container», réplicas (3 por defecto) | Alojar `bololo_lobby`, una copia por réplica | Redes `services`, `lobby-data` y `messaging`; usuario sin privilegios; solo recibe tráfico de `lobby-lb` | 8000/tcp |
| `game-logic` | «container» | Alojar `bololo_game` | Redes `services`, `game-data` y `messaging`; usuario sin privilegios | 8081/tcp |
| `bot-service` | «container» | Alojar `bololo_bots` | Red `services`; usuario sin privilegios | 8090/tcp |
| `registry` | «container» | Alojar el registro de servicios | Red `services` con IP fija 10.251.0.4; solo lectura, `cap_drop: ALL`, sin datos en disco | 8500/tcp (HTTP) y 8600/udp y tcp (DNS), sin publicar |
| `ratings-service` ×N | «container», réplicas (2 por defecto) | Alojar `bololo_ratings`, una copia por réplica | Redes `services`, `ratings-data` y `messaging`; usuario sin privilegios | 8000/tcp |
| `ratings-read` (planeado) | «container» | Alojar `bololo_ratings_read` | Redes `services` y `ratings-data`; usuario sin privilegios; usuario de base de datos de solo lectura | 8000/tcp, sin publicar |
| `rabbitmq-lb` | «container» | Alojar el balanceador del broker | Red `messaging`, alias `rabbitmq` (la URL de los clientes no cambió); solo lectura, `cap_drop: ALL` | 5672 y 15672/tcp, sin publicar |
| `rabbitmq-1`, `rabbitmq-2`, `rabbitmq-3` | «container», agrupados en un «cluster» | Alojar cada nodo del broker | Red `messaging`; volumen propio cada uno; secreto `rabbitmq_erlang_cookie` | 5672, 15672, 4369 y 25672/tcp, sin publicar |
| `auth-postgres`, `postgres`, `ratings-postgres`, `redis` | «container» | Alojar cada uno un almacén de datos; `ratings-postgres` será la primaria de `bololo_ratings_db` cuando se integre la réplica | Solo la red de datos de su dueño (`auth-data`, `lobby-data`, `ratings-data`, `game-data`); volumen propio | 5432/tcp (×3), 6379/tcp |
| `ratings-postgres-replica` (planeado) | «container» | Alojar la réplica de solo lectura (*hot standby*) de `bololo_ratings_db` | Red `ratings-data`; volumen propio `ratings-pg-replica-data`; recibe los cambios de la primaria por replicación en flujo | 5432/tcp, sin publicar |

**Entornos de ejecución.** Son el software de base que, dentro de cada nodo, ejecuta el elemento asignado.

| Entorno de ejecución | Nodo | Ejecuta |
|---|---|---|
| Docker Engine | Host Docker | Los 21 contenedores (con 3 réplicas del Lobby y 2 de Ratings), sus healthchecks y reinicios; el DNS embebido (`127.0.0.11`) donde corre Docker DNS |
| Nginx 1.30.5 | `reverse-proxy` | `bololo_reverse_proxy` |
| Traefik 3.7.14 | `traefik` | `bololo_gat` |
| Node.js 22.14.0 | `frontend` | `bololo_web_ssr` y los archivos de sus páginas |
| CPython 3.12 + Uvicorn 0.54.0 | cada réplica de `lobby-manager` y de `ratings-service` | `bololo_lobby` y `bololo_ratings` (una copia por réplica) |
| Consul 1.22.7 | `registry` | `bololo_registry` |
| CPython 3.12 + Uvicorn | `ratings-read` (planeado) | `bololo_ratings_read` |
| Runtime de Go 1.27.2 (binario estático) | `game-logic` | `bololo_game` |
| Erlang/OTP 27.1.2 | `bot-service` | `bololo_bots` |
| JVM Temurin JRE 21 | `auth` | `bololo_auth` |
| HAProxy 3.2.28 (modo TCP) | `rabbitmq-lb` | `bololo_mq_lb` |
| HAProxy 3.2.28 (modo HTTP) | `lobby-lb` | `bololo_lobby_lb` |
| Erlang/OTP 26 + servidor RabbitMQ 3.13.7 (×3) | `rabbitmq-1`, `rabbitmq-2`, `rabbitmq-3` | `bololo_mq` (una réplica en cada nodo) |
| PostgreSQL 16.15 (×3) y Redis 7.4.11 | contenedores de datos | Los cuatro almacenes de datos (`ratings-postgres` como primaria de `bololo_ratings_db`) |
| PostgreSQL 16.15 en modo *hot standby* | `ratings-postgres-replica` (planeado) | La réplica de solo lectura de `bololo_ratings_db` |

**Canales y almacenamiento.**

| Elemento | Tipo | Responsabilidad | Frontera |
|---|---|---|---|
| Internet / LAN | Canal físico | Llevar el tráfico del jugador hasta el host | Externo, no confiable |
| `public` | Red Docker (bridge) | Recibir el tráfico de los puertos 80 y 443 | Solo `reverse-proxy` |
| `edge` | Red Docker, `internal: true` | Unir el proxy con el gateway | Solo `reverse-proxy` (10.250.0.2) y `traefik` (10.250.0.3). Sin salida a Internet |
| `services` | Red Docker, `internal: true`, subred 10.251.0.0/24 | Unir el gateway con los servicios y los servicios entre sí | `traefik` (10.251.0.2), `lobby-lb` (10.251.0.3), `registry` (10.251.0.4), `frontend`, `auth`, las réplicas de `lobby-manager` y de `ratings-service`, `game-logic`, `bot-service` y, cuando se integre, `ratings-read` (planeado). Sin datos ni broker |
| `auth-data` | Red Docker, `internal: true` | Unir `auth` con su base | Solo `auth` y `auth-postgres` |
| `lobby-data` | Red Docker, `internal: true` | Unir `lobby-manager` con su base | Solo las réplicas de `lobby-manager` y `postgres` |
| `ratings-data` | Red Docker, `internal: true` | Unir `ratings-service` con su base. Planeado: lecturas en la réplica y replicación desde la primaria | Solo las réplicas de `ratings-service` y `ratings-postgres`. Planeados: `ratings-read` y `ratings-postgres-replica` |
| `game-data` | Red Docker, `internal: true` | Unir `game-logic` con Redis | Solo `game-logic` y `redis` |
| `messaging` | Red Docker, `internal: true` | Unir el broker con sus clientes y los nodos del clúster entre sí | Solo `lobby-manager`, `game-logic`, `ratings-service`, `rabbitmq-lb` y `rabbitmq-1..3` |
| 7 volúmenes con nombre | Almacenamiento | Persistir datos de PostgreSQL, Redis y de cada nodo de RabbitMQ. Planeado: uno más para la réplica de Ratings | Disco del host; sobreviven al reinicio de los contenedores |
| DNS embebido de Docker (`127.0.0.11`) | Servicio de Docker Engine | Resolver nombres de servicio dentro de cada red. Lo usa `rabbitmq-lb` para encontrar los nodos del broker y es el respaldo de `registry` | No sabe si una instancia está sana. Cada contenedor solo resuelve los nombres de las redes en las que está |
| 8 secretos Docker | Almacenamiento | Entregar las llaves RS256 solo a `auth`, `lobby-manager` y `game-logic`; la cookie de Erlang a los nodos de RabbitMQ; y los tokens del registro a `registry`, `lobby-manager` y `ratings-service` | Archivos en `/run/secrets` de cada contenedor |

## 3. Relaciones

| Relación | Entre | Significado | Notación en el diagrama |
|---|---|---|---|
| **Asignado a** (`«deployed_in»`) | Elemento de software → entorno de ejecución | El elemento se instala y se ejecuta en ese entorno | Flecha roja punteada |
| **Contención** | Entorno de ejecución ⊂ contenedor ⊂ host | Un entorno vive dentro de un nodo, y los contenedores dentro del host | Anidamiento de cajas |
| **Camino de comunicación** | Nodo — nodo | Los dos nodos intercambian datos en ejecución por ese canal. No indica protocolo ni dirección | Línea sin punta, con estereotipo. Gris de rayas para `«local socket»` y gris punteada para `«embedded DNS»` |
| **Conexión a red** | Contenedor — red Docker | El contenedor tiene una interfaz en esa red | Caja dentro de la zona; en el borde si está en dos redes |
| **Mapeo de puertos** | Puerto del host → puerto del contenedor | El host reenvía el puerto al contenedor | Flecha negra (`443 → 443`, `80 → 80`) |
| **Montaje** | Contenedor — volumen o archivo del host | El contenedor guarda o lee datos en el host | Línea amarilla punteada |
| **Se ejecuta en (externo)** | Navegador → dispositivo del jugador | Solo contexto: el sistema no asigna este elemento | Flecha gris punteada |

### 3.1 Asignación (`«deployed_in»`)

| Elemento de software | Entorno de ejecución | Nodo |
|---|---|---|
| `bololo_reverse_proxy`, certificado TLS | Nginx 1.30.5 | `reverse-proxy` |
| `bololo_gat` | Traefik 3.7.14 | `traefik` |
| `bololo_web_ssr` | Node.js 22.14.0 | `frontend` |
| `bololo_auth` | JVM Temurin JRE 21 | `auth` |
| `bololo_lobby` | CPython 3.12 + Uvicorn, en cada réplica | `lobby-manager` ×N |
| `bololo_lobby_lb` | HAProxy 3.2.28 | `lobby-lb` |
| `bololo_game` | Go 1.27.2 | `game-logic` |
| `bololo_bots` | Erlang/OTP 27.1.2 | `bot-service` |
| `bololo_ratings` | CPython 3.12 + Uvicorn, en cada réplica | `ratings-service` ×N |
| `bololo_registry` | Consul 1.22.7 | `registry` |
| `bololo_ratings_read` (planeado) | CPython 3.12 + Uvicorn | `ratings-read` |
| `bololo_mq` | Erlang/OTP 26 + RabbitMQ, en cada nodo | `rabbitmq-1`, `rabbitmq-2`, `rabbitmq-3` («cluster») |
| `bololo_mq_lb` | HAProxy 3.2.28 | `rabbitmq-lb` |
| `bololo_auth_db`, `bololo_lobby_db` | PostgreSQL 16.15 | `auth-postgres`, `postgres` |
| `bololo_ratings_db` | PostgreSQL 16.15 | `ratings-postgres`. Planeado: *hot standby* en `ratings-postgres-replica` (solo lectura) |
| `bololo_game_db` | Redis 7.4.11 | `redis` |
| Docker DNS | Docker Engine | Host Docker |
| `docker-compose.yml` + `.env` + secretos | Docker Engine | Host Docker |

Propiedades de la asignación:

- Cada elemento de software tiene **exactamente un** destino, salvo `bololo_mq` (una réplica en cada nodo del clúster) y `bololo_lobby` y `bololo_ratings` (una copia en cada réplica de `lobby-manager` y `ratings-service`). Cuando se integre la replicación, `bololo_ratings_db` tendrá una primaria y una réplica de solo lectura.
- Es **estática**: ningún elemento migra de nodo en ejecución. Solo cambia cuántas réplicas de `lobby-manager` y `ratings-service` corren (`--scale`); cada una se anuncia en `registry`, donde las encuentran `lobby-lb` y `frontend`.
- Como en la vista C&C del Prototipo 4, `bololo_web_ssr` es el único componente de presentación (se retiraron `bololo_lobby_fe` y `bololo_game_fe`). Se asigna a `frontend` y no al navegador: el navegador solo descarga las páginas cuando el jugador las abre.
- Docker DNS es parte de la plataforma: se asigna a Docker Engine y no a un contenedor propio. `bololo_registry`, en cambio, tiene el suyo: `registry`.

### 3.2 Caminos de comunicación

| Nodo | Nodo | Estereotipo | Multiplicidad |
|---|---|---|---|
| Dispositivo del jugador | `reverse-proxy` | `«internet»` | `*` a `1` |
| `reverse-proxy` | `traefik` | `«edge network»` | 1 a 1 |
| `traefik` | `frontend`, `auth`, `lobby-lb`, `game-logic`, `bot-service`, `ratings-service` | `«services network»` | 1 a 1 cada uno |
| `lobby-lb` | réplicas de `lobby-manager` | `«services network»` | 1 a N, solo a las réplicas sanas |
| `frontend` | réplicas de `ratings-service` | `«services network»` | 1 a N, solo a las réplicas sanas |
| `frontend`, `lobby-lb` | `registry` | `«services network»` (consulta HTTP y DNS) | 1 a 1 cada uno |
| réplicas de `lobby-manager` y `ratings-service` | `registry` | `«services network»` (registro y chequeo de salud) | N a 1 |
| `frontend` | `ratings-read` (planeado) | `«services network»` | 1 a 1 (C11: el ranking se leerá del lado de lectura) |
| `bot-service` | `auth`, `lobby-lb`, `game-logic` | `«services network»` | 1 a 1 cada uno |
| réplicas de `lobby-manager` | `game-logic` | `«services network»` | N a 1 |
| `game-logic`, réplicas de `lobby-manager`, `ratings-service` | `rabbitmq-lb` (como `rabbitmq`) | `«messaging network»` | 1 a 1 cada uno (N a 1 las réplicas) |
| `rabbitmq-lb` | `rabbitmq-1`, `rabbitmq-2`, `rabbitmq-3` | `«messaging network»` | 1 a 3, solo a los nodos sanos |
| `rabbitmq-1`, `rabbitmq-2`, `rabbitmq-3` | entre sí | `«messaging network»` (distribución Erlang y replicación Raft) | malla completa |
| `auth` | `auth-postgres` | `«auth-data network»` | 1 a 1 |
| réplicas de `lobby-manager` | `postgres` | `«lobby-data network»` | N a 1 |
| réplicas de `ratings-service` | `ratings-postgres` | `«ratings-data network»` | N a 1 |
| `ratings-read` (planeado) | `ratings-postgres-replica` (planeado) | `«ratings-data network»` | 1 a 1 |
| `ratings-postgres` | `ratings-postgres-replica` (planeado) | `«ratings-data network»` (replicación en flujo) | 1 a 1 |
| `game-logic` | `redis` | `«game-data network»` | 1 a 1 |
| `traefik` | Docker Engine | `«local socket»` | 1 a 1 |
| `lobby-lb`, `rabbitmq-lb` | Docker Engine | `«embedded DNS»` (`127.0.0.11`: nodos del broker para `rabbitmq-lb`, respaldo de `registry` para `lobby-lb`) | 1 a 1 cada uno |

Ningún otro par comparte red. `frontend` y `bot-service` solo están en `services`, así que no resuelven ninguna base de datos, ni `rabbitmq`, ni sus nodos; `lobby-manager` no resuelve `redis`.

## 4. Patrones arquitectónicos

Un patrón arquitectónico estructural es una colección con nombre de decisiones de diseño que resuelve un problema estructural recurrente. Se clasifican en patrones de **organización** (cómo se agrupan los componentes), de **comunicación** (cómo interactúan) y de **distribución** (cómo y dónde se ejecutan). Esta vista documenta los de **distribución**, que cubren la asignación, la ejecución autónoma y la infraestructura. Los de organización y comunicación se describen en las vistas de capas y C&C.

### 4.1 Cliente-servidor de tres niveles (*three-tier*)

| | |
|---|---|
| Problema | Separar dónde se ejecuta la interfaz, la lógica y los datos para que cada parte tenga su propio entorno y su propia frontera de seguridad |
| Solución en BOLOLó | **T1 · Cliente**: el dispositivo del jugador, que ejecuta en su navegador las páginas que sirve `bololo_web_ssr`. **T2 · Servidor de aplicación**: `reverse-proxy`, `traefik`, `frontend`, el balanceador `lobby-lb` y los servicios (`auth`, réplicas de `lobby-manager`, `game-logic`, `bot-service`, réplicas de `ratings-service`, el registro `registry` y, planeado, `ratings-read`). **T3 · Datos y mensajería**: los cuatro contenedores de datos, la réplica planeada `ratings-postgres-replica`, el balanceador `rabbitmq-lb` y el clúster `rabbitmq-1..3`. Los mismos niveles de la vista de capas |
| Elementos | Dispositivo del jugador, host Docker, todos los contenedores |
| Consecuencias | Cada nivel cambia o escala sin tocar los otros. T2 y T3 están en el mismo host, así que la separación entre ellos la dan las redes y no el hardware |

### 4.2 Un servicio por contenedor (*Service Instance per Container*)

| | |
|---|---|
| Problema | Desplegar componentes escritos en lenguajes y runtimes distintos (Java, Python, Go, Elixir, Node.js) sin que sus dependencias choquen |
| Solución en BOLOLó | Cada componente tiene su propia imagen con el entorno de ejecución que necesita, su healthcheck y su política `restart: unless-stopped`. Docker Compose los arranca en orden con `depends_on: service_healthy`. Los seis componentes propios (presentación, auth, lobby, game, bots y ratings) tienen su `Dockerfile` y su workflow de integración continua; Nginx, Traefik, HAProxy, Consul, RabbitMQ, PostgreSQL y Redis usan imágenes oficiales con versión fija |
| Elementos | Los 21 contenedores y sus entornos de ejecución; Docker Engine |
| Consecuencias | Ejecución autónoma: un contenedor se reconstruye, reinicia o reemplaza sin afectar a los demás. Está planeado separar Ratings en dos, uno para escribir (`ratings-service`) y otro para leer (`ratings-read`), cada uno con su componente |

### 4.3 Base de datos por servicio (*Database per Service*)

| | |
|---|---|
| Problema | Evitar que un servicio dependa del esquema o la disponibilidad de los datos de otro |
| Solución en BOLOLó | Cada almacén tiene su propio contenedor de base de datos y su propio volumen: `auth-postgres` para `bololo_auth`, `postgres` para `bololo_lobby`, `ratings-postgres` para `bololo_ratings` y `redis` para `bololo_game`. Cada uno usa credenciales propias. La réplica planeada `ratings-postgres-replica` será una copia de `bololo_ratings_db` y solo la usará el mismo servicio, desde su lado de lectura |
| Elementos | 4 contenedores de datos, 4 volúmenes. Planeado: la réplica de Ratings con el suyo |
| Consecuencias | Un fallo o una migración en una base no afecta a las otras. Desde el escenario 3 la separación la imponen las credenciales y también la red: cada base está en una red que solo comparte con su servicio dueño |

### 4.4 Segmentación de red por zonas de confianza

| | |
|---|---|
| Problema | Exponer el sistema a Internet sin exponer los servicios internos ni el componente que tiene acceso al socket de Docker |
| Solución en BOLOLó | Redes en cadena en el borde y redes por necesidad de comunicación adentro. `public` solo tiene a `reverse-proxy`, el único contenedor con puertos en el host. `edge` (IP fijas) une `reverse-proxy` con `traefik`. `services` (subred 10.251.0.0/24) une `traefik` con los servicios y los servicios entre sí. Cada almacén tiene una red propia compartida solo con su dueño (`auth-data`, `lobby-data`, `ratings-data`, `game-data`), y `messaging` une el broker (balanceador y nodos) con sus tres clientes. Todas salvo `public` son `internal: true`. Traefik solo acepta cabeceras reenviadas desde 10.250.0.2, Ratings solo desde 10.251.0.2 y las réplicas del Lobby solo desde `lobby-lb` (10.251.0.3) |
| Elementos | Redes `public`, `edge`, `services`, `auth-data`, `lobby-data`, `ratings-data`, `game-data` y `messaging`; `reverse-proxy` y `traefik` en los bordes entre zonas; cada servicio con estado en el borde entre `services` y sus redes de datos |
| Consecuencias | Un atacante en Internet solo alcanza Nginx, que no tiene el socket de Docker. Ningún contenedor interno puede salir a Internet ni publicarse por error. Un servicio comprometido solo resuelve los almacenes y el broker que necesita. Riesgo residual: `services` sigue siendo compartida, así que un servicio comprometido aún alcanza a los demás servicios; el tráfico interno no va cifrado |

### 4.5 Punto único de entrada en el borde (*Reverse Proxy* + *API Gateway*)

| | |
|---|---|
| Problema | Dar a los clientes una sola dirección y concentrar en el borde lo que todas las peticiones necesitan |
| Solución en BOLOLó | Dos nodos en serie con responsabilidades distintas. `reverse-proxy` (Nginx) termina TLS, filtra rutas y limita la tasa por IP. `traefik` enruta por ruta a cada servicio. Los servicios no tienen puertos en el host |
| Elementos | Puertos 80 y 443 del host, `reverse-proxy`, `traefik` |
| Consecuencias | El cliente solo conoce `https://<host>`. El borde es el único lugar donde se configuran el certificado, HSTS y los límites. Cada petición pasa por un salto más |

### 4.6 Configuración externalizada (*Externalized Configuration*)

| | |
|---|---|
| Problema | Usar la misma imagen en distintas máquinas sin incluir en ella contraseñas, llaves ni certificados |
| Solución en BOLOLó | `docker-compose.yml` y `.env` declaran variables y credenciales. La configuración de Nginx, Traefik y RabbitMQ se monta de solo lectura. Las llaves RS256 llegan como secretos Docker solo a los contenedores que las usan, y el certificado TLS se genera en cada máquina con `scripts/gen-certs.sh` |
| Elementos | Especificaciones de despliegue (compose, `.env`, certificado), secretos, montajes |
| Consecuencias | Cambiar contraseñas, certificado o llaves no requiere reconstruir imágenes. Compose no arranca si falta una variable obligatoria (`${VAR:?}`) |

### 4.7 Patrones de calidad que se apoyan en este despliegue

No son patrones estructurales, pero la vista de despliegue muestra dónde quedan:

| Patrón | Escenario | Dónde se despliega |
|---|---|---|
| Secure Channel (TLS + HSTS) | Escenario 1 | En el nodo `reverse-proxy`, puerto 443 |
| Reverse Proxy | Escenario 2 | `reverse-proxy` delante de `traefik`, en las redes `public` y `edge` |
| Network Segmentation | Escenario 3 | Redes `services`, `*-data` y `messaging`; cada contenedor solo en las redes que necesita |
| Rate Limiting | Escenario 5 | En el nodo `reverse-proxy`, límites por IP |
| **Cluster Pattern** (Active/Active, 3 nodos simétricos) | Prototipo 4, confiabilidad 3 ([`p4/cluster_tested.md`](p4/cluster_tested.md)) | «cluster» `rabbitmq-1..3` con colas quorum, y `rabbitmq-lb` delante, en la red `messaging`. Tolera la caída de 1 nodo sin perder mensajes |
| **Service Discovery** | Prototipo 4, confiabilidad 2 ([`p4/service-discovery.md`](p4/service-discovery.md)) | `registry` (Consul) en la red `services`. Las réplicas de `lobby-manager` y `ratings-service` se registran solas. Una réplica que no contesta sale en 7 a 8 s. `lobby-lb` y `frontend` le preguntan cuáles están sanas. El DNS de Docker no conoce la salud de las réplicas y queda como respaldo |
| **Load Balancer** | Prototipo 4, rendimiento 1 ([`p4/load-balancer.md`](p4/load-balancer.md)) | `lobby-lb` (HAProxy, `leastconn`) delante de las réplicas de `lobby-manager`, en la red `services`. Saca una réplica caída en ~3 s |
| **Replication Pattern** (réplica de solo lectura, *hot standby*) | Prototipo 4, confiabilidad 1 (vista C&C). **Planeado, todavía no está en Compose** | `ratings-postgres-replica` recibe los cambios de `ratings-postgres` por replicación en flujo, en la red `ratings-data`. `bololo_ratings_read` (`ratings-read`) lee de la réplica y `bololo_ratings` sigue escribiendo en la primaria. Si la primaria cae, el ranking sigue legible y la réplica se puede promover |
| **Escalamiento horizontal** | Prototipo 4, rendimiento 2 ([`p4/escalamiento-horizontal.md`](p4/escalamiento-horizontal.md)) | `lobby-manager` ×N (`deploy.replicas`, `--scale` en caliente). Los eventos de sala viajan por el fanout `lobby.sse` del clúster RabbitMQ y la presencia queda en `postgres` |

### 4.8 Limitaciones del despliegue actual

- **Un solo host.** Si el host cae, cae todo el sistema. El clúster del broker protege de la caída de un nodo (contenedor), no del host: sus tres nodos corren en la misma máquina.
- **Instancia única.** Los balanceadores `rabbitmq-lb` y `lobby-lb` son uno cada uno (no guardan estado y se reinician en menos de un segundo). `registry` también es uno solo: si cae, `lobby-lb` y `frontend` siguen con las últimas réplicas que conocían. `game-logic` guarda las partidas activas en memoria, así que no se puede replicar sin cambiar el diseño. `lobby-manager` sí se replica desde el Prototipo 4: sus réplicas comparten `postgres`, que pasa a ser el siguiente cuello. `bololo_ratings_db` corre en una sola instancia hasta que se integre la réplica de solo lectura, cuya promoción tampoco sería automática.
- **Elementos pendientes en Compose.** `ratings-read` y `ratings-postgres-replica` vienen de la vista C&C del Prototipo 4 y todavía no están en `docker-compose.yml`.
- **Sin límites de recursos.** Los contenedores comparten la CPU y la RAM del host sin cuotas.

## 5. Fuentes

- L. Bass, P. Clements y R. Kazman, *Software Architecture in Practice*, 4.ª ed., cap. 1 (estructuras de asignación: despliegue).
- J. A. Vergara Vargas, *Architectural Elements, Relations and Properties* y *Structural Architectural Patterns*, Arquitectura de Software 2026-II, UNAL.
- C. Richardson, Microservice Architecture patterns: [Service Instance per Container](https://microservices.io/patterns/deployment/service-per-container.html), [Database per Service](https://microservices.io/patterns/data/database-per-service.html), [Externalized Configuration](https://microservices.io/patterns/externalized-configuration.html).
- Escenarios del equipo: [`p3/esc1_tested.md`](p3/esc1_tested.md), [`p3/esc2.md`](p3/esc2.md), [`p3/esc5.md`](p3/esc5.md); vista de capas: [`layered-view.md`](layered-view.md).
