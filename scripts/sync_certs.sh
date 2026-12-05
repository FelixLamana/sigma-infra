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

SIGMA_LAN_IP="${SIGMA_LAN_IP:-$(hostname -I | awk '{print $1}')}"
SIGMA_DOMAIN="${SIGMA_DOMAIN:-$SIGMA_LAN_IP}"
SIGMA_CENTRO="${SIGMA_CENTRO:-Proyecto SIGMA}"

mkdir -p "$CERT_DIR"

# 1. Construir lista SAN (soporta acceso por IP LAN y/o dominio local)
SAN_ITEMS=("DNS:localhost" "IP:127.0.0.1")
if [[ -n "$SIGMA_LAN_IP" ]]; then
  SAN_ITEMS+=("IP:${SIGMA_LAN_IP}")
fi
if [[ -n "$SIGMA_DOMAIN" && "$SIGMA_DOMAIN" != "$SIGMA_LAN_IP" ]]; then
  if [[ "$SIGMA_DOMAIN" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    SAN_ITEMS+=("IP:${SIGMA_DOMAIN}")
  else
    SAN_ITEMS+=("DNS:${SIGMA_DOMAIN}")
  fi
fi
SAN_LIST="$(IFS=,; echo "${SAN_ITEMS[*]}")"

# 2. Crear CA raíz local de SIGMA una sola vez (10 años, RSA 2048 para handshake rápido en ESP32)
if [[ ! -f "${CERT_DIR}/ca.crt" || ! -f "${CERT_DIR}/ca.key" ]]; then
  echo "[TLS] Generando Autoridad Certificadora (CA) local de SIGMA (válida 10 años)..."
  openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
    -keyout "${CERT_DIR}/ca.key" \
    -out "${CERT_DIR}/ca.crt" \
    -subj "/CN=Proyecto SIGMA Local CA/O=${SIGMA_CENTRO}" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    >/dev/null 2>&1

  chown 1883:1883 "${CERT_DIR}/ca.crt" "${CERT_DIR}/ca.key"
  chmod 0644 "${CERT_DIR}/ca.crt"
  chmod 0600 "${CERT_DIR}/ca.key"
fi

# 3. Comprobar si hace falta emitir o renovar el certificado de servidor
REGENERAR=0
if [[ ! -f "${CERT_DIR}/server.crt" || ! -f "${CERT_DIR}/server.key" ]]; then
  REGENERAR=1
elif ! openssl x509 -in "${CERT_DIR}/server.crt" -noout -checkend 2592000 >/dev/null 2>&1; then
  echo "[TLS] El certificado expira en menos de 30 días. Renovando..."
  REGENERAR=1
elif [[ ! -f "${CERT_DIR}/.san_list" ]] || [[ "$(cat "${CERT_DIR}/.san_list")" != "$SAN_LIST" ]]; then
  echo "[TLS] Cambio detectado en IP/Dominio (${SAN_LIST}). Regenerando certificado..."
  REGENERAR=1
fi

if [[ "$REGENERAR" -eq 1 ]]; then
  TMP_CRT="$(mktemp)"
  TMP_KEY="$(mktemp)"
  TMP_CSR="$(mktemp)"
  TMP_EXT="$(mktemp)"
  trap 'rm -f "$TMP_CRT" "$TMP_KEY" "$TMP_CSR" "$TMP_EXT"' EXIT

  cat <<EOF > "$TMP_EXT"
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=${SAN_LIST}
EOF

  openssl req -new -newkey rsa:2048 -nodes \
    -keyout "$TMP_KEY" \
    -out "$TMP_CSR" \
    -subj "/CN=${SIGMA_DOMAIN}/O=${SIGMA_CENTRO}" \
    >/dev/null 2>&1

  openssl x509 -req -in "$TMP_CSR" \
    -CA "${CERT_DIR}/ca.crt" \
    -CAkey "${CERT_DIR}/ca.key" \
    -CAcreateserial \
    -out "$TMP_CRT" \
    -days 825 -sha256 \
    -extfile "$TMP_EXT" \
    >/dev/null 2>&1

  install -m 0644 "$TMP_CRT" "${CERT_DIR}/server.crt"
  install -m 0600 "$TMP_KEY" "${CERT_DIR}/server.key"
  chown 1883:1883 "${CERT_DIR}/server.crt" "${CERT_DIR}/server.key"
  printf '%s' "$SAN_LIST" > "${CERT_DIR}/.san_list"
  chmod 0644 "${CERT_DIR}/.san_list"

  echo "[TLS] Certificado de servidor emitido (825 días) para: ${SAN_LIST}"

  if docker ps --format '{{.Names}}' | grep -qx 'sigma_mosquitto'; then
    docker restart sigma_mosquitto >/dev/null
    echo "[TLS] Contenedor sigma_mosquitto reiniciado con el nuevo certificado."
  fi

  if docker ps --format '{{.Names}}' | grep -qx 'sigma_caddy'; then
    docker restart sigma_caddy >/dev/null
    echo "[TLS] Contenedor sigma_caddy reiniciado con el nuevo certificado."
  fi
else
  echo "[TLS] Certificados locales vigentes sin cambios (${SAN_LIST})."
fi
