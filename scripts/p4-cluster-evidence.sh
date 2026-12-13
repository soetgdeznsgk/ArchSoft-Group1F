#!/usr/bin/env bash
# Regenera la evidencia del escenario de Cluster Pattern (Prototipo 4) en
# docs/p4/evidencia/cluster/<fase>/. Cada archivo muestra el comando exacto ($ ...) y su salida.
# Escenario y diseño: docs/p4/cluster_tested.md.
#
# Uso: ./scripts/p4-cluster-evidence.sh antes|despues [secciones]
#   secciones  opcional, por ejemplo "02 06": solo regenera esas (por defecto todas)
#   antes    stack levantado desde main: un solo contenedor rabbitmq (broker único)
#   despues  stack levantado desde feature/p4-cluster: HAProxy rabbitmq-lb (alias "rabbitmq")
#            + nodos rabbitmq-1..3
#
# Qué hace:
#   01  topología del broker (nodos, tipo de colas, balanceador)
#   02  caída abrupta de un nodo durante tráfico: la sonda scripts/p4-cluster-probe.py publica
#       y consume 20 mensajes/s; a los FAIL_AT s se mata el nodo (SIGKILL) y vuelve a los
#       FAIL_AT + DOWN_FOR s. En el clúster se mata el nodo líder de la cola de prueba.
#   03  flujo real del sistema con el nodo caído: game.ended -> Lobby -> game.finished -> Ratings
#   04  (despues) reincorporación del nodo: vuelve a la lista, las réplicas se ponen al día
#   05  (despues) seguridad: los escenarios 2 y 3 del Prototipo 3 se mantienen
#   06  (despues) límite: con 2 de 3 nodos caídos no hay mayoría y el broker deja de aceptar
#
# Requiere el stack arriba (docker compose up -d --wait) y el certificado de scripts/gen-certs.sh.
# Variables: BASE_URL (https://localhost), PROBE_SECONDS (75), FAIL_AT (15), DOWN_FOR (30).
set -uo pipefail
export MSYS_NO_PATHCONV=1
export LC_ALL=C
ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT" || exit 1

PHASE="${1:-}"
if [[ "$PHASE" != "antes" && "$PHASE" != "despues" ]]; then
  echo "uso: $0 antes|despues" >&2
  exit 2
fi
SECTIONS="${2:-01 02 03 04 05 06}"
want() { [[ " $SECTIONS " == *" $1 "* ]]; }
D="docs/p4/evidencia/cluster/$PHASE"
mkdir -p "$D"
BASE_URL="${BASE_URL:-https://localhost}"
CA_CERT="${CA_CERT:-api-gateway/ca/bololo-dev-ca.crt}"
PROBE_SECONDS="${PROBE_SECONDS:-75}"
FAIL_AT="${FAIL_AT:-15}"
DOWN_FOR="${DOWN_FOR:-30}"
NODES=(rabbitmq-1 rabbitmq-2 rabbitmq-3)
LB=rabbitmq-lb

run() {
  printf '$ %s\n' "$1"
  bash -c "$1" 2>&1 </dev/null | sed "s#$ROOT#.#g"
  printf '\n'
}
stamp() { date -u '+%H:%M:%S'; }
note() { printf '# [%s] %s\n' "$(stamp)" "$1"; }

# Un nodo que responde, para los comandos rabbitmqctl (en el clúster cualquiera sirve).
mq_node() {
  if [[ "$PHASE" == "antes" ]]; then
    echo rabbitmq
    return
  fi
  local n
  for n in "${NODES[@]}"; do
    if docker compose exec -T "$n" rabbitmq-diagnostics -q check_running >/dev/null 2>&1; then
      echo "$n"
      return
    fi
  done
  echo rabbitmq-1
}
ctl() { docker compose exec -T "$(mq_node)" rabbitmqctl -q "$@" 2>&1 | tr -d '\r'; }
haproxy_status() {
  docker compose exec -T "$LB" wget -qO- 'http://127.0.0.1:8404/stats;csv' 2>/dev/null |
    awk -F, '$1=="rabbitmq_amqp" && $2!="BACKEND" {printf "  %s %s (conexiones activas: %s)\n", $2, $18, $5}'
}

