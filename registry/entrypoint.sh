#!/bin/sh
# Arranque de bololo_registry (Consul, un solo servidor). Diseño: docs/p4/service-discovery.md.
#
# El registro no guarda nada en disco: al reiniciar nace vacío, este script vuelve a crear los
# permisos y las réplicas se registran solas otra vez (app/registry.py de cada servicio).
#
# Permisos (ACL con default_policy = deny):
#   anónimo                  solo leer el catálogo (lobby-lb por DNS, frontend por HTTP)
#   token de cada servicio   registrar y borrar instancias de ese servicio y de ningún otro
#   token de administración  no sale de este contenedor
set -eu

SECRETS=/run/secrets
for name in registry_management registry_lobby registry_ratings registry_ratings_read; do
  if [ ! -s "$SECRETS/$name" ]; then
    echo "ERROR: falta el secreto $SECRETS/$name (lo genera el servicio init)" >&2
    exit 1
  fi
done

umask 077
rm -f /tmp/ready
management="$(cat "$SECRETS/registry_management")"
printf '{"acl":{"tokens":{"initial_management":"%s","agent":"%s"}}}' "$management" "$management" >/tmp/management.json

(
  export CONSUL_HTTP_TOKEN="$management"
  until consul acl policy list >/dev/null 2>&1; do sleep 0.5; done

  consul acl policy create -name discovery \
    -rules 'service_prefix "" { policy = "read" } node_prefix "" { policy = "read" }' >/dev/null
  consul acl token update -accessor-id 00000000-0000-0000-0000-000000000002 \
    -append-policy-name discovery >/dev/null

  for pair in lobby:lobby-manager ratings:ratings-service ratings_read:ratings-read; do
    service="${pair#*:}"
    consul acl policy create -name "register-$service" \
      -rules "service \"$service\" { policy = \"write\" }" >/dev/null
    consul acl token create -description "Registro de $service" \
      -policy-name "register-$service" -secret "$(cat "$SECRETS/registry_${pair%%:*}")" >/dev/null
  done
  touch /tmp/ready
  echo "Permisos del registro listos"
) &

exec consul agent -config-file=/etc/consul/consul.hcl -config-file=/tmp/management.json
