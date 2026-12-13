# Escenario de confiabilidad 2 · Service Discovery Pattern (registro de servicios)

| | |
|---|---|
| Atributo de calidad | Confiabilidad: **alta disponibilidad** y **tolerancia a fallas** de las llamadas entre servicios |
| Tácticas | Recuperarse de fallas: **reconfiguración**, reintento. Detectar fallas: monitor, *heartbeat*. Prevenir fallas: retirar del servicio |
| Patrón | **Service Discovery** con registro explícito (Consul) y autorregistro de las réplicas |
| Rama | `feature/p4-service-discovery` (desde `main` @ `b927f49`) |
| Responsable | Julián |
| Evidencia | [`docs/p4/evidencia/sd/`](evidencia/sd/) |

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

---

## 1. Estado antes del cambio

En `main` los servicios se encuentran por su nombre en el DNS de Docker. Ese DNS sabe qué contenedores existen, pero no si su aplicación responde.

| Hecho | Por qué importa | Evidencia |
|---|---|---|
| Con 2 réplicas de `ratings-service` y una congelada, el DNS de Docker sigue entregando las dos direcciones | Quien resuelve el nombre puede recibir la de una réplica que no contesta | [`antes/02`](evidencia/sd/antes/02-replica-congelada.txt) |
| Con un menú cada 5 s, **15 de los 24** menús pedidos durante la falla salieron sin ranking (12 de 24 en otra corrida) | `frontend` abre una conexión nueva por menú y cada vez vuelve a sortear la réplica. No se corrige solo: dura lo que dure la falla | [`antes/02`](evidencia/sd/antes/02-replica-congelada.txt) |
| `lobby-lb` sí descarta réplicas enfermas, pero con un chequeo propio que solo sirve para el Lobby | Cada cliente tendría que repetir esa lógica | `lobby-manager/haproxy.cfg` |
| Ningún elemento de la arquitectura responde "qué instancias hay y cuáles están sanas" | El descubrimiento queda implícito en la plataforma | — |

## 2. Escenario de calidad

| | |
|---|---|
| **Fuente** | Falla interna de una réplica, o el equipo al escalar un servicio |
| **Estímulo** | Una réplica deja de responder sin que su contenedor muera (`docker pause`), aparecen réplicas nuevas o cae el propio registro |
| **Artefacto** | Las llamadas `frontend` → `ratings-service` y `lobby-lb` → réplicas de `lobby-manager` |
| **Entorno** | Operación normal, con 2 réplicas de Ratings y 2 o más del Lobby |
| **Respuesta** | El registro deja de entregar la réplica enferma y la vuelve a entregar cuando se recupera. Mientras la detecta, el cliente reintenta en otra. Las réplicas nuevas se registran solas. Si cae el registro, los clientes siguen con lo último que conocían |
| **Medida** | **0 de 28** menús sin ranking con una réplica congelada 2 minutos (antes: 15 de 28). La réplica sale del registro en **7 a 8 s** y vuelve en **~2 s**. Con el registro caído 45 s: **0 de 400** menús sin ranking y **2 de 400** peticiones fallidas al Lobby |
| **Táctica** | §3.2 |
| **Patrón** | Service Discovery |
| **Implementación** | `registry` (Consul 1.22.7), autorregistro en `app/registry.py`, `presentation-ssr/src/discovery.js` y `lobby-manager/haproxy.cfg`. Detalle en §5 |
| **Evidencia** | §7 |
| **Compromisos** | Un contenedor más y hasta 8 s de menús más lentos mientras se detecta la falla. Detalle en §8 |

## 3. El patrón aplicado a Bololó

### 3.1 Las tres piezas

| Pieza del patrón | En Bololó |
|---|---|
| **Registro de servicios** | `bololo_registry`: Consul con un solo servidor. Guarda nombre, dirección, puerto y salud de cada instancia |
| **Registro de instancias** | *Self-registration*: cada réplica de `lobby-manager` y `ratings-service` anuncia su IP al arrancar, comprueba cada 5 s que siga registrada y se retira al apagarse |
| **Descubrimiento** | De los dos tipos. **Del lado del servidor:** `lobby-lb` pregunta por DNS (registro SRV) y los clientes solo conocen el balanceador. **Del lado del cliente:** `frontend` pregunta por HTTP y elige la instancia |

```
lobby-manager ×N ──┐  se registran            ┌── DNS (SRV) ──► lobby-lb ──► réplicas sanas del Lobby
                   ├────────────► registry ───┤
ratings-service ×N ┘  /healthz cada 1 s       └── HTTP ───────► frontend ──► réplicas sanas de Ratings
```

