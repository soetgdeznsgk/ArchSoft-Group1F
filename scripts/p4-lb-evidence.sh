#!/usr/bin/env bash
# Regenera la evidencia de los escenarios de rendimiento y escalabilidad del Lobby (Prototipo 4)
# en docs/p4/evidencia/lb/<fase>/. Cada archivo muestra el comando exacto ($ ...) y su salida.
# Escenarios: docs/p4/load-balancer.md y docs/p4/escalamiento-horizontal.md.
#
# Uso: ./scripts/p4-lb-evidence.sh antes|despues [secciones]
#   secciones  opcional, por ejemplo "02 04": solo regenera esas (por defecto todas)
#   antes    stack levantado desde main y escalado a mano: docker compose up -d --scale lobby-manager=3
#            (Traefik reparte entre las réplicas; no hay lobby-lb ni fanout)
#   despues  stack levantado desde feature/p4-load-balancer: lobby-lb + 3 réplicas + fanout lobby.sse
#
# Qué hace:
#   01  topología: réplicas, balanceador y colas del fanout
#   02  SSE entre réplicas: el anfitrión escucha su sala y un visitante entra y sale 20 veces
#       (scripts/p4-lb-probe.py); cada cambio puede caer en otra réplica
#   03  sin tope de salas: 15 invitados crean una sala cada uno
#   04  (despues) caída abrupta de la réplica que tiene el SSE del anfitrión durante el tráfico
#   05  (despues) escalar en caliente de 3 a 5 réplicas y volver a 3 sin reiniciar el balanceador
#   06  (despues) seguridad: el balanceador respeta los escenarios del Prototipo 3
#
# La sonda corre en un contenedor aparte de la red services (imagen de lobby-manager), para que
# matar una réplica no la mate a ella. Entra por Traefik, como el tráfico real.
# Variables: FAIL_AT (10 s), DOWN_FOR (20 s).
set -uo pipefail
export MSYS_NO_PATHCONV=1
export LC_ALL=C
ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT" || exit 1

PHASE="${1:-}"
if [[ "$PHASE" != "antes" && "$PHASE" != "despues" ]]; then
  echo "uso: $0 antes|despues [secciones]" >&2
  exit 2
fi
SECTIONS="${2:-01 02 03 04 05 06}"
want() { [[ " $SECTIONS " == *" $1 "* ]]; }
D="docs/p4/evidencia/lb/$PHASE"
mkdir -p "$D"
FAIL_AT="${FAIL_AT:-10}"
DOWN_FOR="${DOWN_FOR:-20}"
NET=bololo-integrado_services
IMAGE=bololo-integrado-lobby-manager

run() {
  printf '$ %s\n' "$1"
  bash -c "$1" 2>&1 </dev/null | sed "s#$ROOT#.#g"
  printf '\n'
}
stamp() { date -u '+%H:%M:%S'; }
note() { printf '# [%s] %s\n' "$(stamp)" "$1"; }

probe_cmd() { echo "docker run --rm -i --network $NET $IMAGE python - $* < scripts/p4-lb-probe.py"; }
probe() { docker run --rm -i --network "$NET" "$IMAGE" python - "$@" <scripts/p4-lb-probe.py 2>&1 | tr -d '\r' | tail -1; }

# Réplicas según HAProxy: nombre, estado, conexiones abiertas, peticiones atendidas y dirección.
lb_status() {
  docker compose exec -T lobby-lb wget -qO- 'http://127.0.0.1:8404/stats;csv' 2>/dev/null | tr -d '\r' | awk -F, '
    NR==1 { for (i = 1; i <= NF; i++) col[$i] = i; next }
    $1=="lobby_replicas" && $2!="BACKEND" && ($col["addr"]!="" || $col["stot"]+0 > 0) {
      printf "  %s %-5s conexiones=%s atendidas=%s addr=%s\n", $2, $col["status"], $col["scur"], $col["stot"], $col["addr"] }'
}
replica_of_ip() {
  local cid
  for cid in $(docker compose ps -q lobby-manager); do
    if [[ "$(docker inspect -f '{{with index .NetworkSettings.Networks "'"$NET"'"}}{{.IPAddress}}{{end}}' "$cid")" == "$1" ]]; then
      echo "$cid"
      return
    fi
  done
}
replicas_line() { docker compose ps --format '{{.Name}} {{.Status}}' lobby-manager | sed 's/^bololo-integrado-//'; }