# Nodo donde está cada conexión AMQP nombrada, según la API de administración (por rabbitmq:15672).
connections_by_node() {
  docker compose exec -T lobby-manager python -c "
import base64, json, os, urllib.parse, urllib.request
url = urllib.parse.urlparse(os.environ['RABBITMQ_URL'])
auth = base64.b64encode(f'{url.username}:{url.password}'.encode()).decode()
request = urllib.request.Request('http://rabbitmq:15672/api/connections', headers={'Authorization': 'Basic ' + auth})
for c in json.load(urllib.request.urlopen(request, timeout=5)):
    name = (c.get('client_properties') or {}).get('connection_name') or c.get('user_provided_name') or '(sin nombre)'
    print(c['node'], name)
" 2>&1 | tr -d '\r' | sort
}
queues_now() {
  ctl list_queues name leader online | awk -v q="$1" 'NR==1 || $1==q || $1=="lobby.game-ended" || $1=="ratings.game-finished"'
}

# --- Llamadas a la API pública, como e2e.sh ----------------------------------------------
curl_tls() { command curl --cacert "$CA_CERT" --ssl-revoke-best-effort "$@"; }
api() {
  local method=$1 path=$2 token=${3:-} body=${4:-}
  local args=(-s --max-time 10 -X "$method" -H 'Content-Type: application/json')
  [[ -n "$token" ]] && args+=(-H "Authorization: Bearer $token")
  [[ -n "$body" ]] && args+=(-d "$body")
  curl_tls "${args[@]}" -w '\n%{http_code}' "$BASE_URL$path"
}
body_of() { sed '$d' <<<"$1"; }
field() { grep -o "\"$1\":\"[^\"]*\"" | head -1 | cut -d'"' -f4; }
# Publica game.ended como game-logic (internal/server/runner.go, publishResult): exchange
# bololo.events, publisher confirms, mandatory y hasta 6 intentos separados 1, 2, 4, 8 y 16 s.
# Si los 6 fallan, game-logic deja la partida pendiente y su /healthz queda "degraded" hasta
# que el proceso se reinicie (RestoreActive vuelve a publicar).
publish_game_ended() {
  local attempts=${2:-6}
  docker compose exec -T lobby-manager python -c "
import asyncio, json, logging, os, sys, time
import aio_pika
logging.disable(logging.CRITICAL)
async def once(body):
    connection = await aio_pika.connect(os.environ['RABBITMQ_URL'], timeout=5)
    async with connection:
        channel = await connection.channel(publisher_confirms=True, on_return_raises=True)
        exchange = await channel.get_exchange('bololo.events')
        message = aio_pika.Message(json.dumps(body).encode(), content_type='application/json',
                                   delivery_mode=aio_pika.DeliveryMode.PERSISTENT, message_id=body['gameId'])
        await exchange.publish(message, routing_key='game.ended', mandatory=True, timeout=5)
async def main():
    body = json.loads(sys.argv[1])
    attempts = int(sys.argv[2])
    start = time.monotonic()
    for attempt in range(attempts):
        try:
            await once(body)
            print(f'intento {attempt + 1}: confirmado por el broker (t={time.monotonic() - start:.1f} s)')
            return
        except Exception as exc:
            print(f'intento {attempt + 1}: falla {type(exc).__name__} (t={time.monotonic() - start:.1f} s)')
        if attempt < attempts - 1:
            await asyncio.sleep(2 ** attempt)
    if attempts == 6:
        print('6 intentos fallidos: game-logic deja el resultado pendiente y queda degraded')
    else:
        print(f'{attempts} intentos fallidos (la sonda se detiene aquí; game-logic seguiría hasta 6)')
asyncio.run(main())
" "$1" "$attempts" 2>&1 | tr -d '\r'
}

