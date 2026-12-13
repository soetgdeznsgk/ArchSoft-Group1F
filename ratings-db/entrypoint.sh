#!/bin/bash
# Arranque de los dos nodos de bololo_ratings_db (Replication Pattern, docs/p4/replication.md).
#
# El mismo script corre en ratings-postgres y ratings-postgres-replica. INITIAL_ROLE solo decide quién
# crea la base la primera vez; después manda lo que haya en el volumen:
#   standby.signal             el nodo es réplica y sigue al otro (PEER)
#   sin standby.signal         el nodo es primario
#   el otro fue promovido      su línea de tiempo es mayor: este nodo quedó atrás, se vuelve a copiar
#                              del otro y arranca como réplica, nunca como segundo primario
set -euo pipefail

: "${PGDATA:?}" "${PEER:?}" "${INITIAL_ROLE:?}"
SECRETS=/run/secrets
PASSFILE=/tmp/replicator.pgpass

log() { echo "ratings-db: $*"; }

for name in ratings_replication ratings_reader; do
  if [ ! -s "$SECRETS/$name" ]; then
    log "ERROR: falta el secreto $SECRETS/$name (lo genera el servicio init)" >&2
    exit 1
  fi
done

(umask 077 && printf '*:*:*:bololo_replicator:%s\n' "$(cat "$SECRETS/ratings_replication")" >"$PASSFILE")
chown postgres "$PASSFILE"
mkdir -p "$PGDATA"
chown postgres "$PGDATA"
chmod 700 "$PGDATA"

PEER_CONN="host=$PEER port=5432 user=bololo_replicator passfile=$PASSFILE connect_timeout=3"

# Consulta por el protocolo de replicación: es lo único que puede hacer bololo_replicator.
ask_peer() { gosu postgres psql -XAt "$PEER_CONN replication=true" -c "$1" 2>/dev/null || true; }

# La copia anterior solo se borra cuando la nueva está completa.
clone_peer() {
  rm -rf "$PGDATA/.clone"
  gosu postgres pg_basebackup -d "$PEER_CONN" -D "$PGDATA/.clone" -X stream -c fast || return 1
  find "$PGDATA" -mindepth 1 -maxdepth 1 ! -name .clone -exec rm -rf {} +
  find "$PGDATA/.clone" -mindepth 1 -maxdepth 1 -exec mv -t "$PGDATA" {} +
  rmdir "$PGDATA/.clone"
  gosu postgres touch "$PGDATA/standby.signal"
}

clone_until_ready() {
  until clone_peer; do
    log "$PEER todavía no responde; reintento en 2 s"
    sleep 2
  done
  log "copia de $PEER completa: este nodo arranca como réplica"
}

peer_in_recovery="$(ask_peer 'SHOW in_hot_standby')"

if [ ! -s "$PGDATA/PG_VERSION" ]; then
  if [ "$INITIAL_ROLE" = standby ] || [ "$peer_in_recovery" = off ]; then
    clone_until_ready
  elif [ "$peer_in_recovery" = on ]; then
    log "ERROR: este volumen está vacío, pero $PEER tiene una réplica con datos." >&2
    log "Promuévela con ./scripts/ratings-failover.sh en lugar de crear una base nueva." >&2
    sleep 5
    exit 1
  fi
elif [ ! -f "$PGDATA/standby.signal" ] && [ "$peer_in_recovery" = off ]; then
  own="$(gosu postgres pg_controldata "$PGDATA" | awk -F: '/Latest checkpoint.s TimeLineID/ {print $2 + 0}')"
  other="$(ask_peer 'IDENTIFY_SYSTEM' | cut -d'|' -f2)"
  if [ "${other:-0}" -gt "$own" ]; then
    log "$PEER fue promovido (línea de tiempo $other, la de este nodo es $own)"
    clone_until_ready
  fi
fi

# Usuarios de replicación y de solo lectura. Se revisan en cada arranque del primario, así que también
# llegan a los volúmenes creados antes de este cambio. TCP: el servidor temporal de initdb no escucha ahí.
ensure_roles() {
  local sql=(gosu postgres psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB")
  until "${sql[@]}" -c 'SELECT 1' >/dev/null 2>&1; do sleep 0.5; done
  [ "$("${sql[@]}" -At -c 'SELECT pg_is_in_recovery()')" = f ] || return 0
  # Las contraseñas entran por la entrada estándar: no quedan en la lista de procesos.
  "${sql[@]}" <<SQL
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'bololo_replicator') THEN
    CREATE ROLE bololo_replicator LOGIN REPLICATION;
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'bololo_ratings_reader') THEN
    CREATE ROLE bololo_ratings_reader LOGIN;
  END IF;
END
\$\$;
ALTER ROLE bololo_replicator PASSWORD '$(cat "$SECRETS/ratings_replication")';
ALTER ROLE bololo_ratings_reader PASSWORD '$(cat "$SECRETS/ratings_reader")';
GRANT USAGE ON SCHEMA public TO bololo_ratings_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO bololo_ratings_reader;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO bololo_ratings_reader;
SQL
  log "usuarios de replicación y de lectura listos"
}
ensure_roles &

# wal_keep_size: cuánto puede quedarse atrás la réplica sin tener que copiarse de nuevo.
exec docker-entrypoint.sh postgres \
  -c hba_file=/etc/bololo/pg_hba.conf \
  -c wal_level=replica \
  -c hot_standby=on \
  -c wal_keep_size=256MB \
  -c wal_sender_timeout=10s \
  -c wal_receiver_timeout=10s \
  -c wal_retrieve_retry_interval=1s \
  -c "primary_conninfo=$PEER_CONN application_name=$(hostname)"
