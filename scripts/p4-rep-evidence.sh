#!/usr/bin/env bash
# Regenera la evidencia del escenario de replicación (Prototipo 4) en docs/p4/evidencia/rep/<fase>/.
# Cada archivo muestra el comando exacto ($ ...) y su salida. Escenario: docs/p4/replication.md.
#
# Uso: ./scripts/p4-rep-evidence.sh antes|despues [secciones]
#   antes    stack de main (5fd8b4a), con un solo nodo de bololo_ratings_db
#   despues  stack de feature/p4-ratings-replication, con ratings-postgres como primario
#
#   01  nodos, papeles y retraso de la réplica
#   02  cae el primario (SIGKILL) con menús, consultas por el gateway y partidas terminadas en curso
#   03  (despues) el nodo viejo vuelve como réplica, y conmutación de vuelta al nodo original
#   04  (despues) cae la réplica
#   05  (despues) seguridad: quién puede escribir, replicar y conectarse
#   06  (despues) el primario se congela (docker pause) en lugar de morir
#
# Solo toca los contenedores del proyecto de Compose activo y borra las cuentas de prueba al terminar.
set -uo pipefail
export MSYS_NO_PATHCONV=1
export LC_ALL=C.UTF-8
cd "${ROOT:-$(dirname "${BASH_SOURCE[0]}")/..}" || exit 1

PHASE="${1:-}"
if [[ "$PHASE" != "antes" && "$PHASE" != "despues" ]]; then
  echo "uso: $0 antes|despues [secciones]" >&2
  exit 2
fi
SECTIONS="${2:-01 02 03 04 05 06}"
want() { [[ " $SECTIONS " == *" $1 "* ]]; }
D="docs/p4/evidencia/rep/$PHASE"
mkdir -p "$D"
P=ratings-postgres
R=ratings-postgres-replica
NODES=("$P")
[[ "$PHASE" == "despues" ]] && NODES+=("$R")

