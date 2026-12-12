#!/usr/bin/env bash
# Regenera la evidencia del escenario de Service Discovery (Prototipo 4) en
# docs/p4/evidencia/sd/<fase>/. Cada archivo muestra el comando exacto ($ ...) y su salida.
# Escenario: docs/p4/service-discovery.md.
#
# Uso: ./scripts/p4-sd-evidence.sh antes|despues [secciones]
#   antes    stack de main con Ratings escalado a mano: docker compose up -d --scale ratings-service=2
#   despues  stack de feature/p4-service-discovery
#
#   01  quién responde por cada nombre lógico
#   02  se congela (docker pause) una réplica de Ratings durante 2 min con tráfico espaciado: un menú
#       cada 5 s. La conexión de frontend se cierra entre menús y cada uno vuelve a elegir réplica
#   02b lo mismo con tráfico continuo (5 menús por segundo, 30 s congelada). Se congela la réplica
#       que frontend está usando, que es el peor caso
#   03  (despues) escalar en caliente: las réplicas nuevas aparecen solas
#   04  (despues) cae el registro y vuelve vacío
#   05  (despues) seguridad: quién puede leer y quién puede registrar
#
# Solo toca los contenedores del proyecto de Compose activo (COMPOSE_PROJECT_NAME y COMPOSE_FILE).
set -uo pipefail
export MSYS_NO_PATHCONV=1
export LC_ALL=C.UTF-8
ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT" || exit 1

PHASE="${1:-}"
if [[ "$PHASE" != "antes" && "$PHASE" != "despues" ]]; then
  echo "uso: $0 antes|despues [secciones]" >&2
  exit 2
fi
SECTIONS="${2:-01 02 02b 03 04 05}"
want() { [[ " $SECTIONS " == *" $1 "* ]]; }
D="docs/p4/evidencia/sd/$PHASE"
mkdir -p "$D"
FAIL_AT="${FAIL_AT:-10}"
DOWN_FOR="${DOWN_FOR:-30}"
WARM_UP=10
PROJECT=$(docker compose config --format json | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])')
NET="${PROJECT}_services"
IMAGE=$(docker inspect -f '{{.Config.Image}}' "$(docker compose ps -q lobby-manager | head -1)")

run() {
  printf '$ %s\n' "$1"
  bash -c "$1" 2>&1 </dev/null | tr -d '\r'
  printf '\n'
}
note() { printf '# [%s] %s\n' "$(date -u '+%H:%M:%S')" "$1"; }
short() { docker inspect -f '{{.Name}}' "$1" | sed "s#^/$PROJECT-##"; }
probe_cmd() { echo "docker run --rm -i --network $NET $IMAGE python - $* < scripts/p4-sd-probe.py"; }
probe() { docker run --rm -i --network "$NET" "$IMAGE" python - "$@" <scripts/p4-sd-probe.py 2>&1 | tr -d '\r'; }

