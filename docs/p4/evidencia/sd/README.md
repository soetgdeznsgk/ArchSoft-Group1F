# Evidencia · Escenario de confiabilidad 2 (Service Discovery)

Salidas de comandos del 12 de diciembre de 2026. Cada archivo muestra el comando (`$ ...`) y su salida. El análisis está en [`../../service-discovery.md` §7](../../service-discovery.md#7-evidencia-antes-y-después).

| Carpeta | Stack | Cómo se regenera |
|---|---|---|
| [`antes/`](antes/) | `main` @ `b927f49` con Ratings escalado a mano (`--scale ratings-service=2`) | `./scripts/p4-sd-evidence.sh antes` (genera 01, 02 y 02b) |
| [`despues/`](despues/) | `feature/p4-service-discovery` | `./scripts/p4-sd-evidence.sh despues` |

**Entorno reducido.** Ubuntu con Docker Desktop (motor 29.7.2, 4 CPU y 1,4 GB de RAM para la VM). No alcanzaba para el stack completo, así que las dos fases corrieron en un proyecto aparte, `bololo-sdtest`, con solo los servicios que participan: un RabbitMQ en lugar del clúster de 3, 2 réplicas del Lobby en lugar de 3, y sin proxy, Traefik, Auth, Game Logic ni bots. Los menús se piden directo a `frontend`. Los tiempos dependen de este equipo; conviene regenerarla con el stack completo.

| Archivo | Qué muestra |
|---|---|
| `01-nombres.txt` | Qué responde cada nombre lógico: el DNS de Docker y, en `despues`, el registro y las réplicas que ve `lobby-lb` (`lobbyN` vienen del registro, `respaldoN` del DNS de Docker) |
| `02-replica-congelada.txt` | Una réplica de Ratings congelada 2 min, con un menú cada 5 s |
| `02b-trafico-continuo.txt` | Lo mismo durante 30 s con cinco menús por segundo. Se congela la réplica que `frontend` tiene conectada, el peor caso |
| `03-escalar-en-caliente.txt` (despues) | De 2 a 4 réplicas del Lobby y de vuelta a 2 |
| `04-caida-del-registro.txt` (despues) | El registro cae con `SIGKILL` 45 s y vuelve vacío, con peticiones al menú y al Lobby |
| `05-seguridad.txt` (despues) | Quién puede leer y registrar, red, puertos y endurecimiento |

La sonda descarta los primeros 10 s: las primeras consultas de un stack recién levantado superan los 800 ms que espera `frontend`, con o sin fallas.