if want 01; then
{
  note "Contenedores del Lobby"
  run "docker compose ps --format '{{.Name}} {{.Image}} {{.Status}}' lobby-manager lobby-lb"
  if [[ "$PHASE" == "antes" ]]; then
    note "Sin balanceador propio: Traefik descubre las réplicas por sus labels y reparte en round-robin"
    run "docker inspect -f '{{.Name}} traefik.enable={{index .Config.Labels \"traefik.enable\"}}' \$(docker compose ps -q lobby-manager)"
    note "Cada réplica difunde los eventos SSE solo en su memoria: ninguna cola ligada al fanout lobby.sse"
    note "(si el exchange aparece, es porque es durable y lo declaró antes el stack de la rama en este mismo volumen)"
    run "docker compose exec -T rabbitmq-1 rabbitmqctl -q list_bindings source_name destination_name | awk '\$1==\"lobby.sse\"' | wc -l"
  else
    note "Las réplicas no se publican en Traefik; Traefik y bot-service van a lobby-lb"
    run "docker inspect -f '{{.Name}} traefik.enable={{index .Config.Labels \"traefik.enable\"}}' \$(docker compose ps -q lobby-manager lobby-lb)"
    run "docker compose exec -T bot-service printenv LOBBY_URL"
    note "HAProxy descubre las réplicas por el DNS de Docker (server-template de 10 plazas)"
    printf '$ docker compose exec -T lobby-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
    lb_status
    printf '\n'
    note "Una cola temporal por réplica en el fanout lobby.sse"
    run "docker compose exec -T rabbitmq-1 rabbitmqctl -q list_bindings source_name destination_name | awk '\$1==\"lobby.sse\"'"
  fi
} >"$D/01-topologia.txt"
echo "01 listo"
fi

if want 02; then
{
  note "El anfitrión escucha el SSE de su sala; un visitante entra y sale 20 veces (40 cambios)"
  printf '$ %s\n' "$(probe_cmd --rondas 20)"
  probe --rondas 20
  printf '\n'
  note "Peticiones atendidas por réplica después de la prueba"
  if [[ "$PHASE" == "antes" ]]; then
    run "docker compose logs --no-log-prefix traefik 2>/dev/null | grep -o '\"ServiceAddr\":\"[^\"]*\"' | sort | uniq -c"
  else
    printf '$ docker compose exec -T lobby-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
    lb_status
  fi
} >"$D/02-sse-entre-replicas.txt"
echo "02 listo"
fi

if want 03; then
{
  note "15 invitados crean una sala cada uno (el reglamento del Prototipo 3 permitía 10)"
  printf '$ %s\n' "$(probe_cmd --salas 15)"
  probe --salas 15
  printf '\n'
} >"$D/03-sin-tope-de-salas.txt"
echo "03 listo"
fi