**Los clientes del Lobby no descubren réplicas.** Traefik y `bot-service` siguen llamando a `lobby-lb:8000` ([`load-balancer.md`](load-balancer.md)). El nombre `lobby-manager` del registro es solo para el balanceador.

### 3.2 Tácticas

| Categoría | Táctica | Dónde |
|---|---|---|
| Recuperarse: preparación y reparación | **Reconfiguración** | El conjunto de instancias que usa cada cliente cambia solo. Es la táctica que las diapositivas asocian a este patrón |
| Recuperarse: preparación y reparación | Reintento | `frontend` intenta en una segunda instancia si la primera no contesta en 800 ms |
| Detectar fallas | Monitor | Consul pide `/healthz` a cada réplica cada segundo, con 3 s para contestar. Dos fallos seguidos la marcan `critical` |
| Detectar fallas | *Heartbeat* | Cada réplica verifica cada 5 s que siga registrada y con su dirección actual |
| Prevenir fallas | Retirar del servicio | Con `only_passing`, el DNS de Consul solo entrega réplicas sanas |

### 3.3 Qué pasa si cae el registro

| Cliente | Comportamiento |
|---|---|
| `frontend` | Usa la última lista conocida. Si nunca tuvo una, usa `RATINGS_URL` (DNS de Docker) |
| `lobby-lb` | Conserva las réplicas que conocía. Si el registro vuelve vacío tras más de 30 s, pasa al grupo de **respaldo**, que encuentra las réplicas por el DNS de Docker, hasta que se registren otra vez |
| Réplicas | Siguen atendiendo y reintentan cada 5 s |

## 4. Opciones evaluadas y decisión

| Opción | A favor | En contra | Decisión |
|---|---|---|---|
| **A. Consul** | Registro explícito con chequeos de salud, DNS y HTTP. Los clientes existentes cambian poco | Un contenedor más | **Elegida** |
| B. Solo el DNS de Docker | Ya existe | No conoce la salud: es el problema de §1 | Queda como respaldo |
| C. Kubernetes (k3s, Laboratorio 8) | *Service* y CoreDNS traen el patrón integrado | Obliga a migrar todos los contenedores y a rehacer redes, secretos y TLS del Prototipo 3. `cluster_tested.md` §4.1 lo descartó por lo mismo | Descartada |
| D. Eureka | Conocido en Spring | Sin DNS: HAProxy no puede consultarlo. Solo uno de los servicios es Java | Descartada |
| E. HAProxy delante de Ratings | Igual que el Lobby | Es repetir el Load Balancer en cada servicio; no hay registro | Descartada |

**Quién registra.** Las réplicas se registran a sí mismas. La alternativa, un registrador externo que escuche a Docker, exigiría montar `docker.sock` en otro contenedor.

**Qué servicios.** Se registran los que tienen réplicas. `auth`, `game-logic` y `bot-service` corren en una sola instancia: descubrirlos no permitiría elegir otra.

## 5. Implementación

| Archivo | Cambio |
|---|---|
| `docker-compose.yml` | Servicio `registry` en `services` con IP fija `10.251.0.4`. `ratings-service` pasa a `${RATINGS_REPLICAS:-2}` réplicas. Variables `REGISTRY_*` y tres secretos. Traefik revisa `/healthz` de Ratings cada 2 s |
| `registry/consul.hcl` | Un servidor, DNS en 8600 y HTTP en 8500. `only_passing`, TTL 0 y ACL con `default_policy = "deny"` |
| `registry/entrypoint.sh` | Crea los permisos en cada arranque: lectura anónima y un token de registro por servicio |
| `lobby-manager/app/registry.py`, `ratings-service/app/registry.py` | Autorregistro. Es el mismo archivo en los dos, sin dependencias nuevas. Sin `REGISTRY_URL` no hace nada, así que los `compose.dev.yaml` no cambian |
| `lobby-manager/haproxy.cfg` | Las réplicas salen del SRV `_lobby-manager._tcp.service.consul`. Grupo `respaldo` por el DNS de Docker |
| `presentation-ssr/src/discovery.js`, `views.js` | Lista de instancias sanas con 2 s de caché, reparto por turnos y un reintento en otra instancia |
| `bootstrap/init.sh` | Genera los tokens en `secrets/registry/` |
| `scripts/e2e.sh` | Sección nueva con 11 comprobaciones |
| `scripts/p4-sd-probe.py`, `scripts/p4-sd-evidence.sh` | Sonda y generador de la evidencia |

Ratings ya admitía réplicas sin cambios: `processed_games` hace idempotente el consumo y las cuentas se bloquean con `FOR UPDATE`.

## 6. Qué cambia en la arquitectura

