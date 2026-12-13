# Evidencia · Escenario de confiabilidad 1 (Replication Pattern)

Salidas de comandos del 13 de diciembre de 2026. Cada archivo muestra el comando (`$ ...`) y su salida. Las horas están en UTC. El análisis está en [`../../replication.md` §7](../../replication.md#7-evidencia-antes-y-después).

| Carpeta | Stack | Cómo se regenera |
|---|---|---|
| [`antes/`](antes/) | `main` @ `5fd8b4a`, con un solo nodo de `bololo_ratings_db` | `./scripts/p4-rep-evidence.sh antes` (genera 01 y 02) |
| [`despues/`](despues/) | `feature/p4-ratings-replication` | `./scripts/p4-rep-evidence.sh despues` (~5 min) |

**Entorno reducido.** Ubuntu con Docker Desktop y 1,4 GB de RAM para la VM. No alcanzaba para el stack completo, así que las dos fases corrieron en un proyecto aparte, `bololo-reptest`, con solo los servicios que participan: un RabbitMQ en lugar del clúster de 3 y sin proxy, Auth, Lobby, Game Logic ni bots. Los menús se piden directo a `frontend` y las consultas a `/api/ratings/`, a Traefik. Los tiempos dependen de este equipo; conviene regenerarla con el stack completo.

| Archivo | Qué muestra |
|---|---|
| `01-topologia.txt` | Papel de cada nodo y, en `despues`, el retraso de la réplica |
| `02-cae-el-primario.txt` | El primario cae con `SIGKILL` con tráfico en curso. `antes` espera a que vuelva; `despues` promueve la réplica |
| `03-vuelta-del-nodo.txt` (despues) | El primario viejo vuelve como réplica, los datos se comparan y los papeles se devuelven con tráfico |
| `04-cae-la-replica.txt` (despues) | La réplica cae 20 s y vuelve |
| `05-seguridad.txt` (despues) | Quién puede leer, escribir y replicar; redes, puertos y contraseñas |
| `06-primario-congelado.txt` (despues) | El primario se congela (`docker pause`): no cierra conexiones ni contesta |

**La sonda** (`scripts/p4-rep-probe.py`) pide 5 menús y 5 consultas de ranking por segundo, y publica 2 partidas terminadas por segundo en RabbitMQ. Al final compara las partidas publicadas con las que cuenta el ranking.
