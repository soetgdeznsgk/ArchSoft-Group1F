#!/usr/bin/env bash
# Caso 6 · Salas del Lobby. Correr una vez por cantidad de réplicas con la misma etiqueta de nivel:
#   docker compose up -d --wait --scale lobby-manager=1   # y RATE_LIMIT=off en reverse-proxy
#   perf/caso6-lobby/barrido.sh 1-replica 50 100 200 ...
#   docker compose up -d --wait --scale lobby-manager=3
#   perf/caso6-lobby/barrido.sh 3-replicas 50 100 200 ...
AQUI="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SERVICIOS="${SERVICIOS:-lobby-manager lobby-lb postgres traefik reverse-proxy}"
exec "$AQUI/../lib/barrido.sh" "$AQUI/lobby.js" "$AQUI/resultados" "$@"
