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
victim=""
victim_restart_policy=""

restore_victim() {
  if [[ -z "$victim" ]]; then
    return 0
  fi
  if ! docker update --restart="$victim_restart_policy" "$victim" >/dev/null; then
    echo "ERROR: no se pudo restaurar la política de reinicio de $victim." >&2
    return 1
  fi
  if [[ "$(docker inspect -f '{{.State.Running}}' "$victim" 2>/dev/null || true)" != "true" ]]; then
    if ! docker start "$victim" >/dev/null; then
      echo "ERROR: no se pudo reiniciar la réplica detenida ($victim)." >&2
      return 1
    fi
  fi
  victim=""
  victim_restart_policy=""
}

stop_replica() {
  victim="$1"
  victim_restart_policy="$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$victim")"
  if [[ -z "$victim_restart_policy" ]]; then
    echo "ERROR: no se pudo leer la política de reinicio de $victim." >&2
    return 1
  fi
  # Keep the failed replica down for the test instead of letting Docker restart it.
  if ! docker update --restart=no "$victim" >/dev/null; then
    echo "ERROR: no se pudo desactivar el reinicio automático de $victim." >&2
    return 1
  fi
  if ! docker kill --signal SIGKILL "$victim" >/dev/null; then
    echo "ERROR: no se pudo detener la réplica $victim." >&2
    return 1
  fi
}

restore() {
  result=$?
  trap - EXIT INT TERM
  if [[ -n "${k6_pid:-}" ]] && kill -0 "$k6_pid" 2>/dev/null; then
    kill -TERM "$k6_pid" 2>/dev/null || true
    wait "$k6_pid" 2>/dev/null || true
  fi
  if [[ "$restore_needed" -eq 1 ]]; then
    if ! restore_victim; then
      result=1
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
  if ! rm -f "$temp_dir/single-replica.json" "$temp_dir/single-replica.log" \
    "$temp_dir/three-replicas.json" "$temp_dir/three-replicas.log" ||
     ! rmdir "$temp_dir"; then
    echo "ERROR: no se pudo limpiar el directorio temporal de resultados." >&2
    result=1
  fi
  exit "$result"
}
trap restore EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

count_running_replicas() {
  docker compose ps --status running -q lobby-manager |
    sed '/^[[:space:]]*$/d' |
    wc -l |
    tr -d '[:space:]'
}

run_single_replica_outage() {
  echo "Carga con la única réplica detenida: se espera que fallen todas las peticiones del Lobby."
  if k6 run \
    --insecure-skip-tls-verify \
    --summary-export "$temp_dir/single-replica.json" \
    -e "VUS=$vus" \
    -e "DURATION=$duration" \
    -e "EXPECT_OUTAGE=true" \
    perf/caso6-lobby/live-demo.js >"$temp_dir/single-replica.log" 2>&1; then
    cat "$temp_dir/single-replica.log"
    echo "OK: k6 confirmó la caída total esperada con 1 réplica."
  else
    result=$?
    cat "$temp_dir/single-replica.log"
    echo "ERROR: no se confirmó la caída total esperada con 1 réplica (código k6 $result)." >&2
    return "$result"
  fi
}

run_three_replica_resilience() {
  local replica_to_kill="$1"
  local k6_result
  local ready

  echo "Carga con 3 réplicas; se detendrá una cuando k6 ya esté generando tráfico."
  k6 run \
    --insecure-skip-tls-verify \
    --summary-export "$temp_dir/three-replicas.json" \
    -e "VUS=$vus" \
    -e "DURATION=$duration" \
    -e "EXPECT_OUTAGE=false" \
    perf/caso6-lobby/live-demo.js >"$temp_dir/three-replicas.log" 2>&1 &
  k6_pid=$!

  ready=0
  for _ in {1..30}; do
    if grep -q 'LIVE_DEMO_READY' "$temp_dir/three-replicas.log"; then
      ready=1
      break
    fi
    if ! kill -0 "$k6_pid" 2>/dev/null; then
      if wait "$k6_pid"; then
        echo "ERROR: k6 terminó antes de inyectar la falla." >&2
      else
        echo "ERROR: k6 falló antes de inyectar la falla." >&2
      fi
      k6_pid=""
      cat "$temp_dir/three-replicas.log" >&2
      return 1
    fi
    sleep 1
  done
  if [[ "$ready" -ne 1 ]]; then
    echo "ERROR: k6 no inició las operaciones dentro de 30 segundos." >&2
    cat "$temp_dir/three-replicas.log" >&2
    return 1
  fi

  sleep 2
  if ! kill -0 "$k6_pid" 2>/dev/null; then
    if wait "$k6_pid"; then
      k6_result=0
    else
      k6_result=$?
    fi
    k6_pid=""
    cat "$temp_dir/three-replicas.log" >&2
    echo "ERROR: k6 terminó antes de detener una réplica (código $k6_result)." >&2
    return 1
  fi

  echo "Deteniendo una réplica ($replica_to_kill) con SIGKILL; las otras dos deben seguir atendiendo."
  stop_replica "$replica_to_kill"
  if wait "$k6_pid"; then
    k6_result=0
  else
    k6_result=$?
  fi
  k6_pid=""
  cat "$temp_dir/three-replicas.log"
  if [[ "$k6_result" -ne 0 ]]; then
    echo "ERROR: la carga detectó demasiados errores con 2 de 3 réplicas disponibles (k6 $k6_result)." >&2
    return "$k6_result"
  fi
  echo "OK: el Lobby siguió atendiendo las operaciones con 2 de 3 réplicas."
  restore_victim
}

restore_needed=1
RATE_LIMIT=off docker compose up -d --no-deps reverse-proxy
vus="${VUS:-20}"
duration="${DURATION:-30s}"

echo
echo "=== Fiabilidad: 1 réplica ==="
docker compose up -d --no-recreate --wait --scale lobby-manager=1 lobby-manager
sleep 3
replica_count="$(count_running_replicas)"
if [[ "$replica_count" -ne 1 ]]; then
  echo "ERROR: se esperaba 1 réplica sana del Lobby; se encontraron $replica_count." >&2
  exit 1
fi
victim="$(docker compose ps --status running -q lobby-manager | head -n 1)"
echo "Deteniendo la única réplica ($victim) con SIGKILL."
stop_replica "$victim"
sleep 4
run_single_replica_outage
restore_victim

echo
echo "=== Fiabilidad: 3 réplicas ==="
docker compose up -d --no-recreate --wait --scale lobby-manager=3 lobby-manager
sleep 3
replica_count="$(count_running_replicas)"
if [[ "$replica_count" -ne 3 ]]; then
  echo "ERROR: se esperaban 3 réplicas sanas del Lobby; se encontraron $replica_count." >&2
  exit 1
fi
replica_to_kill="$(docker compose ps --status running -q lobby-manager | head -n 1)"
run_three_replica_resilience "$replica_to_kill"

echo
echo "Pruebas de fiabilidad completadas: caída total con 1 réplica y tolerancia a 1 caída con 3."
