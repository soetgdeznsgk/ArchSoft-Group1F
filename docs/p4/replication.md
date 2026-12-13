# Escenario de confiabilidad 1 · Replication Pattern (réplica de la base de Ratings)

| | |
|---|---|
| Atributo de calidad | Confiabilidad: **alta disponibilidad** y **tolerancia a fallas** de los datos del ranking |
| Tácticas | Recuperarse de fallas: **repuesto redundante** (*redundant spare*), reintento, reconfiguración, resincronización de estado. Detectar fallas: monitor. Prevenir fallas: retirar del servicio |
| Patrón | **Replication Pattern**, variante **Warm Spare**: replicación asíncrona en flujo entre dos nodos PostgreSQL. La réplica además atiende lecturas |
| Rama | `feature/p4-ratings-replication` (desde `main` @ `5fd8b4a`) |
| Responsable | Julián |
| Evidencia | [`docs/p4/evidencia/rep/`](evidencia/rep/) |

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

En `main`, Ratings corre con 2 réplicas del servicio, pero las dos dependen de un solo contenedor de base de datos, `ratings-postgres`.

| Hecho | Por qué importa | Evidencia |
|---|---|---|
| Con `ratings-postgres` caído, **134 de 350** menús salieron sin ranking y **136 de 350** consultas a `/api/ratings/` fallaron | Replicar el servicio no sirve si todas las réplicas leen del mismo nodo | [`antes/02`](evidencia/rep/antes/02-cae-el-primario.txt) |
| La falla dura lo que tarde en volver ese mismo contenedor | No hay otro nodo que lo reemplace | [`antes/02`](evidencia/rep/antes/02-cae-el-primario.txt) |
| Los datos están en un solo volumen | Si se daña, se pierde todo el historial | `docker-compose.yml` |
| Las partidas terminadas no se pierden durante la caída: esperan en RabbitMQ | Las escrituras ya toleran una espera; las lecturas no | [`antes/02`](evidencia/rep/antes/02-cae-el-primario.txt) |

## 2. Escenario de calidad

| | |
|---|---|
| **Fuente** | Falla interna de un nodo de la base de datos |
| **Estímulo** | El primario muere (`SIGKILL`) o se congela sin cerrar conexiones (`docker pause`), o cae la réplica |
| **Artefacto** | `bololo_ratings_db`, y los que dependen de ella: `bololo_ratings`, `bololo_ratings_read` y el ranking del menú |
| **Entorno** | Operación normal, con 5 menús/s, 5 consultas/s por el gateway y 2 partidas terminadas/s |
| **Respuesta** | El ranking se sigue leyendo de la réplica sin intervención. Las partidas terminadas esperan en RabbitMQ. El operador promueve la réplica con un comando y las escrituras siguen ahí. El nodo viejo vuelve como réplica, nunca como segundo primario |
| **Medida** | Con el primario caído: **0 de 350** menús sin ranking (antes: 134) y **7 de 350** consultas fallidas por el gateway (antes: 136), todas en los primeros 3 s. Promover la réplica toma **5,4 s** desde que se da la orden. **140 de 140** partidas en el ranking: ninguna perdida ni contada dos veces |
| **Táctica** | §3.3 |
| **Patrón** | Replication Pattern (Warm Spare) |
| **Implementación** | `ratings-postgres-replica`, `ratings-read`, `ratings-db/entrypoint.sh` y `scripts/ratings-failover.sh`. Detalle en §5 |
| **Evidencia** | §7 |
| **Compromisos** | Dos contenedores más, promoción manual y una ventana de milisegundos sin replicar. Detalle en §8 y §9 |

## 3. El patrón aplicado a Bololó

### 3.1 Las piezas

