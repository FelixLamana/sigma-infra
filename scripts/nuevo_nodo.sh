#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Uso: sudo $0 <NODE_ID> [CENTRO_EDUCATIVO]"
  echo "Ejemplo: sudo $0 SIGMA_NODE_11 \"CPC Sagrado Corazón - Jesuitas\""
  exit 1
fi

if [[ $EUID -ne 0 ]]; then
  echo "[ERROR] Ejecuta este script con sudo." >&2
  exit 1
fi

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${BASE_DIR}/.env"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "[ERROR] No existe ${ENV_FILE}. Ejecuta antes sudo ./setup.sh" >&2
  exit 1
fi

# shellcheck disable=SC1090
source "$ENV_FILE"

NODE_ID="${1^^}"
CENTRO="${2:-${SIGMA_CENTRO:-Centro Educativo SIGMA}}"
MQTT_USER="${NODE_ID,,}"

if [[ ! "$NODE_ID" =~ ^[A-Z0-9_-]{3,32}$ ]]; then
  echo "[ERROR] NODE_ID inválido. Usa solo letras, números, _ o - (ej. SIGMA_NODE_11)." >&2
  exit 1
fi

MQTT_PASS="$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 24)"
ACL_FILE="${BASE_DIR}/mosquitto/config/acl.conf"

# 1. Crear o actualizar usuario en Mosquitto passwd (respetando UID 1883)
docker run --rm --user 0:0 \
  -v "${BASE_DIR}/mosquitto/config:/mosquitto/config" \
  eclipse-mosquitto:2 \
  sh -c "touch /mosquitto/config/passwd && mosquitto_passwd -b /mosquitto/config/passwd '${MQTT_USER}' '${MQTT_PASS}' && chown 1883:1883 /mosquitto/config/passwd && chmod 0600 /mosquitto/config/passwd"

# 2. Añadir regla ACL aislada si no existe
if ! grep -qx "user ${MQTT_USER}" "$ACL_FILE" 2>/dev/null; then
  cat <<EOF >> "$ACL_FILE"

user ${MQTT_USER}
topic write sigma/nodos/${NODE_ID}/telemetria
topic write sigma/nodos/${NODE_ID}/offline
EOF
  chown 1883:1883 "$ACL_FILE"
  chmod 0600 "$ACL_FILE"
fi

# 3. Registrar nodo en TimescaleDB si está levantado
if docker ps --format '{{.Names}}' | grep -qx 'sigma_timescaledb'; then
  docker exec -i sigma_timescaledb psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" \
    -v node_id="${NODE_ID}" -v centro="${CENTRO}" <<'SQL' >/dev/null
INSERT INTO nodos (node_id, centro_educativo)
VALUES (:'node_id', :'centro')
ON CONFLICT (node_id) DO NOTHING;
SQL
fi

# 4. Recargar Mosquitto en caliente sin desconectar los nodos activos
if docker ps --format '{{.Names}}' | grep -qx 'sigma_mosquitto'; then
  docker kill -s HUP sigma_mosquitto >/dev/null
fi

# 5. Guardar registro local (excluido de Git)
{
  echo "# --- ${NODE_ID} (${CENTRO}) ---"
  echo "#define SIGMA_NODE_ID \"${NODE_ID}\""
  echo "#define MQTT_USER     \"${MQTT_USER}\""
  echo "#define MQTT_PASS     \"${MQTT_PASS}\""
  echo ""
} >> "${BASE_DIR}/credenciales_nodos.txt"
chmod 600 "${BASE_DIR}/credenciales_nodos.txt"

echo "========================================================"
echo " Nodo ${NODE_ID} aprovisionado correctamente."
echo " Copia estas líneas en Config.h del ESP32:"
echo "--------------------------------------------------------"
echo "#define SIGMA_NODE_ID \"${NODE_ID}\""
echo "#define MQTT_USER     \"${MQTT_USER}\""
echo "#define MQTT_PASS     \"${MQTT_PASS}\""
echo "========================================================"
