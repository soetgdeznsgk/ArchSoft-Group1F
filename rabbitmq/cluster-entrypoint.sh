#!/bin/sh
# Arranque de un nodo del clúster bololo_mq (rabbitmq-1, rabbitmq-2 o rabbitmq-3).
# docker-compose.yml lo usa como entrypoint de los tres nodos; corre como root dentro del
# contenedor y al final cede el proceso al entrypoint oficial de la imagen, que baja a
# usuario rabbitmq. Diseño y escenario: docs/p4/cluster_tested.md.
#
# Variables:
#   RABBITMQ_SEED_NODE  nodo al que se unen los demás en su primer arranque (rabbitmq-1)
# Archivos:
#   /run/secrets/rabbitmq_erlang_cookie  cookie compartida (Docker secret, bootstrap/init.sh)
#   /etc/rabbitmq/topology.json          exchanges, colas quorum y bindings
set -eu

DATA_DIR=/var/lib/rabbitmq
COOKIE_SECRET=/run/secrets/rabbitmq_erlang_cookie
SEED="${RABBITMQ_SEED_NODE:-rabbitmq-1}"
SELF="$(hostname)"

# 1. Cookie de Erlang. Los nodos de un clúster (y rabbitmqctl) solo se hablan si comparten
#    la misma cookie. Viene como secreto y no como variable de entorno, para que no aparezca
#    en `docker inspect`. Erlang exige que el archivo solo lo pueda leer su dueño.
if [ ! -s "$COOKIE_SECRET" ]; then
  echo "ERROR: falta el secreto $COOKIE_SECRET (lo genera el servicio init)" >&2
  exit 1
fi
mkdir -p "$DATA_DIR"
cp "$COOKIE_SECRET" "$DATA_DIR/.erlang.cookie"
chown rabbitmq:rabbitmq "$DATA_DIR/.erlang.cookie"
chmod 400 "$DATA_DIR/.erlang.cookie"

# 2. Primer arranque de un nodo que no es la semilla (no tiene base de datos propia todavía):
#    espera a que la semilla esté corriendo. Sin esto, si rabbitmq-2 arranca antes que
#    rabbitmq-1, no encuentra a nadie y se inicia como un clúster aparte de un solo nodo.
#    En los reinicios no espera: el nodo ya sabe a qué clúster pertenece y se reincorpora solo.
if [ "$SELF" != "$SEED" ] && [ ! -d "$DATA_DIR/mnesia/rabbit@$SELF" ]; then
  echo "Primer arranque de rabbit@$SELF: esperando a la semilla rabbit@$SEED para unirse a su clúster"
  until rabbitmq-diagnostics -q -n "rabbit@$SEED" check_running >/dev/null 2>&1; do
    sleep 2
  done
  echo "rabbit@$SEED está corriendo; rabbit@$SELF se une al clúster"
fi

# 3. Topología. Se importa en cada nodo cuando ya corre: es idempotente (lo que existe no se
#    toca) y así cualquier nodo puede reconstruirla. Las colas son quorum (x-queue-type), y
#    la reconciliación de cluster.conf les agrega réplicas a medida que se unen los nodos.
(
  until rabbitmq-diagnostics -q check_running >/dev/null 2>&1; do sleep 2; done
  rabbitmqctl -q import_definitions /etc/rabbitmq/topology.json \
    || echo "ERROR: no se pudo declarar la topología de rabbitmq/topology.json" >&2
) &

exec docker-entrypoint.sh rabbitmq-server