| Pieza del patrón | En Bololó |
|---|---|
| **Elemento activo** | `ratings-postgres`, el primario. Recibe todas las escrituras |
| **Repuesto** | `ratings-postgres-replica`. Contenedor y volumen propios; aplica los cambios del primario apenas llegan |
| **Replicación** | En flujo y **asíncrona**: el primario envía su registro de cambios (WAL) y no espera la confirmación de la réplica |
| **Lectura** | `bololo_ratings_read` (`ratings-read`): el mismo código de `bololo_ratings` en modo lectura. Prefiere la réplica y usa el primario si ella falta |
| **Conmutación** | `scripts/ratings-failover.sh`, que ejecuta el operador |

```
                                         escribe
RabbitMQ ──► ratings-service ×2 ───────────────► ratings-postgres (primario)
                                                        │ WAL, asíncrono
frontend ──┐                              lee           ▼
           ├──► ratings-read ──────────────────► ratings-postgres-replica
Traefik ───┘
```

`ratings-service` también responde `/api/ratings/` y es el segundo intento de `frontend`, así que el menú tampoco depende de que `ratings-read` esté sano.

### 3.2 Por qué es Warm Spare

| Variante (diapositivas 3 a 5) | Criterio | ¿Es nuestro caso? |
|---|---|---|
| Hot Spare | Los dos procesan la misma entrada en paralelo y el repuesto entra al instante, sin perder estado | No. La réplica solo acepta escrituras cuando la promueven, y la copia es asíncrona |
| **Warm Spare** | El repuesto está encendido y casi al día, y entra tras una fase corta | **Sí.** Retraso de ~4 ms y 5,4 s para promover |
| Cold Spare | Está apagado hasta que hay una falla | No |

Dos aclaraciones:

- **La réplica no está ociosa.** En la definición de las diapositivas, el repuesto no atiende peticiones en operación normal. Aquí sí atiende **lecturas**, y por eso el ranking no se interrumpe. Para las escrituras es un repuesto tibio.
- **PostgreSQL llama *hot standby* a una réplica que acepta consultas.** Es el nombre de ese modo, no la variante Hot Spare del patrón.

### 3.3 Tácticas

| Categoría | Táctica | Dónde |
|---|---|---|
| Recuperarse: preparación y reparación | **Repuesto redundante** | La réplica. Es la táctica que las diapositivas asocian a este patrón |
| Recuperarse: preparación y reparación | Reintento | `frontend` intenta en `ratings-service` si `ratings-read` falla. Los mensajes que no se pudieron guardar vuelven a la cola |
| Recuperarse: preparación y reparación | Reconfiguración | Los servicios conocen los dos nodos y buscan solos el que les sirve, también después de una promoción |
| Recuperarse: reintroducción | Resincronización de estado | El nodo que quedó atrás se copia del nuevo primario antes de volver |
| Detectar fallas | Monitor | `/healthz` comprueba la base. Docker, Traefik y Consul lo consultan |
| Prevenir fallas | Retirar del servicio | Traefik deja de enviar consultas a las instancias sin base. El script apaga el primario viejo antes de promover |

### 3.4 Qué pasa en cada falla

| Falla | Lecturas | Escrituras |
|---|---|---|
| Cae el primario | Siguen en la réplica | Esperan en RabbitMQ hasta que vuelva o se promueva la réplica |
| El primario se congela | Siguen en la réplica | Igual. El script lo apaga antes de promover, por si despierta |
| Cae la réplica | Pasan solas al primario y vuelven a la réplica en 10 s o menos tras recuperarse | Sin cambios |
| Cae `ratings-read` | `frontend` y Traefik usan `ratings-service` | Sin cambios |
| Vuelve el primario viejo, después de una promoción | Sin cambios | Ve que el otro nodo fue promovido, se copia de él y arranca como réplica |

La caída de `ratings-read` está cubierta por una prueba unitaria del orden de los intentos, pero no se midió con tráfico. Las demás filas se midieron (§7).

## 4. Opciones evaluadas y decisión