if want 01; then
# --- 01 Topología -----------------------------------------------------------------------
{
  note "Contenedores del broker"
  if [[ "$PHASE" == "antes" ]]; then
    run "docker compose ps --format '{{.Service}}\t{{.Image}}\t{{.Status}}' rabbitmq"
  else
    run "docker compose ps --format '{{.Service}}\t{{.Image}}\t{{.Status}}' $LB ${NODES[*]}"
  fi
  note "Nodos del clúster RabbitMQ"
  run "docker compose exec -T $(mq_node) rabbitmqctl -q cluster_status"
  note "Colas de la topología: tipo y réplicas"
  if [[ "$PHASE" == "antes" ]]; then
    run "docker compose exec -T rabbitmq rabbitmqctl -q list_queues name type durable messages"
  else
    run "docker compose exec -T $(mq_node) rabbitmqctl -q list_queues name type leader members online"
    note "Balanceador: nodos detrás de rabbitmq:5672 y conexiones de los servicios en cada uno (Active/Active)"
    printf '$ docker compose exec -T rabbitmq-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
    haproxy_status
    printf '\n'
  fi
} >"$D/01-topologia.txt"
echo "01 listo"
fi

if want 02; then
# --- 02 Caída de un nodo durante tráfico ----------------------------------------------------
PROBE_QUEUE="cluster.probe.$(date +%s)"
QUEUE_TYPE=quorum
[[ "$PHASE" == "antes" ]] && QUEUE_TYPE=classic
PROBE_OUT=$(mktemp)
{
  note "Sonda: $PROBE_SECONDS s a 20 mensajes/s en la cola $PROBE_QUEUE ($QUEUE_TYPE), por RABBITMQ_URL"
  printf '$ docker compose exec -T lobby-manager python - --seconds %s --queue %s --queue-type %s --purge < scripts/p4-cluster-probe.py &\n\n' \
    "$PROBE_SECONDS" "$PROBE_QUEUE" "$QUEUE_TYPE"
  docker compose exec -T lobby-manager python - --seconds "$PROBE_SECONDS" --queue "$PROBE_QUEUE" \
    --queue-type "$QUEUE_TYPE" --purge <scripts/p4-cluster-probe.py >"$PROBE_OUT" 2>&1 &
  probe_pid=$!
  sleep 5
  if [[ "$PHASE" == "antes" ]]; then
    victim=rabbitmq
  else
    note "Líder de cada cola y nodo de cada conexión (la cola de prueba nace con líder en el nodo del publicador)"
    printf '$ docker compose exec -T rabbitmq-1 rabbitmqctl -q list_queues name leader online\n'
    queues_now "$PROBE_QUEUE"
    printf '\n$ connections_by_node  # GET http://rabbitmq:15672/api/connections, ver scripts/p4-cluster-evidence.sh\n'
    connections_by_node
    printf '\n'
    victim=$(connections_by_node | awk '$2=="p4-probe-publisher" {sub(/^rabbit@/, "", $1); print $1; exit}')
    [[ -z "$victim" ]] && victim=$(ctl list_queues name leader | awk -v q="$PROBE_QUEUE" '$1==q {sub(/^rabbit@/, "", $2); print $2}')
    [[ -z "$victim" ]] && victim=rabbitmq-1
    note "Peor caso: $victim tiene el líder de $PROBE_QUEUE y la conexión del publicador. Ese es el nodo que cae"
    printf '\n'
  fi
  sleep $((FAIL_AT - 5))
  note "t=${FAIL_AT}s · caída abrupta de $victim (SIGKILL, sin apagado ordenado)"
  run "docker compose kill -s SIGKILL $victim"
  sleep 6
  note "t=$((FAIL_AT + 6))s · estado con $victim caído"
  if [[ "$PHASE" == "antes" ]]; then
    run "docker compose ps -a --format '{{.Service}}\t{{.Status}}' rabbitmq"
  else
    run "docker compose ps -a --format '{{.Service}}\t{{.Status}}' ${NODES[*]}"
    printf '$ docker compose exec -T rabbitmq-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
    haproxy_status
    printf '\n'
    printf '$ docker compose exec -T rabbitmq-1 rabbitmqctl -q list_queues name leader online\n'
    queues_now "$PROBE_QUEUE"
    printf '\n$ connections_by_node\n'
    connections_by_node
    printf '\n'
  fi
  sleep $((DOWN_FOR - 6))
  note "t=$((FAIL_AT + DOWN_FOR))s · $victim vuelve"
  run "docker start \$(docker compose ps -aq $victim)"
  wait "$probe_pid"
  note "Resultado de la sonda (tiempos en segundos desde el inicio; hueco = más de 1 s sin confirmaciones o sin entregas)"
  cat "$PROBE_OUT"
  printf '\n'
  note "Logs de los consumidores del sistema durante la caída"
  run "docker compose logs --since 3m --no-log-prefix lobby-manager ratings-service 2>&1 | grep -E 'RabbitMQ' | tail -8"
} >"$D/02-caida-nodo.txt"
rm -f "$PROBE_OUT"
echo "02 listo (nodo caído: $victim)"
docker compose up -d --wait "$victim" >/dev/null 2>&1
fi

