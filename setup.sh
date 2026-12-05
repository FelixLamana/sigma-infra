#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "[ERROR] Ejecuta el instalador con sudo: sudo ./setup.sh" >&2
  exit 1
fi

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$BASE_DIR"

gen_secret() {
  openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 24
}

echo "============================================================"
echo "  PROYECTO SIGMA - Instalador de Infraestructura Local (OE1)"
echo "============================================================"

# 1. Comprobar/Instalar Docker y Compose v2
if ! command -v docker >/dev/null 2>&1; then
  echo "[1/7] Docker no detectado. Instalando Docker Engine..."
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg openssl
  curl -fsSL https://get.docker.com | sh
fi
docker compose version >/dev/null

# 2. Configurar .env de forma idempotente
if [[ -f ".env" ]]; then
  echo "[2/7] Archivo .env detectado: se conservan las credenciales existentes."
  # shellcheck disable=SC1091
  source ".env"
  SIGMA_CENTRO="${SIGMA_CENTRO:-Centro Educativo SIGMA}"
  NUM_NODOS="${NUM_NODOS:-10}"
else
  echo "[2/7] Configuración inicial del centro educativo:"
  read -rp "  Nombre del centro [Jesuitas Rioja]: " SIGMA_CENTRO
  SIGMA_CENTRO="${SIGMA_CENTRO:-Jesuitas Rioja}"

  read -rp "  Dominio público (ej. jesuitasrioja.ddns.net): " SIGMA_DOMAIN
  while [[ -z "$SIGMA_DOMAIN" ]]; do
    read -rp "  El dominio no puede estar vacío: " SIGMA_DOMAIN
  done

  read -rp "  Email para avisos Let's Encrypt [admin@jesuitasrioja.es]: " ADMIN_EMAIL
  ADMIN_EMAIL="${ADMIN_EMAIL:-admin@jesuitasrioja.es}"

  read -rp "  Número inicial de nodos a crear [10]: " NUM_NODOS
  NUM_NODOS="${NUM_NODOS:-10}"

  POSTGRES_PASSWORD="$(gen_secret)"
  MQTT_INGESTOR_PASSWORD="$(gen_secret)"
  GF_ADMIN_PASSWORD="$(gen_secret)"

  cat <<EOF > ".env"
SIGMA_CENTRO="${SIGMA_CENTRO}"
SIGMA_DOMAIN=${SIGMA_DOMAIN}
ADMIN_EMAIL=${ADMIN_EMAIL}
TZ=Europe/Madrid
NUM_NODOS=${NUM_NODOS}

POSTGRES_DB=sigma
POSTGRES_USER=sigma_admin
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}

MQTT_INGESTOR_USER=sigma_ingestor
MQTT_INGESTOR_PASSWORD=${MQTT_INGESTOR_PASSWORD}

GF_ADMIN_USER=admin_sigma
GF_ADMIN_PASSWORD=${GF_ADMIN_PASSWORD}
EOF
  chmod 600 ".env"
  # shellcheck disable=SC1091
  source ".env"
  echo "  -> Archivo .env generado con claves aleatorias (permisos 600)."
fi

# 3. Aprovisionar Mosquitto (passwd + acl.conf) si aún no existe
PASSWD_FILE="${BASE_DIR}/mosquitto/config/passwd"
ACL_FILE="${BASE_DIR}/mosquitto/config/acl.conf"

if [[ ! -f "$PASSWD_FILE" ]]; then
  echo "[3/7] Generando usuarios MQTT, ACLs y credenciales para ${NUM_NODOS} nodos..."

  cat <<EOF > "$ACL_FILE"
# Usuario interno del ingestor Python (lectura de toda la flota)
user ${MQTT_INGESTOR_USER}
topic read sigma/nodos/+/telemetria
topic read sigma/nodos/+/offline
EOF

  docker run --rm --user 0:0 \
    -v "${BASE_DIR}/mosquitto/config:/mosquitto/config" \
    eclipse-mosquitto:2 \
    sh -c "mosquitto_passwd -b -c /mosquitto/config/passwd '${MQTT_INGESTOR_USER}' '${MQTT_INGESTOR_PASSWORD}' && chown 1883:1883 /mosquitto/config/passwd && chmod 0600 /mosquitto/config/passwd"

  : > "${BASE_DIR}/credenciales_nodos.txt"
  chmod 600 "${BASE_DIR}/credenciales_nodos.txt"

  for i in $(seq -w 1 "$NUM_NODOS"); do
    NODE_ID="SIGMA_NODE_${i}"
    MQTT_USER="sigma_node_${i}"
    MQTT_PASS="$(gen_secret)"

    docker run --rm --user 0:0 \
      -v "${BASE_DIR}/mosquitto/config:/mosquitto/config" \
      eclipse-mosquitto:2 \
      sh -c "mosquitto_passwd -b /mosquitto/config/passwd '${MQTT_USER}' '${MQTT_PASS}'"

    cat <<EOF >> "$ACL_FILE"