| Opción | A favor | En contra | Decisión |
|---|---|---|---|
| **A. Réplica en flujo, asíncrona, con promoción manual** | Viene con PostgreSQL, sin componentes nuevos. Las escrituras no se frenan | La promoción la decide una persona | **Elegida** |
| B. Réplica síncrona | No se pierde nada confirmado | Con dos nodos, si cae la réplica se detienen las escrituras: cambia una falla por otra | Descartada |
| C. Promoción automática (Patroni o repmgr) | Sin intervención | Para decidir sin crear dos primarios necesita un consenso aparte, con 3 nodos más | Descartada para el prototipo |
| D. Cold Spare: copias periódicas | Un contenedor menos | Se pierde lo escrito desde la última copia, y restaurar toma más | Descartada |
| E. Replicar `bololo_lobby_db` o `bololo_auth_db` | También son puntos únicos de falla | Sus escrituras son parte de la petición del jugador: una réplica de lectura no las mantiene vivas. En Ratings ya esperan en RabbitMQ | Trabajo futuro |

**Por qué la promoción manual es aceptable aquí.** Mientras el operador decide, el jugador sigue viendo el ranking y ninguna partida se pierde. Solo se retrasa la actualización de los puntos.

## 5. Implementación

| Archivo | Cambio |
|---|---|
| `docker-compose.yml` | Servicios `ratings-postgres-replica` y `ratings-read`, volumen `ratings-pg-replica-data` y tres secretos. `ratings-service` conoce los dos nodos |
| `ratings-db/entrypoint.sh` | El mismo arranque para los dos nodos: copia inicial, usuarios y regreso del nodo viejo como réplica |
| `ratings-db/pg_hba.conf` | `bololo_replicator` solo puede replicar. Las demás conexiones exigen contraseña y vienen de la misma red |
| `ratings-service/app/config.py` | `RATINGS_MODE=read`, contraseña por archivo y varios nodos en `POSTGRES_HOST`. Escribir exige el primario; leer prefiere la réplica |
| `ratings-service/app/db.py`, `main.py` | En modo lectura no crea tablas ni consume de RabbitMQ, y renueva sus conexiones cada 10 s para volver a la réplica. `/healthz` dice qué nodo atiende (`node`) |
| `presentation-ssr/src/views.js` | El menú lee de `ratings-read`; el segundo intento va a `ratings-service` |
| `registry/entrypoint.sh`, `bootstrap/init.sh` | Token de `ratings-read` y contraseñas en `secrets/ratings-db/` |
| `scripts/ratings-failover.sh` | Promoción. Sirve en los dos sentidos |
| `scripts/e2e.sh` | Sección nueva con 11 comprobaciones |
| `scripts/p4-rep-probe.py`, `scripts/p4-rep-evidence.sh` | Sonda y generador de la evidencia |

**Cómo se evitan dos primarios.** El script apaga el nodo viejo antes de promover; si no lo logra, se detiene. Al promover, PostgreSQL abre una línea de tiempo nueva, con número mayor. Cada nodo compara la suya con la del otro al arrancar, y el que quedó atrás se copia de nuevo.

**Volúmenes existentes.** No hay que borrar `ratings-pg-data`: los usuarios nuevos se crean al arrancar y la réplica se copia del primario.

## 6. Qué cambia en la arquitectura

| Vista | Cambio |
|---|---|
| **C&C** | Ya muestra `bololo_ratings_read` y la réplica. Revisar que estén: (1) la replicación primario → réplica de `bololo_ratings_db`; (2) `bololo_gat → bololo_ratings_read` (HTTP); (3) `bololo_ratings_read → bololo_registry` (HTTP, registro) y el chequeo de salud de vuelta; (4) `bololo_web_ssr → bololo_ratings`, como segundo intento |
| **Despliegue** | Contenedores `ratings-read` (redes `services` y `ratings-data`) y `ratings-postgres-replica` (solo `ratings-data`), y el volumen `ratings-pg-replica-data`. 23 contenedores y 11 secretos. Dibujado en [`deployment-view.drawio`](../deployment-view.drawio) |
| **Capas** | `bololo_ratings_read` comparte la caja de `bololo_ratings`, porque es el mismo código. `bololo_ratings_db` pasa a primaria y réplica. Dibujado en [`layered-view.drawio`](../layered-view.drawio) |
| **Descomposición** | Sin cambios: no hay funcionalidad nueva |