# Instancias de un servicio según el registro: dirección y estado de su chequeo.
catalog() {
  docker compose exec -T registry curl -s "http://127.0.0.1:8500/v1/health/service/$1" 2>/dev/null | python3 -c '
import json, sys
try:
    entries = json.load(sys.stdin)
except ValueError:
    sys.exit(print("  el registro no responde"))
print("\n".join(sorted("  {}:{} {}".format(e["Service"]["Address"], e["Service"]["Port"],
      next(c["Status"] for c in e["Checks"] if c["Name"] == "healthz")) for e in entries)) or "  sin instancias")'
}
healthy() { catalog "$1" | grep -c passing; }
lb_up() {
  docker compose exec -T lobby-lb wget -qO- 'http://127.0.0.1:8404/stats;csv' 2>/dev/null | tr -d '\r' |
    awk -F, '$1=="lobby_replicas" && $2 ~ /^lobby[0-9]+$/ && $18 ~ /^UP/' | wc -l | tr -d ' '
}
# Réplica de Ratings con una conexión abierta desde frontend (puerto remoto 8000 = 1F40, estado 01).
ratings_in_use() {
  local ips cid ip
  ips=$(docker compose exec -T frontend cat /proc/net/tcp 2>/dev/null | python3 -c '
import sys
for line in sys.stdin.readlines()[1:]:
    remote, state = line.split()[2:4]
    ip, port = remote.split(":")
    if port == "1F40" and state == "01":
        print(".".join(str(b) for b in reversed(bytes.fromhex(ip))))')
  for cid in $(docker compose ps -q ratings-service); do
    ip=$(docker inspect -f '{{with index .NetworkSettings.Networks "'"$NET"'"}}{{.IPAddress}}{{end}}' "$cid")
    if grep -qx "$ip" <<<"$ips"; then echo "$cid"; return; fi
  done
}
show_catalog() { note "Registro: $1"; catalog "$1"; }
wait_for() {
  local limit=$1 begin
  shift
  begin=$(date +%s%N)
  until "$@"; do
    (( ($(date +%s%N) - begin) / 1000000000 >= limit )) && { echo "no ocurrió en ${limit} s"; return 1; }
    sleep 0.3
  done
  awk -v ns="$(($(date +%s%N) - begin))" 'BEGIN { printf "%.1f s\n", ns / 1e9 }'
}

if want 01; then
{
  note "Instancias de Ratings"
  run "docker compose ps --format '{{.Name}} {{.Status}}' ratings-service lobby-manager"
  note "Nombre lógico en el DNS de Docker: todas las IP, sin información de salud"
  run "docker compose exec -T frontend getent ahostsv4 ratings-service | awk '{print \$1}' | sort -u"
  if [[ "$PHASE" == "antes" ]]; then
    note "No hay registro de servicios"
    run "docker compose config --services | grep -c registry"
  else
    note "Registro de servicios: instancia, puerto y estado del chequeo de salud"
    show_catalog ratings-service
    show_catalog lobby-manager
    echo
    note "lobby-lb toma las réplicas del registro (SRV _lobby-manager._tcp.service.consul)"
    run "docker compose exec -T lobby-lb wget -qO- 'http://127.0.0.1:8404/stats;csv' | awk -F, '\$1==\"lobby_replicas\" && \$18 ~ /^UP/ {print \$2, \$18, \$74}'"
    note "Los clientes del Lobby siguen apuntando al balanceador, no a las réplicas"
    run "docker compose config | grep 'LOBBY_URL'"
  fi
} >"$D/01-nombres.txt"
echo "01 listo"
fi

# freeze <menús por segundo> <segundos congelada> <descripción del ritmo>
freeze() {
  local rate=$1 down=$2 total=$((FAIL_AT + $2 + 10)) out pid victim name
  local flags="--calentar $WARM_UP --segundos $total --por-segundo $rate"
  note "$3 durante $total s; a los $FAIL_AT s se congela una réplica de Ratings durante $down s"
  printf '$ %s\n' "$(probe_cmd $flags)"
  out=$(mktemp)
  # shellcheck disable=SC2086
  probe $flags >"$out" &
  pid=$!
  sleep "$((WARM_UP + FAIL_AT))"
  victim=$(ratings_in_use)
  victim=${victim:-$(docker compose ps -q ratings-service | head -1)}
  name=$(short "$victim")
  run "docker pause ${victim:0:12} >/dev/null && echo $name congelada"
  if [[ "$PHASE" == "despues" ]]; then
    still_two() { [[ $(healthy ratings-service) -lt 2 ]]; }
    note "Tiempo hasta que el registro deja de entregarla"
    wait_for 30 still_two
    show_catalog ratings-service
    echo
  else
    sleep 8
    note "El DNS de Docker sigue entregando las dos"
    run "docker compose exec -T frontend getent ahostsv4 ratings-service | awk '{print \$1}' | sort -u"
  fi
  sleep "$((down - 8))"
  run "docker unpause ${victim:0:12} >/dev/null && echo $name de vuelta"
  if [[ "$PHASE" == "despues" ]]; then
    back() { [[ $(healthy ratings-service) -ge 2 ]]; }
    note "Tiempo hasta que el registro la entrega otra vez"
    wait_for 30 back
    echo
  fi
  wait "$pid"
  note "Menús pedidos y resumen"
  cat "$out"
  rm -f "$out"
}

if want 02; then
  freeze 0.2 120 "Un menú cada 5 s" >"$D/02-replica-congelada.txt"
  echo "02 listo"
fi

if want 02b; then
  freeze 5 "$DOWN_FOR" "Cinco menús por segundo" >"$D/02b-trafico-continuo.txt"
  echo "02b listo"
fi

[[ "$PHASE" == "antes" ]] && exit 0

if want 03; then
{
  base=$(docker compose ps -q lobby-manager | wc -l | tr -d ' ')
  more=$((base + 2))
  note "Antes de escalar: $base réplicas del Lobby"
  show_catalog lobby-manager
  run "docker inspect -f 'lobby-lb arrancó {{.State.StartedAt}}' \$(docker compose ps -q lobby-lb)"
  run "docker compose up -d --no-deps --no-recreate --scale lobby-manager=$more lobby-manager 2>&1 | tail -1"
  all_up() { [[ $(lb_up) -ge $more ]]; }
  note "Tiempo hasta que lobby-lb atiende con las $more"
  wait_for 60 all_up
  show_catalog lobby-manager
  echo
  note "Volver a $base: el apagado ordenado las retira del registro"
  run "docker compose up -d --no-deps --no-recreate --scale lobby-manager=$base lobby-manager 2>&1 | tail -1"
  show_catalog lobby-manager
  run "docker inspect -f 'lobby-lb arrancó {{.State.StartedAt}}' \$(docker compose ps -q lobby-lb)"
} >"$D/03-escalar-en-caliente.txt"
echo "03 listo"
fi

if want 04; then
{
  down=45
  total=$((FAIL_AT + down + 25))
  flags="--calentar $WARM_UP --segundos $total --por-segundo 5"
  note "Cinco menús y cinco GET /healthz del Lobby por segundo durante $total s. A los $FAIL_AT s cae el registro"
  note "y vuelve $down s después: más que los 30 s que HAProxy conserva una respuesta (hold nx)"
  printf '$ %s\n' "$(probe_cmd $flags)"
  printf '$ %s\n' "$(probe_cmd --url http://lobby-lb:8000/healthz $flags)"
  out=$(mktemp)
  # shellcheck disable=SC2086
  probe $flags >"$out" &
  menus=$!
  # shellcheck disable=SC2086
  probe --url http://lobby-lb:8000/healthz $flags >"$out.lobby" &
  lobby=$!
  sleep "$((WARM_UP + FAIL_AT))"
  registry=$(docker compose ps -q registry)
  run "docker kill -s SIGKILL ${registry:0:12} >/dev/null && echo registry caído"
  sleep "$((down - 1))"
  printf '# [%s] Réplicas del Lobby que sigue usando lobby-lb: %s\n\n' "$(date -u '+%H:%M:%S')" "$(lb_up)"
  run "docker start ${registry:0:12} >/dev/null && echo registry arrancado, con el catálogo vacío"
  expected=$(docker compose ps -q ratings-service lobby-manager | wc -l | tr -d ' ')
  recovered() { [[ $(($(healthy ratings-service) + $(healthy lobby-manager))) -ge $expected ]]; }
  note "Tiempo hasta que las $expected réplicas vuelven a registrarse solas"
  wait_for 60 recovered
  show_catalog ratings-service
  show_catalog lobby-manager
  echo
  wait "$menus" "$lobby"
  note "Réplicas del registro que usa lobby-lb al final: $(lb_up)"
  note "Lobby a través de lobby-lb: resumen"
  tail -1 "$out.lobby"
  note "Menús por segundo y resumen"
  cat "$out"
  rm -f "$out" "$out.lobby"
} >"$D/04-caida-del-registro.txt"
echo "04 listo"
fi

if want 05; then
{
  body='{"Name":"ratings-service","ID":"intruso","Address":"10.251.0.200","Port":8000}'
  code="curl -s -o /dev/null -w '%{http_code}\n'"
  put="$code -X PUT http://registry:8500/v1/agent/service/register -d @-"
  note "Registrar una réplica falsa de Ratings sin token"
  run "echo '$body' | docker compose exec -T registry sh -c \"$put\""
  note "Con el token del Lobby, que solo sirve para lobby-manager"
  run "echo '$body' | docker compose exec -T registry sh -c \"$put -H X-Consul-Token:\\\$(cat /run/secrets/registry_lobby)\""
  note "Control: la misma petición con el token de Ratings sí se acepta (y se borra enseguida)"
  run "echo '$body' | docker compose exec -T registry sh -c \"$put -H X-Consul-Token:\\\$(cat /run/secrets/registry_ratings)\""
  run "docker compose exec -T registry sh -c \"$code -X PUT http://registry:8500/v1/agent/service/deregister/intruso -H X-Consul-Token:\\\$(cat /run/secrets/registry_ratings)\""
  note "Leer el catálogo sin token sí está permitido: solo contiene direcciones internas"
  run "docker compose exec -T registry sh -c \"$code http://registry:8500/v1/health/service/ratings-service\""
  note "Cada servicio recibe solo su token"
  run "docker compose exec -T lobby-manager ls /run/secrets"
  run "docker compose exec -T ratings-service ls /run/secrets"
  note "Solo en la red services, con IP fija y sin puertos publicados"
  run "docker inspect -f '{{range \$k, \$v := .NetworkSettings.Networks}}{{\$k}}={{\$v.IPAddress}} {{end}}puertos={{.HostConfig.PortBindings}}' \$(docker compose ps -q registry)"
  note "Disco de solo lectura, sin capacidades y sin root"
  run "docker inspect -f 'read_only={{.HostConfig.ReadonlyRootfs}} cap_drop={{.HostConfig.CapDrop}} security_opt={{.HostConfig.SecurityOpt}} user={{.Config.User}}' \$(docker compose ps -q registry)"
  note "Los tokens no están en variables de entorno"
  run "docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' \$(docker compose ps -q registry lobby-manager ratings-service) | grep -i token | sort -u"
} >"$D/05-seguridad.txt"
echo "05 listo"
fi