| Vista | Cambio |
|---|---|
| **C&C** | (1) Componente nuevo `bololo_registry`. (2) Conectores nuevos `bololo_lobby → bololo_registry` y `bololo_ratings → bololo_registry` (HTTP, registro). (3) `bololo_registry → bololo_lobby` y `→ bololo_ratings` (HTTP, chequeo de salud). (4) `bololo_lobby_lb → bololo_registry` (DNS). (5) `bololo_web_ssr → bololo_registry` (HTTP, consulta). (6) `bololo_ratings` se marca `×N` |
| **Despliegue** | Contenedor `registry` (`hashicorp/consul:1.22.7`) en `services`, IP `10.251.0.4`, con `bololo_registry` `«deployed_in»` en él. `ratings-service` pasa a réplicas ×N. 21 contenedores y 8 secretos. Dibujado en [`deployment-view.drawio`](../deployment-view.drawio) |
| **Capas** | `bololo_registry` como servicio de apoyo del T2. Segmento "Registro" en Datos e integración del Lobby y de Ratings. Dibujado en [`layered-view.drawio`](../layered-view.drawio) |
| **Descomposición** | Sin cambios: es infraestructura |

## 7. Evidencia: antes y después

Generada el 12 de diciembre de 2026 con `scripts/p4-sd-evidence.sh`. El entorno era reducido; ver [el README de la evidencia](evidencia/sd/README.md).

### 7.1 Réplica congelada, un menú cada 5 s (`02-replica-congelada.txt`)

| Medida | Antes | Después |
|---|---|---|
| Menús sin ranking | **15 de 28** (12 de 28 en otra corrida) | **0 de 28** |
| Cuándo se corrige | Cuando la réplica vuelve | En 7,1 s |
| Menús de más de 500 ms | 15 | 4 |

La réplica se congela y no se mata a propósito. Si el contenedor muere, Docker quita su nombre del DNS y `main` también se recupera. El registro aporta cuando el proceso sigue ahí pero no contesta.

### 7.2 Réplica congelada, cinco menús por segundo (`02b-trafico-continuo.txt`)

| Medida | Antes | Después |
|---|---|---|
| Menús sin ranking | 2 de 250 (entre 1 y 6 en cuatro corridas) | **0 de 250** |
| Menús de más de 500 ms | 2 | **24** |

Con tráfico continuo la diferencia es pequeña, y en lentitud `main` sale mejor. Node reutiliza su conexión: al fallar una vez se queda en la réplica sana. La rama reparte por turnos, así que hasta que el registro retira la réplica, parte de los menús la intenta primero y espera 800 ms antes de pasar a la otra.

### 7.3 Escalar en caliente (`03-escalar-en-caliente.txt`)

De 2 a 4 réplicas del Lobby: `lobby-lb` atiende con las 4 en 16 s, que incluyen el arranque de los contenedores. No se reinició ni se tocó su configuración. Al volver a 2, las retiradas salen del registro de inmediato.

### 7.4 Caída del registro (`04-caida-del-registro.txt`)

El registro cae 45 s y vuelve vacío. Las 4 réplicas se registran otra vez en 10,7 s.

| Medida | Resultado |
|---|---|
| Menús sin ranking | 0 de 400 |
| Peticiones al Lobby fallidas | 2 de 400 |

**Hallazgo.** En la primera versión, al volver vacío tras más de 30 s, HAProxy daba por vencidas todas las réplicas y el Lobby quedaba sin servidores hasta que se registraban. Por eso existe el grupo `respaldo`. Aun así, el cambio de grupo corta las conexiones abiertas: el SSE de la sala reconecta solo.

### 7.5 Otras comprobaciones

| Qué | Resultado |
|---|---|
| Sala de espera (`p4-lb-probe.py`, por Traefik) | 40 de 40 cambios vistos y 15 de 15 salas creadas |
| `/api/ratings/` por Traefik con una réplica congelada | 1 petición perdida de 99 |
| Pruebas unitarias | Lobby 94, Ratings 36, frontend 18, todas correctas |
| Sección nueva de `e2e.sh` | 11 de 11. Una corrida anterior, con Ratings recién arrancado, dio 10 de 11 por la primera consulta lenta (§9); ahora la prueba calienta las réplicas antes de medir |
| `e2e.sh` completo, con el stack entero (3 nodos de RabbitMQ, 3 réplicas del Lobby y 2 de Ratings) | 232 correctas, 1 falla y 1 omitida. La falla es del equipo de prueba: a su `.env` le faltan 5 variables de `.env.example`. La omitida es la simulación del fin de partida, que no está disponible (`DEMO_MODE`) |

### 7.6 Seguridad del Prototipo 3 (`05-seguridad.txt`)