## 7. Evidencia: antes y después

Generada el 13 de diciembre de 2026 con `scripts/p4-rep-evidence.sh`. El entorno era reducido; ver [el README de la evidencia](evidencia/rep/README.md).

### 7.1 Cae el primario (`02-cae-el-primario.txt`)

Son 70 s de tráfico. El primario muere a los ~12 s.

| Medida | Antes | Después |
|---|---|---|
| Menús sin ranking | **134 de 350** | **0 de 350** |
| Consultas fallidas por el gateway | **136 de 350** | **7 de 350** (1 en otra corrida) |
| Cuánto dura la falla para quien consulta | Hasta que el nodo vuelve (27 s en la prueba) | 3 s |
| Partidas en el ranking al final | 140 de 140 | 140 de 140 |
| Cómo se recuperan las escrituras | Esperar al mismo nodo | Promover la réplica: 5,4 s |

Las 7 fallas son consultas que Traefik todavía enviaba a `ratings-service`, que se quedó sin primario. Traefik revisa la salud cada 2 s y deja de usarlo.

### 7.2 El nodo viejo vuelve (`03-vuelta-del-nodo.txt`)

| Medida | Resultado |
|---|---|
| Tiempo hasta replicar del nuevo primario y estar al día | 2,9 s |
| Papel con el que vuelve | Réplica |
| ¿Los dos nodos tienen los mismos datos? | Sí: 165 partidas, 290 cambios y la misma huella del ranking |
| Devolver los papeles con tráfico (conmutación planeada) | 13,1 s con todo y regreso del otro nodo. 0 de 200 menús sin ranking, 4 de 200 consultas fallidas y 80 de 80 partidas |

### 7.3 Otras fallas

| Falla | Menús sin ranking | Consultas fallidas | Partidas en el ranking |
|---|---|---|---|
| Cae la réplica 20 s (`04`) | 0 de 250 | 0 de 250 | 100 de 100 |
| El primario se congela (`06`) | 0 de 350 | 18 de 350 (14 en otra corrida) | 140 de 140 |

Congelar es peor que matar: la conexión queda abierta y no contesta, así que cada consulta afectada espera los 5 s de la sonda antes de fallar. Todas caen en los primeros 6 s, hasta que Traefik retira a `ratings-service`.

### 7.4 Retraso de la réplica (`01-topologia.txt`)

Mediana de **3,7 ms** y máximo de 7,4 ms en 20 escrituras, sin otra carga. La réplica tenía 0 bytes por aplicar.

### 7.5 Pruebas automáticas

| Qué | Resultado |
|---|---|
| Pruebas unitarias | Ratings 40 correctas y 1 omitida; frontend 20 correctas |
| Sección nueva de `e2e.sh` | 11 de 11, en el entorno reducido |
| `e2e.sh` completo, con el stack entero | **Pendiente** en esta rama: necesita un equipo con más RAM |

### 7.6 Seguridad del Prototipo 3 (`05-seguridad.txt`)

| Escenario | Cómo se mantiene |
|---|---|
| 3 · Network Segmentation | Los dos nodos están solo en `ratings-data`, sin puertos publicados. `ratings-read` no está en la red del broker |
| Mínimo privilegio | `ratings-read` usa un usuario que solo puede leer: no escribe en la réplica ni en el primario. El usuario de replicación no puede abrir la base |
| Manejo de secretos | Las contraseñas nuevas son Docker secrets. No aparecen en variables de entorno ni en los logs, y cada contenedor recibe solo las suyas |