if [[ "$PHASE" == "despues" ]] && want 04; then
{
  note "Antes de la caída"
  run "docker compose ps --format '{{.Name}} {{.Status}}' lobby-manager | sed 's/^bololo-integrado-//'"
  note "Sonda en segundo plano: 40 rondas, una cada ~1 s; a los ${FAIL_AT} s cae la réplica que tiene el SSE"
  printf '$ %s\n' "$(probe_cmd --rondas 40 --pausa 0.5)"
  out=$(mktemp)
  probe --rondas 40 --pausa 0.5 >"$out" &
  pid=$!
  sleep "$FAIL_AT"
  # La réplica con conexiones abiertas es la del SSE: las demás peticiones son cortas.
  ip=$(docker compose exec -T lobby-lb wget -qO- 'http://127.0.0.1:8404/stats;csv' 2>/dev/null | tr -d '\r' | awk -F, '
    NR==1 { for (i = 1; i <= NF; i++) col[$i] = i; next }
    $1=="lobby_replicas" && $col["status"]=="UP" && $col["scur"]+0 > best+0 { best = $col["scur"]+0; addr = $col["addr"] }
    END { split(addr, a, ":"); print a[1] }')
  victim=$(replica_of_ip "$ip")
  name=$(docker inspect -f '{{.Name}}' "$victim" | sed 's#^/bololo-integrado-##')
  note "Cae $name ($ip), que tiene el SSE del anfitrión"
  run "docker kill -s SIGKILL $victim >/dev/null && echo $name muerta"
  for _ in $(seq 1 8); do
    printf '# [%s] lobby-lb:\n' "$(stamp)"
    lb_status
    sleep 0.5
  done
  printf '\n'
  sleep "$DOWN_FOR"
  note "Vuelve $name"
  run "docker start $victim >/dev/null && echo $name arrancada"
  wait "$pid"
  note "Resultado de la sonda (cambios vistos por el anfitrión, peticiones fallidas, reconexiones del SSE)"
  cat "$out"
  rm -f "$out"
  printf '\n'
  sleep 15
  note "Después: la réplica vuelve sola al balanceo"
  printf '$ docker compose exec -T lobby-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
  lb_status
} >"$D/04-caida-replica.txt"
echo "04 listo"
fi

if [[ "$PHASE" == "despues" ]] && want 05; then
{
  note "Uptime del balanceador antes de escalar"
  run "docker inspect -f '{{.State.StartedAt}}' \$(docker compose ps -q lobby-lb)"
  note "Escalar en caliente de 3 a 5 réplicas"
  run "docker compose up -d --no-recreate --wait --scale lobby-manager=5 lobby-manager 2>&1 | tail -2"
  sleep 4
  printf '$ docker compose exec -T lobby-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
  lb_status
  printf '\n'
  run "docker compose exec -T rabbitmq-1 rabbitmqctl -q list_bindings source_name destination_name | awk '\$1==\"lobby.sse\"' | wc -l"
  note "Las 5 reciben tráfico y los eventos siguen llegando"
  printf '$ %s\n' "$(probe_cmd --rondas 10 --salas 10)"
  probe --rondas 10 --salas 10
  printf '\n'
  printf '$ docker compose exec -T lobby-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
  lb_status
  printf '\n'
  note "Volver a 3 réplicas"
  run "docker compose up -d --no-recreate --wait --scale lobby-manager=3 lobby-manager 2>&1 | tail -2"
  sleep 4
  printf '$ docker compose exec -T lobby-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
  lb_status
  printf '\n'
  note "El balanceador no se reinició"
  run "docker inspect -f '{{.State.StartedAt}}' \$(docker compose ps -q lobby-lb)"
} >"$D/05-escalar-en-caliente.txt"
echo "05 listo"
fi

if [[ "$PHASE" == "despues" ]] && want 06; then
{
  note "Network Segmentation (P3, escenario 3): lobby-lb solo está en services, con IP fija"
  run "docker inspect -f '{{range \$k, \$v := .NetworkSettings.Networks}}{{\$k}}={{\$v.IPAddress}} {{end}}' \$(docker compose ps -q lobby-lb)"
  note "Reverse Proxy (P3, escenario 2): el proxy expuesto no resuelve el balanceador ni las réplicas"
  run "docker compose exec -T reverse-proxy wget -q -T 3 -O /dev/null http://lobby-lb:8000/healthz"
  run "docker compose exec -T reverse-proxy wget -q -T 3 -O /dev/null http://lobby-manager:8000/healthz"
  note "Ni el balanceador ni las réplicas publican puertos en el host"
  run "docker compose ps --format '{{.Name}} puertos=[{{.Ports}}]' lobby-lb lobby-manager"
  note "Endurecido como rabbitmq-lb: disco de solo lectura, sin capacidades, sin escalar privilegios"
  run "docker inspect -f 'read_only={{.HostConfig.ReadonlyRootfs}} cap_drop={{.HostConfig.CapDrop}} security_opt={{.HostConfig.SecurityOpt}}' \$(docker compose ps -q lobby-lb)"
  run "docker compose exec -T lobby-lb id"
  note "Las réplicas solo aceptan X-Forwarded-* del balanceador (10.251.0.3)"
  run "docker compose exec -T lobby-manager printenv FORWARDED_ALLOW_IPS"
  note "Secure Channel (P3, escenario 1, T12): el token del SSE (?token=) no queda en el log de lobby-lb"
  run "docker compose logs --no-log-prefix lobby-lb | grep '/events' | tail -2"
  run "docker compose logs lobby-lb | grep -c 'token=' || true"
} >"$D/06-seguridad.txt"
echo "06 listo"
fi