if want 03; then
# --- 03 Flujo real del sistema con un nodo caído --------------------------------------------
{
  SUFFIX=$(openssl rand -hex 4)
  PASSWORD="p4-cluster-$SUFFIX"
  res=$(api POST /auth/register "" "{\"username\":\"p4a_$SUFFIX\",\"password\":\"$PASSWORD\"}")
  TOKEN_A=$(body_of "$res" | field token)
  ACCOUNT_A=$(body_of "$res" | grep -o '"account":{[^}]*}' | field id)
  res=$(api POST /auth/register "" "{\"username\":\"p4b_$SUFFIX\",\"password\":\"$PASSWORD\"}")
  TOKEN_B=$(body_of "$res" | field token)
  res=$(api POST /api/lobbies "$TOKEN_A" '{"mode":"CHAMELEON"}')
  LOBBY=$(body_of "$res" | grep -o '"id":"l_[^"]*"' | cut -d'"' -f4)
  CODE=$(body_of "$res" | field code)
  api POST /api/lobbies/join "$TOKEN_B" "{\"code\":\"$CODE\"}" >/dev/null
  res=$(api POST "/api/lobbies/$LOBBY/start" "$TOKEN_A")
  GAME=$(body_of "$res" | field gameId)
  PA=$(body_of "$(api GET /api/session "$TOKEN_A")" | grep -o '"id":"p_[^"]*"' | head -1 | cut -d'"' -f4)
  PB=$(body_of "$(api GET /api/session "$TOKEN_B")" | grep -o '"id":"p_[^"]*"' | head -1 | cut -d'"' -f4)
  BODY="{\"gameId\":\"$GAME\",\"lobbyId\":\"$LOBBY\",\"mode\":\"CHAMELEON\",\"winnerId\":\"$PA\",\"winners\":[\"$PA\"],\"endReason\":\"all_colors\",\"standings\":[{\"player\":\"$PA\",\"colors\":8,\"rank\":1},{\"player\":\"$PB\",\"colors\":5,\"rank\":2}]}"
  note "Partida $GAME (sala $LOBBY) entre dos cuentas, iniciada por la API pública"
  if [[ "$PHASE" == "antes" ]]; then
    victim=rabbitmq
  else
    victim=$(ctl list_queues name leader | awk '$1=="lobby.game-ended" {sub(/^rabbit@/, "", $2); print $2}')
    [[ -z "$victim" ]] && victim=rabbitmq-1
    note "El líder de lobby.game-ended está en $victim"
  fi
  note "Caída abrupta de $victim antes de que termine la partida; vuelve a los $DOWN_FOR s, como en 02"
  run "docker compose kill -s SIGKILL $victim"
  (sleep "$DOWN_FOR"; docker start "$(docker compose ps -aq "$victim")" >/dev/null 2>&1) &
  restart_pid=$!
  sleep 5
  note "t=5s · fin de la partida: se publica game.ended como lo hace game-logic"
  t0=$(date +%s.%N)
  printf '$ publish_game_ended  # ver scripts/p4-cluster-evidence.sh\n'
  publish_game_ended "$BODY"
  printf '\n'
  recorded="" rating=""
  for _ in $(seq 1 30); do
    recorded=$(body_of "$(api GET "/api/lobbies/$LOBBY" "$TOKEN_A")" | field status)
    rating=$(body_of "$(api GET "/api/ratings/players/$ACCOUNT_A")" | grep -o '"rating":[0-9]*' | cut -d: -f2)
    [[ "$recorded" == "CLOSED" && -n "$rating" ]] && break
    sleep 0.5
  done
  t1=$(date +%s.%N)
  note "Resultado que ve el jugador"
  printf '$ curl %s/api/lobbies/%s  -> status\n%s\n\n' "$BASE_URL" "$LOBBY" "${recorded:-sin respuesta}"
  printf '$ curl %s/api/ratings/players/%s  -> rating\n%s\n\n' "$BASE_URL" "$ACCOUNT_A" "${rating:-sin puntaje (la partida no llegó a Ratings)}"
  if [[ "$recorded" == "CLOSED" && -n "$rating" ]]; then
    printf '# Tiempo desde el fin de la partida hasta ver la sala cerrada y el puntaje: %.1f s\n\n' "$(echo "$t1 - $t0" | bc)"
  else
    printf '# %.1f s después del fin de la partida el resultado no había llegado al Lobby ni a Ratings\n\n' "$(echo "$t1 - $t0" | bc)"
  fi
  wait "$restart_pid"
  note "$victim volvió"
  run "docker compose ps -a --format '{{.Service}}\t{{.Status}}' $victim"
} >"$D/03-flujo-resultado.txt"
docker compose up -d --wait "$victim" >/dev/null 2>&1
echo "03 listo"
fi