note() { printf '# [%s] %s\n' "$(date -u '+%H:%M:%S')" "$1"; }
run() {
  printf '$ %s\n' "$1"
  bash -c "$1" 2>&1 </dev/null | tr -d '\r'
  printf '\n'
}
sql() { docker compose exec -T "$1" sh -c 'psql -XAt -F " | " -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "$1"' sh "$2" 2>&1 </dev/null | tr -d '\r'; }
run_sql() { printf '%s=> %s\n%s\n\n' "$1" "$2" "$(sql "$1" "$2")"; }
probe() { docker compose exec -T ratings-service python - "$@" <scripts/p4-rep-probe.py 2>&1 | tr -d '\r'; }
roles() {
  local node
  for node in "${NODES[@]}"; do
    case "$(sql "$node" 'SELECT pg_is_in_recovery()')" in
      f) echo "  $node: primario" ;;
      t) echo "  $node: réplica (hot standby)" ;;
      *) echo "  $node: no responde" ;;
    esac
  done
}
reader_node() { docker compose exec -T ratings-read python -c 'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8000/healthz", timeout=5).read().decode())' 2>&1 | tail -1; }
# caught_up <primario> <réplica>: la réplica ya acepta consultas y aplicó todo lo que tiene el primario.
caught_up() {
  [[ "$(sql "$2" 'SELECT pg_is_in_recovery()')" == t ]] &&
    [[ "$(sql "$1" "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND replay_lsn = pg_current_wal_lsn()")" == 1 ]]
}
streaming() { [[ "$(sql "$1" "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'")" == 1 ]]; }
wait_for() {
  local limit=$1 begin
  shift
  begin=$(date +%s%N)
  until "$@"; do
    (( ($(date +%s%N) - begin) / 1000000000 >= limit )) && { echo "  no ocurrió en ${limit} s"; return 1; }
    sleep 0.3
  done
  awk -v ns="$(($(date +%s%N) - begin))" 'BEGIN { printf "  %.1f s\n", ns / 1e9 }'
}
cleanup() {
  local node
  for node in "${NODES[@]}"; do
    [[ "$(sql "$node" 'SELECT pg_is_in_recovery()')" == f ]] || continue
    sql "$node" "DELETE FROM rating_changes WHERE account_id LIKE 'sonda-%'; DELETE FROM processed_games WHERE game_id LIKE 'sonda-%'; DELETE FROM ratings WHERE account_id LIKE 'sonda-%'" >/dev/null
  done
}
trap cleanup EXIT
probe --segundos 5 --partidas-por-segundo 1 >/dev/null

if want 01; then
{
  note "Nodos de bololo_ratings_db"
  run "docker compose ps --format '{{.Service}} {{.Status}}' ${NODES[*]}"
  roles
  echo
  if [[ "$PHASE" == "despues" ]]; then
    note "El primario ve a la réplica conectada y al día"
    run_sql "$P" "SELECT application_name, state, sync_state, pg_wal_lsn_diff(sent_lsn, replay_lsn) AS bytes_por_aplicar FROM pg_stat_replication"
    note "Retraso: se escribe en el primario y se pregunta en la réplica hasta verlo (20 veces)"
    docker compose exec -T ratings-service python - <<'PY' 2>&1 | tr -d '\r'
import asyncio, time
import asyncpg
from app.config import Settings

async def main():
    url = Settings.from_env().database_url
    write = await asyncpg.connect(url)
    read = await asyncpg.connect(url.replace("=primary", "=standby"))
    times = []
    for i in range(20):
        await write.execute("INSERT INTO processed_games VALUES ($1, 'CLASSIC', false, now())", f"sonda-lag-{i}-{time.time()}")
        done = time.perf_counter()
        target = await write.fetchval("SELECT pg_current_wal_lsn()::text")
        while not await read.fetchval("SELECT pg_last_wal_replay_lsn() >= $1::text::pg_lsn", target):
            pass
        times.append((time.perf_counter() - done) * 1000)
    times.sort()
    print(f"  mediana {times[10]:.1f} ms, máximo {times[-1]:.1f} ms (incluye las dos consultas)")

asyncio.run(main())
PY
    echo
    note "bololo_ratings_read atiende desde la réplica"
    reader_node
  fi
} >"$D/01-topologia.txt"
echo "01 listo"
fi

if want 02; then
{
  total=70
  note "Durante $total s: 5 menús/s, 5 consultas/s por el gateway y 2 partidas terminadas/s."
  note "A los 10 s cae el primario"
  echo '$ docker compose exec -T ratings-service python - --segundos '"$total"' < scripts/p4-rep-probe.py'
  out=$(mktemp)
  probe --segundos "$total" >"$out" &
  pid=$!
  sleep 12
  run "docker compose kill -s SIGKILL $P 2>/dev/null; docker compose ps -a --format '{{.Service}} {{.Status}}' $P"
  sleep 25
  if [[ "$PHASE" == "antes" ]]; then
    note "No hay otro nodo: solo queda esperar a que el mismo vuelva"
    run "docker compose start $P 2>/dev/null; docker compose ps --format '{{.Service}} {{.Status}}' $P"
  else
    note "Sin primario, las lecturas siguen en la réplica"
    reader_node
    echo
    note "El operador promueve la réplica"
    run "time ./scripts/ratings-failover.sh --sin-reincorporar"
    roles
    echo
  fi
  wait "$pid"
  note "Resultado por segundo y resumen"
  cat "$out"
  rm -f "$out"
} >"$D/02-cae-el-primario.txt"
echo "02 listo"
fi

[[ "$PHASE" == "antes" ]] && exit 0

if want 03; then
{
  note "El primario viejo vuelve a encenderse. No puede quedar como segundo primario"
  since=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  run "docker compose start $P 2>/dev/null"
  note "Tiempo hasta que replica del nuevo primario, está al día y acepta consultas"
  wait_for 60 caught_up "$R" "$P"
  run "docker compose logs --no-log-prefix --since $since $P | grep 'ratings-db:'"
  roles
  echo
  note "Los dos nodos tienen los mismos datos"
  q="SELECT count(*) AS partidas, (SELECT count(*) FROM rating_changes) AS cambios, (SELECT md5(string_agg(r::text, ',' ORDER BY account_id, mode)) FROM ratings r) AS ranking FROM processed_games"
  run_sql "$P" "$q"
  run_sql "$R" "$q"
  note "Conmutación planeada, para devolver el papel de primario al nodo original, con tráfico"
  out=$(mktemp)
  probe --segundos 40 >"$out" &
  pid=$!
  sleep 12
  run "time ./scripts/ratings-failover.sh"
  roles
  echo
  wait "$pid"
  note "Resultado por segundo y resumen"
  cat "$out"
  rm -f "$out"
} >"$D/03-vuelta-del-nodo.txt"
echo "03 listo"
fi

if want 04; then
{
  note "Durante 50 s, el mismo tráfico. A los 10 s cae la réplica y vuelve 20 s después"
  out=$(mktemp)
  probe --segundos 50 >"$out" &
  pid=$!
  sleep 12
  run "docker compose kill -s SIGKILL $R 2>/dev/null; docker compose ps -a --format '{{.Service}} {{.Status}}' $R"
  sleep 5
  note "bololo_ratings_read pasa solo al primario"
  reader_node
  echo
  sleep 15
  run "docker compose start $R 2>/dev/null"
  note "Tiempo hasta que vuelve a replicar, con lo que se perdió mientras estaba caída"
  wait_for 60 streaming "$P"
  echo
  wait "$pid"
  note "bololo_ratings_read ya volvió sola a la réplica"
  reader_node
  echo
  note "Resultado por segundo y resumen"
  cat "$out"
  rm -f "$out"
} >"$D/04-cae-la-replica.txt"
echo "04 listo"
fi

if want 05; then
{
  as_reader='import asyncio, asyncpg, sys
from app.config import Settings
async def main():
    conn = await asyncpg.connect(Settings.from_env().database_url.replace("=prefer-standby", "=" + sys.argv[1]))
    print(await conn.fetchval(sys.argv[2]))
try:
    asyncio.run(main())
except Exception as exc:
    print(type(exc).__name__ + ":", exc)'
  reader() { printf '# ratings-read (%s)=> %s\n' "$1" "$2"; docker compose exec -T ratings-read python -c "$as_reader" "$1" "$2" 2>&1 </dev/null | tr -d '\r'; echo; }
  note "ratings-read usa bololo_ratings_reader: puede leer"
  reader standby "SELECT current_user || ' lee ' || count(*) || ' partidas' FROM processed_games"
  note "No puede escribir: ni en la réplica, ni en el primario"
  reader standby "UPDATE ratings SET rating = 9999"
  reader primary "UPDATE ratings SET rating = 9999"
  note "La réplica rechaza escrituras incluso del dueño de la base"
  run_sql "$R" "DELETE FROM ratings"
  note "bololo_replicator solo replica: con su contraseña no puede abrir la base ni consultar tablas"
  run "docker compose exec -T $R sh -c 'PGPASSWORD=\$(cat /run/secrets/ratings_replication) psql -h $P -U bololo_replicator -d \"\$POSTGRES_DB\" -c \"SELECT * FROM ratings\"'"
  note "Sin la contraseña no se puede replicar"
  run "docker compose exec -T $R sh -c 'PGPASSWORD=otra psql \"host=$P user=bololo_replicator replication=true\" -c IDENTIFY_SYSTEM'"
  note "Los nodos solo están en ratings-data y no publican puertos"
  for node in "${NODES[@]}"; do
    run "docker inspect -f '{{range \$k, \$v := .NetworkSettings.Networks}}{{\$k}} {{end}}puertos={{.HostConfig.PortBindings}}' \$(docker compose ps -q $node)"
  done
  note "ratings-read no está en la red del broker y recibe solo sus secretos"
  run "docker inspect -f '{{range \$k, \$v := .NetworkSettings.Networks}}{{\$k}} {{end}}' \$(docker compose ps -q ratings-read)"
  run "docker compose exec -T ratings-read ls /run/secrets"
  note "Las contraseñas nuevas no están en variables de entorno ni en los logs"
  run "docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' \$(docker compose ps -q ${NODES[*]} ratings-read) | grep -c -F -f secrets/ratings-db/replication.password -f secrets/ratings-db/reader.password"
  run "docker compose logs ${NODES[*]} ratings-read | grep -c -F -f secrets/ratings-db/replication.password -f secrets/ratings-db/reader.password"
} >"$D/05-seguridad.txt"
echo "05 listo"
fi

if want 06; then
{
  note "Durante 70 s, el mismo tráfico. A los 10 s se congela el primario: no cierra conexiones ni contesta"
  out=$(mktemp)
  probe --segundos 70 >"$out" &
  pid=$!
  sleep 12
  run "docker pause \$(docker compose ps -q $P) >/dev/null && docker compose ps --format '{{.Service}} {{.Status}}' $P"
  sleep 15
  note "El operador promueve la réplica. El primario congelado se apaga antes: si despertara, habría dos"
  run "time ./scripts/ratings-failover.sh"
  roles
  echo
  wait "$pid"
  note "Resultado por segundo y resumen"
  cat "$out"
  rm -f "$out"
  note "De vuelta al nodo original"
  run "./scripts/ratings-failover.sh"
} >"$D/06-primario-congelado.txt"
echo "06 listo"
fi
