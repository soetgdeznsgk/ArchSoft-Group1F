#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

command -v docker >/dev/null || { echo "ERROR: falta Docker." >&2; exit 1; }
command -v k6 >/dev/null || { echo "ERROR: falta k6." >&2; exit 1; }

original_replicas="$(docker compose ps --status running -q lobby-manager | wc -l | tr -d '[:space:]')"
if [[ "$original_replicas" -lt 1 ]]; then
  echo "ERROR: el stack debe estar iniciado antes de la prueba." >&2
  exit 1
fi

configured_rate_limit="${RATE_LIMIT:-}"
if [[ -z "$configured_rate_limit" && -f .env ]]; then
  configured_rate_limit="$(sed -n 's/^[[:space:]]*RATE_LIMIT[[:space:]]*=[[:space:]]*//p' .env | tail -n 1 | tr -d "\"'[:space:]")"
fi
configured_rate_limit="${configured_rate_limit:-on}"
temp_dir="$(mktemp -d)"
restore_needed=0

restore() {
  result=$?
  trap - EXIT INT TERM
  if [[ "$restore_needed" -eq 1 ]]; then
    if ! RATE_LIMIT="$configured_rate_limit" docker compose up -d --no-deps reverse-proxy >/dev/null; then
      echo "ERROR: no se pudo restaurar RATE_LIMIT=$configured_rate_limit en reverse-proxy." >&2
      result=1
    fi
    if ! docker compose up -d --no-recreate --wait --scale "lobby-manager=$original_replicas" lobby-manager >/dev/null; then
      echo "ERROR: no se pudo restaurar la escala original del Lobby ($original_replicas)." >&2
      result=1
    fi
  fi
  if ! rm -f "$temp_dir/replicas-1.json" "$temp_dir/replicas-3.json" ||
     ! rmdir "$temp_dir"; then
    echo "ERROR: no se pudo limpiar el directorio temporal de resultados." >&2
    result=1
  fi
  exit "$result"
}
trap restore EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

restore_needed=1
RATE_LIMIT=off docker compose up -d --no-deps reverse-proxy

vus="${VUS:-50}"
duration="${DURATION:-20s}"
for replicas in 1 3; do
  echo
  echo "=== Rendimiento: $replicas réplica(s), $vus VUs, $duration ==="
  docker compose up -d --no-recreate --wait --scale "lobby-manager=$replicas" lobby-manager
  sleep 3
  k6 run \
    --insecure-skip-tls-verify \
    --summary-export "$temp_dir/replicas-$replicas.json" \
    -e "VUS=$vus" \
    -e "DURATION=$duration" \
    perf/caso6-lobby/live-demo.js
done

echo
echo "Comparación completada: compara lobby_requests (tasa) y lobby_request_duration p(95) en las dos salidas."
echo "La prueba comprueba las operaciones del Lobby; no falla solo porque una réplica tenga peor latencia."