user ${MQTT_USER}
topic write sigma/nodos/${NODE_ID}/telemetria
topic write sigma/nodos/${NODE_ID}/offline
EOF

    cat <<EOF >> "${BASE_DIR}/credenciales_nodos.txt"
# --- ${NODE_ID} ---
#define SIGMA_NODE_ID "${NODE_ID}"
#define MQTT_USER     "${MQTT_USER}"
#define MQTT_PASS     "${MQTT_PASS}"

EOF
  done

  chown 1883:1883 "$PASSWD_FILE" "$ACL_FILE" "${BASE_DIR}/mosquitto/config/mosquitto.conf"
  chmod 0600 "$PASSWD_FILE"
  chmod 0644 "$ACL_FILE" "${BASE_DIR}/mosquitto/config/mosquitto.conf"
else
  echo "[3/7] Fichero passwd existente detectado: se conservan usuarios y ACLs actuales."
fi

# 4. Bootstrap TLS con Caddy
echo "[4/7] Levantando Caddy para emitir/verificar certificado Let's Encrypt (${SIGMA_DOMAIN})..."
docker compose up -d caddy

CADDY_CERT="/data/caddy/certificates/acme-v02.api.letsencrypt.org-directory/${SIGMA_DOMAIN}/${SIGMA_DOMAIN}.crt"
CERT_LISTO=0
for intento in $(seq 1 30); do
  if docker exec sigma_caddy test -f "$CADDY_CERT" 2>/dev/null; then
    CERT_LISTO=1
    break
  fi
  echo "  Esperando certificado Let's Encrypt (${intento}/30)..."
  sleep 3
done

if [[ "$CERT_LISTO" -ne 1 ]]; then
  echo "[ERROR] Caddy no pudo obtener el certificado para ${SIGMA_DOMAIN}." >&2
  echo "        Comprueba: 1) DNS de ${SIGMA_DOMAIN} apunta a tu IP pública." >&2
  echo "                   2) Puertos 80/TCP y 443/TCP redirigidos en el router a esta VM." >&2
  echo "        Detalle: docker compose logs caddy" >&2
  exit 1
fi

chmod +x "${BASE_DIR}/scripts/sync_certs.sh" "${BASE_DIR}/scripts/nuevo_nodo.sh"
"${BASE_DIR}/scripts/sync_certs.sh"

# 5. Construir ingestor y levantar todo el stack
echo "[5/7] Construyendo ingestor y levantando TimescaleDB, Mosquitto, Ingestor y Grafana..."
docker compose up -d --build

echo "  Esperando a que TimescaleDB esté listo..."
for intento in $(seq 1 30); do
  if docker exec sigma_timescaledb pg_isready -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

# 6. Registrar nodos iniciales en la tabla 'nodos'
echo "[6/7] Registrando los ${NUM_NODOS} nodos iniciales en TimescaleDB..."
for i in $(seq -w 1 "$NUM_NODOS"); do
  NODE_ID="SIGMA_NODE_${i}"
  docker exec -i sigma_timescaledb psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" \
    -v node_id="${NODE_ID}" -v centro="${SIGMA_CENTRO}" <<'SQL' >/dev/null
INSERT INTO nodos (node_id, centro_educativo)
VALUES (:'node_id', :'centro')
ON CONFLICT (node_id) DO NOTHING;
SQL
done

# 7. Programar sincronización periódica de certificados renovados (cron semanal)
echo "[7/7] Configurando renovación automática de certificados para Mosquitto..."
cat <<EOF > /etc/cron.d/sigma-sync-certs
0 4 * * 1 root ${BASE_DIR}/scripts/sync_certs.sh >> /var/log/sigma-certs.log 2>&1
EOF
chmod 644 /etc/cron.d/sigma-sync-certs

echo ""
echo "============================================================"
echo "  DESPLIEGUE PROYECTO SIGMA COMPLETADO"
echo "============================================================"
echo "  Grafana HTTPS : https://${SIGMA_DOMAIN}"
echo "  Usuario Admin : ${GF_ADMIN_USER}"
echo "  Password Admin: ${GF_ADMIN_PASSWORD}"
echo "  Broker MQTTS  : ${SIGMA_DOMAIN}:8883 (TLS 1.2+)"
echo "  Credenciales  : ${BASE_DIR}/credenciales_nodos.txt"
echo "============================================================"
docker compose ps
