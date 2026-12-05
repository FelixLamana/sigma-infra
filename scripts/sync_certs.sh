#!/usr/bin/env bash
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${BASE_DIR}/.env"
CERT_DIR="${BASE_DIR}/mosquitto/certs"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "[ERROR] No existe ${ENV_FILE}" >&2
  exit 1
fi

# shellcheck disable=SC1090
source "$ENV_FILE"

CADDY_CERT_PATH="/data/caddy/certificates/acme-v02.api.letsencrypt.org-directory/${SIGMA_DOMAIN}/${SIGMA_DOMAIN}.crt"
CADDY_KEY_PATH="/data/caddy/certificates/acme-v02.api.letsencrypt.org-directory/${SIGMA_DOMAIN}/${SIGMA_DOMAIN}.key"

mkdir -p "$CERT_DIR"
TMP_CRT="$(mktemp)"
TMP_KEY="$(mktemp)"
trap 'rm -f "$TMP_CRT" "$TMP_KEY"' EXIT

docker cp "sigma_caddy:${CADDY_CERT_PATH}" "$TMP_CRT"
docker cp "sigma_caddy:${CADDY_KEY_PATH}" "$TMP_KEY"

NUEVO_HASH="$(sha256sum "$TMP_CRT" "$TMP_KEY" | sha256sum | awk '{print $1}')"
ACTUAL_HASH=""
if [[ -f "${CERT_DIR}/server.crt" && -f "${CERT_DIR}/server.key" ]]; then
  ACTUAL_HASH="$(sha256sum "${CERT_DIR}/server.crt" "${CERT_DIR}/server.key" | sha256sum | awk '{print $1}')"
fi

if [[ "$NUEVO_HASH" != "$ACTUAL_HASH" ]]; then
  install -m 0644 "$TMP_CRT" "${CERT_DIR}/server.crt"
  install -m 0600 "$TMP_KEY" "${CERT_DIR}/server.key"
  chown 1883:1883 "${CERT_DIR}/server.crt" "${CERT_DIR}/server.key"
  echo "[TLS] Certificados actualizados para ${SIGMA_DOMAIN} (UID 1883)."

  if docker ps --format '{{.Names}}' | grep -qx 'sigma_mosquitto'; then
    docker restart sigma_mosquitto >/dev/null
    echo "[TLS] Contenedor sigma_mosquitto reiniciado con el nuevo certificado."
  fi
else
  echo "[TLS] Certificados sin cambios para ${SIGMA_DOMAIN}."
fi