[[ "$PHASE" == "antes" ]] && exit 0

if want 04; then
# --- 04 Reincorporación ---------------------------------------------------------------------
{
  note "El nodo que cayó vuelve al clúster sin intervención manual"
  run "docker compose ps --format '{{.Service}}\t{{.Status}}' $LB ${NODES[*]}"
  run "docker compose exec -T rabbitmq-1 rabbitmqctl -q cluster_status | sed -n '/Running Nodes/,/Versions/p'"
  note "Cada cola quorum vuelve a tener sus 3 réplicas en línea"
  run "docker compose exec -T rabbitmq-1 rabbitmqctl -q list_queues name type leader members online"
  note "Estado Raft de una cola: los 3 miembros con el mismo índice de commit (réplicas al día)"
  printf '# columnas: nodo, estado Raft, membresía, último índice del log, último escrito, último aplicado, índice de commit, índice del snapshot, término, versión\n'
  run "docker compose exec -T rabbitmq-1 rabbitmq-queues -q quorum_status lobby.game-ended --formatter table --no-table-headers"
  note "El balanceador vuelve a enviar conexiones al nodo"
  printf '$ docker compose exec -T rabbitmq-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
  haproxy_status
  printf '\n'
} >"$D/04-reincorporacion.txt"
echo "04 listo"
fi