La replicación viaja sin cifrar, como el resto del tráfico interno desde el Prototipo 3.

## 8. Compromisos

| Se gana | Cuesta |
|---|---|
| El ranking sigue disponible sin el primario | **Dos contenedores más** y el doble de disco para los datos de Ratings |
| Una segunda copia de los datos, en otro volumen | **No es un respaldo**: un borrado por error también se replica |
| Las lecturas no compiten con las escrituras | El ranking puede verse **unos milisegundos atrasado** |
| Escribir no espera a la réplica | Una **ventana sin replicar** si el primario muere y se promueve la réplica (§9) |
| Sin riesgo de que un automatismo cree dos primarios | **Alguien debe promover** |

## 9. Riesgos residuales y trabajo futuro

1. **Se puede perder una partida recién guardada.** `ratings-service` confirma el mensaje cuando el primario guarda, sin esperar a la réplica. Si el primario muere en esos milisegundos y se promueve la réplica, esa partida no entra al ranking. No ocurrió en ninguna corrida, pero es posible.
2. **La promoción es manual.** Sin operador, el ranking se lee pero no se actualiza.
3. **Los dos nodos corren en el mismo host.** Si cae el host, caen los dos. En producción irían en máquinas distintas.
4. **`ratings-read` es una sola instancia.** Si cae, las lecturas usan `ratings-service`. No guarda estado, así que se puede escalar.
5. **`auth-postgres`, `postgres` y `redis` siguen sin réplica.** Los nodos de `ratings-db/` sirven de base para los dos primeros.

## 10. Cómo usarlo (equipo)

```bash
docker compose run --rm --build init         # solo la primera vez: genera las contraseñas y el token
docker compose up -d --build --wait
docker compose exec ratings-read python -c "import urllib.request as u; print(u.urlopen('http://127.0.0.1:8000/healthz').read().decode())"
./scripts/ratings-failover.sh                # promueve la réplica; otra vez, devuelve los papeles
./scripts/p4-rep-evidence.sh despues         # regenera la evidencia (~5 min)
```

- **`"node":"standby"`** en el tercer comando indica que se lee de la réplica; `"primary"`, que se lee del primario.
- **Después de una promoción los papeles quedan invertidos**: `ratings-postgres-replica` es el primario. Todo funciona igual, y el script los devuelve.
- **`docker compose down -v` borra los dos volúmenes.**

## 11. Guion de la demo (3 a 4 minutos)

1. **El problema (30 s).** `antes/02`: con la base caída, 134 de 350 menús salen sin ranking.
2. **La réplica (30 s).** Consultar `/healthz` de `ratings-read`: `"node":"standby"`.
3. **Cae el primario (75 s).** `docker compose kill ratings-postgres`. Recargar el menú: el ranking sigue.
4. **Promoción (60 s).** `./scripts/ratings-failover.sh`. Termina cuando el nodo viejo ya volvió como réplica.
5. **Volver al estado inicial (15 s).** Otra vez `./scripts/ratings-failover.sh`.

**Pregunta probable: ¿por qué no es Hot Spare?** Porque la réplica no recibe las escrituras en paralelo y alguien debe promoverla (§3.2).

## 12. Referencias

- Diapositivas del curso, *Architectural Patterns for Availability*: Replication Pattern, Hot, Warm y Cold Spare (táctica *Redundant Spare*).
- Bass, Clements y Kazman, *Software Architecture in Practice*, 4.ª ed., §4.2: *redundant spare*, *state resynchronization*.
- PostgreSQL 16: [Log-Shipping Standby Servers](https://www.postgresql.org/docs/16/warm-standby.html), [Hot Standby](https://www.postgresql.org/docs/16/hot-standby.html), [Failover](https://www.postgresql.org/docs/16/warm-standby-failover.html).