| Escenario | Cómo se mantiene |
|---|---|
| 2 · Reverse Proxy | `registry` no publica puertos ni tiene ruta en Traefik |
| 3 · Network Segmentation | Solo está en `services`. No alcanza bases de datos ni el broker |
| Registro de réplicas falsas | Sin token, `403`. Con el token de otro servicio, `403`. Cada servicio monta solo el suyo, como Docker secret |
| Endurecimiento | Disco de solo lectura, `cap_drop: ALL`, `no-new-privileges`, usuario sin privilegios |

El catálogo se puede leer sin token dentro de `services`, porque HAProxy no puede enviar uno por DNS. Solo contiene nombres, direcciones internas y estado.

## 8. Compromisos

| Se gana | Cuesta |
|---|---|
| Ningún menú pierde el ranking por una réplica que no contesta | **Un contenedor más** (~33 MiB) y una segunda réplica de Ratings |
| El cliente no repite la lógica de salud | **Menús de ~1 s** durante los 7 a 8 s de detección (§7.2) |
| Escalar Ratings o el Lobby no toca la configuración de nadie | **Dos chequeos de salud** por réplica del Lobby: el del registro y el de HAProxy |
| Un punto único para ver qué corre y qué está sano | **Código repetido**: `registry.py` está en dos servicios porque cada imagen se construye sola |

Bajar los 3 s de espera del chequeo detectaría antes la falla, pero sacaría réplicas vivas bajo carga: es el problema que documenta `load-balancer.md` §7.5.

## 9. Riesgos residuales y trabajo futuro

1. **El registro es una sola instancia.** Su caída no corta el servicio (§7.4), pero mientras dura no se ven réplicas nuevas. En producción serían 3 servidores Consul.
2. **`auth` y `game-logic` no se registran.** Al replicarlos habría que sumarlos.
3. **Primera consulta lenta.** Una réplica de Ratings recién arrancada tardó 550 a 765 ms en su primera consulta, cerca de los 800 ms que espera `frontend`. Ya pasaba en `main`.
4. **Este escenario no cubre la base de Ratings**, solo las instancias del servicio. La caída de `ratings-postgres` la cubre el escenario de confiabilidad 1 ([`replication.md`](replication.md)).

## 10. Cómo usarlo (equipo)

```bash
docker compose run --rm --build init         # solo la primera vez: genera los tokens
docker compose up -d --build --wait
docker compose exec registry curl -s 'http://127.0.0.1:8500/v1/health/service/ratings-service?passing=true'
docker compose exec lobby-lb wget -qO- 'http://127.0.0.1:8404/stats;csv'
docker compose up -d --no-recreate --scale ratings-service=3 ratings-service
./scripts/p4-sd-evidence.sh despues          # regenera la evidencia (~8 min)
```

- **El primer paso es necesario** en equipos donde Docker exige que los archivos de los secretos existan antes de crear los contenedores (visto en Docker 29 sobre Linux). `main` tiene el mismo problema con la cookie de RabbitMQ.
- **Para registrar otro servicio Python:** copiar `registry.py`, crear su token en `bootstrap/init.sh` y `registry/entrypoint.sh`, y declarar sus `REGISTRY_*` en Compose.

## 11. Guion de la demo (3 a 4 minutos)

1. **El problema (45 s).** `antes/02`: el DNS de Docker entrega una réplica que no contesta y la mitad de los menús sale sin ranking.
2. **El registro (45 s).** Consultar `ratings-service` en Consul: dos instancias `passing`.
3. **Falla en vivo (90 s).** `docker pause bololo-integrado-ratings-service-1`. Recargar el menú: el ranking sigue. Consultar de nuevo: una sola instancia. `docker unpause` y vuelve sola.
4. **Cae el registro (30 s).** `docker compose stop registry`: el menú y las salas siguen. Con `docker compose start registry`, las réplicas se registran solas.

## 12. Referencias

- Diapositivas del curso, *Architectural Patterns for Availability*: Service Discovery Pattern (táctica *Reconfiguration*).
- Laboratorio 8, §3.1 y §7.2: descubrimiento por nombre lógico hacia una instancia sana.
- Bass, Clements y Kazman, *Software Architecture in Practice*, 4.ª ed., cap. 4: tácticas de disponibilidad.
- C. Richardson: [Service registry](https://microservices.io/patterns/service-registry.html), [Self registration](https://microservices.io/patterns/self-registration.html), [Client-side discovery](https://microservices.io/patterns/client-side-discovery.html), [Server-side discovery](https://microservices.io/patterns/server-side-discovery.html).
- Consul: [DNS](https://developer.hashicorp.com/consul/docs/services/discovery/dns-overview), [ACL](https://developer.hashicorp.com/consul/docs/security/acl).