if want 05; then
# --- 05 Seguridad ---------------------------------------------------------------------------
{
  note "Ningún contenedor del broker publica puertos en el host"
  run "docker compose ps --format '{{.Service}}\t{{.Ports}}' $LB ${NODES[*]}"
  note "Las redes del broker siguen siendo solo messaging (internal: true)"
  for s in "$LB" "${NODES[@]}"; do
    run "docker inspect -f '{{range \$k, \$v := .NetworkSettings.Networks}}{{\$k}} {{end}}' \$(docker compose ps -q $s)"
  done
  note "frontend (red services) no resuelve los nodos ni el balanceador (escenario 3)"
  run "docker compose exec -T frontend node -e 'for (const h of [\"rabbitmq\",\"rabbitmq-1\",\"rabbitmq-2\",\"rabbitmq-3\"]) require(\"dns\").lookup(h, e => console.log(h, e ? \"bloqueado\" : \"alcanzable\"))'"
  note "El broker no está en el gateway: ninguna ruta pública lleva a él (escenario 2)"
  run "curl -s --cacert $CA_CERT -o /dev/null -w '%{http_code}\n' $BASE_URL/api/rabbitmq/ ; curl -s --cacert $CA_CERT -o /dev/null -w '%{http_code}\n' $BASE_URL/stats"
  note "La cookie de Erlang llega como secreto, no como variable de entorno"
  run "docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' \$(docker compose ps -q rabbitmq-1) | grep -ci cookie"
  run "docker compose exec -T rabbitmq-1 stat -c '%n %U %a' /run/secrets/rabbitmq_erlang_cookie /var/lib/rabbitmq/.erlang.cookie"
  note "Solo los nodos montan la cookie; los clientes no la reciben"
  for s in "$LB" lobby-manager game-logic ratings-service; do
    run "docker inspect -f '{{range .Mounts}}{{.Destination}} {{end}}' \$(docker compose ps -q $s) | tr ' ' '\n' | grep -c erlang_cookie"
  done
  note "El balanceador corre endurecido como el proxy: disco de solo lectura y sin capacidades"
  run "docker inspect -f 'read_only={{.HostConfig.ReadonlyRootfs}} cap_drop={{.HostConfig.CapDrop}} security_opt={{.HostConfig.SecurityOpt}}' \$(docker compose ps -q $LB)"
  run "docker compose exec -T $LB id"
} >"$D/05-seguridad.txt"
echo "05 listo"
fi

if want 06; then
# --- 06 Límite: sin mayoría no hay servicio ---------------------------------------------------
# Con 3 nodos el clúster tolera 1 caído. Con 2 caídos el que queda está en minoría: se pausa
# (pause_minority) y deja de aceptar mensajes en lugar de confirmar algo que no podría replicar.
{
  note "Caen 2 de los 3 nodos (rabbitmq-2 y rabbitmq-3)"
  run "docker compose kill -s SIGKILL rabbitmq-2 rabbitmq-3"
  sleep 12
  note "rabbitmq-1 queda solo, en minoría, y se pausa"
  run "docker compose exec -T rabbitmq-1 rabbitmq-diagnostics -q check_running"
  printf '$ docker compose exec -T rabbitmq-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
  haproxy_status
  printf '\n'
  run "docker compose exec -T rabbitmq-lb wget -q -S -O /dev/null http://127.0.0.1:8404/healthz 2>&1 | head -1"
  note "El publicador no consigue conexión ni confirmación: lo sabe y reintenta, no da nada por entregado"
  printf '$ publish_game_ended  # mensaje de prueba con un gameId que no existe\n'
  publish_game_ended '{"gameId":"g_sin_quorum","lobbyId":"l_sin_quorum","mode":"CLASSIC","winners":[],"endReason":"completed","standings":[]}' 3
  printf '\n'
  note "Vuelven los 2 nodos: el clúster recupera la mayoría y rabbitmq-1 se reanuda solo"
  run "docker start \$(docker compose ps -aq rabbitmq-2) \$(docker compose ps -aq rabbitmq-3)"
} >"$D/06-sin-mayoria.txt"
docker compose up -d --wait rabbitmq-1 rabbitmq-2 rabbitmq-3 rabbitmq-lb >/dev/null 2>&1
{
  run "docker compose exec -T rabbitmq-1 rabbitmqctl -q cluster_status | sed -n '/Running Nodes/,/Versions/p'"
  run "docker compose exec -T rabbitmq-1 rabbitmqctl -q list_queues name type online messages"
  printf '$ docker compose exec -T rabbitmq-lb wget -qO- http://127.0.0.1:8404/stats\\;csv\n'
  haproxy_status
} >>"$D/06-sin-mayoria.txt"
echo "06 listo"
fi
