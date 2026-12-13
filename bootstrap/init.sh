#!/usr/bin/env bash
# Prepara los archivos que el stack necesita y que no se versionan (.gitignore):
#   secrets/jwt/*.pem            claves RS256 de los JWT  (scripts/gen-jwt-keys.sh)
#   api-gateway/certs/bololo.*   certificado TLS del borde (scripts/gen-certs.sh)
#   secrets/rabbitmq/erlang.cookie  cookie compartida por los nodos del clúster de RabbitMQ
#   secrets/registry/*.token     tokens de Consul: administración y registro de cada servicio
#   secrets/ratings-db/*.password  usuarios de replicación y de solo lectura de bololo_ratings_db
# Corre como servicio "init" antes que reverse-proxy, auth, lobby-manager, game-logic y
# los nodos rabbitmq-1..3.
# Si los archivos ya existen no cambia nada, así que se puede ejecutar en cada "up".
set -euo pipefail
cd /repo

KEYS=(secrets/jwt/session-private.pem secrets/jwt/session-public.pem
      secrets/jwt/game-private.pem secrets/jwt/game-public.pem)
CERTS=(api-gateway/certs/bololo.crt api-gateway/certs/bololo.key)
COOKIE=secrets/rabbitmq/erlang.cookie
REGISTRY_TOKENS=(secrets/registry/management.token secrets/registry/lobby.token
                 secrets/registry/ratings.token secrets/registry/ratings_read.token)
RATINGS_DB_PASSWORDS=(secrets/ratings-db/replication.password secrets/ratings-db/reader.password)

# Si el stack arrancó alguna vez sin estos archivos, Docker creó en su lugar carpetas
# vacías con el mismo nombre, y los contenedores fallan con "is a directory".
for f in "${KEYS[@]}" "${CERTS[@]}" "$COOKIE" "${REGISTRY_TOKENS[@]}" "${RATINGS_DB_PASSWORDS[@]}"; do
  if [[ -d $f ]]; then
    if rmdir "$f" 2>/dev/null; then
      echo "Carpeta vacía eliminada: $f"
    else
      echo "ERROR: $f es una carpeta con contenido en lugar de un archivo. Bórrala a mano." >&2
      exit 1
    fi
  fi
done

# Verdadero si alguno de los archivos falta o está vacío.
missing() {
  local f
  for f in "$@"; do [[ -s $f ]] || return 0; done
  return 1
}

created=false
if missing "${KEYS[@]}"; then
  ROOT=/repo bash scripts/gen-jwt-keys.sh
  created=true
else
  echo "Claves de los JWT: ya existen"
fi

if missing "${CERTS[@]}"; then
  ROOT=/repo bash scripts/gen-certs.sh >/dev/null
  echo "Certificado TLS generado: api-gateway/certs/bololo.crt (CA local: api-gateway/ca/bololo-dev-ca.crt)"
  echo "Para que el navegador no advierta, confía en la CA una vez en este equipo:"
  echo "  Windows:       certutil -user -addstore Root api-gateway\\ca\\bololo-dev-ca.crt"
  echo "  Git Bash/macOS: ./scripts/gen-certs.sh --trust   (y luego: docker compose restart reverse-proxy)"
  created=true
else
  echo "Certificado TLS: ya existe"
fi

# Cookie de Erlang del clúster de RabbitMQ (docs/p4/cluster_tested.md): 64 caracteres hexadecimales
# aleatorios. Los tres nodos la reciben como Docker secret; quien no la tenga no puede unirse
# al clúster ni administrarlo con rabbitmqctl. Sin salto de línea final y solo para el dueño.
if missing "$COOKIE"; then
  mkdir -p "$(dirname "$COOKIE")"
  (umask 077 && openssl rand -hex 32 | tr -d '\n' >"$COOKIE")
  echo "Cookie de Erlang del clúster de RabbitMQ generada: $COOKIE"
  created=true
else
  echo "Cookie de Erlang del clúster de RabbitMQ: ya existe"
fi

# Tokens de bololo_registry (docs/p4/service-discovery.md): UUID aleatorios. Cada servicio monta solo
# el suyo, que no sirve para registrar instancias de otro. Los leen usuarios sin privilegios, así que
# quedan en 644 y es la carpeta (700) la que impide leerlos desde otra cuenta de esta máquina.
if missing "${REGISTRY_TOKENS[@]}"; then
  mkdir -p secrets/registry
  chmod 700 secrets/registry
  for f in "${REGISTRY_TOKENS[@]}"; do
    [[ -s $f ]] || tr -d '\n' </proc/sys/kernel/random/uuid >"$f"
    chmod 644 "$f"
  done
  echo "Tokens del registro de servicios generados: secrets/registry/"
  created=true
else
  echo "Tokens del registro de servicios: ya existen"
fi

# Contraseñas de los usuarios de replicación y de solo lectura de bololo_ratings_db
# (docs/p4/replication.md). ratings-read corre sin privilegios: mismos permisos que los tokens.
if missing "${RATINGS_DB_PASSWORDS[@]}"; then
  mkdir -p secrets/ratings-db
  chmod 700 secrets/ratings-db
  for f in "${RATINGS_DB_PASSWORDS[@]}"; do
    [[ -s $f ]] || openssl rand -hex 32 | tr -d '\n' >"$f"
    chmod 644 "$f"
  done
  echo "Contraseñas de la replicación de Ratings generadas: secrets/ratings-db/"
  created=true
else
  echo "Contraseñas de la replicación de Ratings: ya existen"
fi

# En Linux el contenedor escribe como root: devuelve los archivos al dueño del repositorio
# para que pueda rotarlos sin sudo. En Docker Desktop (Windows, macOS) no hace falta.
owner=$(stat -c '%u:%g' scripts)
if $created && [[ $owner != 0:0 ]]; then
  chown -R "$owner" secrets api-gateway/certs api-gateway/ca 2>/dev/null || true
fi
