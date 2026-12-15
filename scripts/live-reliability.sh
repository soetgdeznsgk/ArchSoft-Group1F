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
  if [[ -n "${k6_pid:-}" ]] && kill -0 "$k6_pid" 2>/dev/null; then
    kill -TERM "$k6_pid" 2>/dev/null || true
    wait "$k6_pid" 2>/dev/null || true
  fi
  if [[ "$restore_needed" -eq 1 ]]; then
    if [[ -n "${victim:-}" ]] && [[ "$(docker inspect -f '{{.State.Running}}' "$victim" 2>/dev/null || true)" != "true" ]]; then
      if ! docker start "$victim" >/dev/null; then
        echo "ERROR: no se pudo reiniciar la réplica detenida ($victim)." >&2
        result=1
      fi
    fi
    if ! docker compose up -d --no-recreate --wait --scale "lobby-manager=$original_replicas" lobby-manager >/dev/null; then
      echo "ERROR: no se pudo restaurar la escala original del Lobby ($original_replicas)." >&2
      result=1
    fi
    if ! RATE_LIMIT="$configured_rate_limit" docker compose up -d --no-deps reverse-proxy >/dev/null; then
      echo "ERROR: no se pudo restaurar RATE_LIMIT=$configured_rate_limit en reverse-proxy." >&2
      result=1
    fi
  fi
  if ! rm -f "$temp_dir/reliability.json" "$temp_dir/k6.log" ||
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
docker compose up -d --no-recreate --wait --scale lobby-manager=3 lobby-manager
sleep 3

replicas="$(docker compose ps --status running -q lobby-manager)"
replica_count="$(printf '%s\n' "$replicas" | sed '/^[[:space:]]*$/d' | wc -l | tr -d '[:space:]')"
if [[ "$replica_count" -lt 3 ]]; then
  echo "ERROR: se esperaban 3 réplicas sanas del Lobby; se encontraron $replica_count." >&2
  exit 1
fi
victim="$(printf '%s\n' "$replicas" | head -n 1)"

vus="${VUS:-20}"
duration="${DURATION:-30s}"
echo "Iniciando $vus VUs durante $duration a través del proxy."
k6 run \
  --insecure-skip-tls-verify \
  --summary-export "$temp_dir/reliability.json" \
  -e "VUS=$vus" \
  -e "DURATION=$duration" \
  perf/caso6-lobby/live-demo.js >"$temp_dir/k6.log" 2>&1 &
k6_pid=$!

ready=0
for _ in {1..30}; do
  if grep -q 'LIVE_DEMO_READY' "$temp_dir/k6.log"; then
    ready=1
    break
  fi
  if ! kill -0 "$k6_pid" 2>/dev/null; then
    if wait "$k6_pid"; then
      echo "ERROR: k6 terminó antes de inyectar la falla." >&2
    else
      echo "ERROR: k6 falló antes de inyectar la falla." >&2
    fi
    cat "$temp_dir/k6.log" >&2
    exit 1
  fi
  sleep 1
done
if [[ "$ready" -ne 1 ]]; then
  echo "ERROR: k6 no inició las operaciones dentro de 30 segundos." >&2
  cat "$temp_dir/k6.log" >&2
  exit 1
fi
sleep 2

echo "Deteniendo una sola réplica ($victim) con SIGKILL; el script la restaurará al terminar."
docker kill --signal SIGKILL "$victim" >/dev/null
if wait "$k6_pid"; then
  k6_result=0
else
  k6_result=$?
fi
cat "$temp_dir/k6.log"

if [[ "$k6_result" -ne 0 ]]; then
  echo "ERROR: la carga detectó demasiados errores durante la caída (código k6 $k6_result)." >&2
  exit "$k6_result"
fi

echo "OK: el Lobby siguió atendiendo las operaciones durante la caída de una réplica."
