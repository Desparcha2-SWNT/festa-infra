#!/bin/sh
# Carga la topología de RabbitMQ y crea un usuario por servicio con permisos mínimos.
#
# Antes todos los servicios usaban el usuario administrador: con la credencial de cualquiera se podía
# publicar en el exchange de otro dominio (un merchant.verified o un order.approved falsos) o leer su cola.
# Ahora cada servicio tiene su propio usuario:
#   configure: ninguno. La topología la carga este script con el administrador, no los servicios.
#   write:     su exchange de dominio y amq.default. Los reintentos van a su cola .retry por el exchange
#              por defecto; un mensaje metido así en otra cola llega con el exchange vacío y el consumidor
#              lo rechaza, salvo que traiga el origen firmado con HMAC (x-origin-signature).
#   read:      su cola inbox.
#
# Variables:
#   RABBITMQ_API              http://host:15672 (API de gestión)
#   RABBITMQ_ADMIN_USER       usuario administrador (el que crea el broker)
#   RABBITMQ_ADMIN_PASSWORD
#   DEFINITIONS_FILE          contracts/rabbitmq/definitions.json
#   RABBITMQ_<SERVICIO>_PASSWORD  una por servicio: AUTH USER EVENT BOOKING PAYMENT AI ANALYTICS NOTIFICATION
#                                 (solo letras y números, 16 caracteres o más; las genera gen-secrets.sh)
set -eu

api="${RABBITMQ_API:-http://127.0.0.1:15672}"

# El cuerpo va por stdin (@-) y la credencial del administrador en un archivo de configuración de curl,
# así ninguna contraseña queda en la línea de comandos (visible en la lista de procesos).
cfg="$(mktemp)"
trap 'rm -f "$cfg"' EXIT
printf 'user = "%s:%s"\n' "$RABBITMQ_ADMIN_USER" "$RABBITMQ_ADMIN_PASSWORD" > "$cfg"
call() { # método ruta; el cuerpo llega por stdin
  curl -sf --retry 10 --retry-all-errors --retry-delay 5 -K "$cfg" -H 'content-type: application/json' \
    -X "$1" "$api$2" --data-binary @- >/dev/null
}

call POST /api/definitions < "$DEFINITIONS_FILE"
echo "topologia cargada"

# servicio:exchange que publica (vacío si no publica en ninguno)
for entry in \
  auth:festa.auth user:festa.user event:festa.event booking:festa.booking payment:festa.payment \
  ai:festa.ai analytics: notification:festa.notification; do
  svc="${entry%%:*}"
  exchange="${entry#*:}"
  var="RABBITMQ_$(echo "$svc" | tr '[:lower:]' '[:upper:]')_PASSWORD"
  eval "password=\${$var:-}"
  case "$password" in
    *[!A-Za-z0-9]* | '') echo "$var falta o tiene caracteres que no son letras ni números" >&2; exit 1 ;;
  esac
  if [ "${#password}" -lt 16 ]; then
    echo "$var tiene menos de 16 caracteres" >&2
    exit 1
  fi
  name="${svc}-service"
  # En JSON, el punto escapado de la regex se escribe \\. (barra invertida doble).
  if [ -n "$exchange" ]; then
    write="^($(printf '%s' "$exchange" | sed 's/\./\\\\./g')|amq\\\\.default)\$"
  else
    write='^amq\\.default$'
  fi
  read="^${name}\\\\.inbox\$"
  printf '{"password":"%s","tags":""}' "$password" | call PUT "/api/users/${name}"
  printf '{"configure":"^$","write":"%s","read":"%s"}' "$write" "$read" | call PUT "/api/permissions/%2F/${name}"
  echo "usuario ${name}: write ${write} read ${read}"
done
