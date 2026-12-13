#!/usr/bin/env bash
# Promueve la réplica de bololo_ratings_db cuando el primario cae (docs/p4/replication.md).
#
# Uso: ./scripts/ratings-failover.sh [--sin-reincorporar]
#   1. averigua qué nodo es la réplica
#   2. apaga el otro, para que no haya dos primarios (si responde, antes entrega lo que falte por replicar)
#   3. promueve la réplica: ratings-service la encuentra solo y procesa lo que esperaba en RabbitMQ
#   4. vuelve a encender el nodo viejo, que se copia del nuevo y queda como réplica
#
# Sirve en los dos sentidos: correrlo otra vez devuelve el papel de primario al nodo original.
set -uo pipefail
cd "${ROOT:-$(dirname "${BASH_SOURCE[0]}")/..}" || exit 1
REJOIN=true
[[ "${1:-}" == "--sin-reincorporar" ]] && REJOIN=false

NODES=(ratings-postgres ratings-postgres-replica)
sql() {
  timeout 15 docker compose exec -T "$1" sh -c 'psql -XAt -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "$1"' sh "$2" 2>/dev/null | tr -d '\r'
}

standby="" old=""
for node in "${NODES[@]}"; do
  if [[ "$(sql "$node" 'SELECT pg_is_in_recovery()')" == t ]]; then standby=$node; else old=$node; fi
done
if [[ -z $standby || -z $old ]]; then
  echo "ERROR: hace falta exactamente una réplica en marcha para promover (docker compose ps ${NODES[*]})" >&2
  exit 1
fi
echo "Réplica: $standby. Primario que se reemplaza: $old"

docker compose stop -t 10 "$old" >/dev/null 2>&1
if [[ -n "$(docker compose ps -q --status running --status paused "$old")" ]]; then
  echo "ERROR: $old sigue en marcha; no se promueve para no tener dos primarios" >&2
  exit 1
fi
echo "$old apagado"

if [[ "$(sql "$standby" 'SELECT pg_promote(true, 10)')" != t ]]; then
  echo "ERROR: $standby no se pudo promover (docker compose logs $standby)" >&2
  exit 1
fi
sql "$standby" CHECKPOINT >/dev/null
echo "$standby es el primario"

$REJOIN || exit 0
docker compose start "$old" >/dev/null 2>&1
for _ in $(seq 1 60); do
  if [[ "$(sql "$standby" "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'")" == 1 &&
        "$(sql "$old" 'SELECT pg_is_in_recovery()')" == t ]]; then
    echo "$old volvió como réplica de $standby"
    exit 0
  fi
  sleep 1
done
echo "AVISO: $old todavía no replica (docker compose logs $old)" >&2
exit 1
