import csv
import io
import json
import logging
import math
import os
import signal
import sys
import time
from datetime import datetime, timezone

import paho.mqtt.client as mqtt
import psycopg
from psycopg_pool import ConnectionPool

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
    stream=sys.stdout,
)
log = logging.getLogger("sigma-ingestor")

MQTT_HOST = os.environ["MQTT_HOST"]
MQTT_PORT = int(os.environ.get("MQTT_PORT", "1883"))
MQTT_USER = os.environ["MQTT_USER"]
MQTT_PASS = os.environ["MQTT_PASSWORD"]

DB_DSN = (
    f"host={os.environ['DB_HOST']} "
    f"port={os.environ.get('DB_PORT', '5432')} "
    f"dbname={os.environ['DB_NAME']} "
    f"user={os.environ['DB_USER']} "
    f"password={os.environ['DB_PASSWORD']}"
)

MIN_VALID_EPOCH = 1700000000  # Noviembre 2023 (alineado con horaSincronizada() en Wifi.h)
MAX_FUTURE_SKEW = 300         # Margen máximo de 5 min hacia el futuro para evitar chunks corruptos

SQL_INSERT = """
INSERT INTO telemetria (
    ts, node_id, ciclo, temperatura, humedad, presion,
    pm1_0, pm2_5, pm4_0, pm10_0, voc_index, nox_index,
    co_ppm, no2_ppm, so2_ppm, h2s_ppm, vsc_ppm,
    ruido_db, uv_index, sen65_status, spec_valido, origen
) VALUES (
    %(ts)s, %(node_id)s, %(ciclo)s, %(temperatura)s, %(humedad)s, %(presion)s,
    %(pm1_0)s, %(pm2_5)s, %(pm4_0)s, %(pm10_0)s, %(voc_index)s, %(nox_index)s,
    %(co_ppm)s, %(no2_ppm)s, %(so2_ppm)s, %(h2s_ppm)s, %(vsc_ppm)s,
    %(ruido_db)s, %(uv_index)s, %(sen65_status)s, %(spec_valido)s, %(origen)s
)
ON CONFLICT (ts, node_id) DO NOTHING;
"""

SQL_CUARENTENA = """
INSERT INTO telemetria_cuarentena (topic, payload, motivo)
VALUES (%s, %s, %s);
"""

pool: ConnectionPool | None = None
detener_servicio = False


def parse_float(val):
    if val in (None, "", "null", "NULL"):
        return None
    f = float(val)
    return f if math.isfinite(f) else None


def guardar_cuarentena(topic: str, payload: str, motivo: str) -> None:
    try:
        with pool.connection() as conn:
            conn.execute(SQL_CUARENTENA, (topic, payload, motivo))
    except Exception as exc:
        log.error("No se pudo guardar en cuarentena (%s): %s | payload=%s", motivo, exc, payload[:300])


def parsear_trama(topic: str, payload: str) -> tuple[dict | None, str | None]:
    partes = topic.split("/")
    if len(partes) != 4 or partes[0] != "sigma" or partes[1] != "nodos":
        return None, "topic_invalido"

    node_id_topic, tipo = partes[2], partes[3]

    try:
        if tipo == "telemetria":
            d = json.loads(payload)
            ts_epoch = int(d["timestamp"])
            origen = "realtime"
            reg = {
                "node_id": str(d["node_id"]).strip(),
                "ciclo": int(d["ciclo"]),
                "temperatura": parse_float(d.get("temperatura")),
                "humedad": parse_float(d.get("humedad")),
                "presion": parse_float(d.get("presion")),
                "pm1_0": parse_float(d.get("pm1_0")),
                "pm2_5": parse_float(d.get("pm2_5")),
                "pm4_0": parse_float(d.get("pm4_0")),
                "pm10_0": parse_float(d.get("pm10_0")),
                "voc_index": parse_float(d.get("voc_index")),
                "nox_index": parse_float(d.get("nox_index")),
                "co_ppm": parse_float(d.get("co_ppm")),
                "no2_ppm": parse_float(d.get("no2_ppm")),
                "so2_ppm": parse_float(d.get("so2_ppm")),
                "h2s_ppm": parse_float(d.get("h2s_ppm")),
                "vsc_ppm": parse_float(d.get("vsc_ppm")),
                "ruido_db": parse_float(d.get("ruido_db")),
                "uv_index": parse_float(d.get("uv_index")),
                "sen65_status": int(d.get("sen65_status", 0)),
                "spec_valido": bool(d.get("spec_valido", False)),
            }
        elif tipo == "offline":
            campos = next(csv.reader(io.StringIO(payload.strip())))
            if len(campos) != 21:
                return None, f"csv_campos_invalidos({len(campos)})"
            ts_epoch = int(campos[0])
            origen = "offline"
            reg = {
                "node_id": campos[1].strip(),
                "ciclo": int(campos[2]),
                "temperatura": parse_float(campos[3]),
                "humedad": parse_float(campos[4]),
                "presion": parse_float(campos[5]),
                "pm1_0": parse_float(campos[6]),
                "pm2_5": parse_float(campos[7]),
                "pm4_0": parse_float(campos[8]),
                "pm10_0": parse_float(campos[9]),
                "voc_index": parse_float(campos[10]),
                "nox_index": parse_float(campos[11]),
                "co_ppm": parse_float(campos[12]),
                "no2_ppm": parse_float(campos[13]),
                "so2_ppm": parse_float(campos[14]),
                "h2s_ppm": parse_float(campos[15]),
                "vsc_ppm": parse_float(campos[16]),
                "ruido_db": parse_float(campos[17]),
                "uv_index": parse_float(campos[18]),
                "sen65_status": int(campos[19]),
                "spec_valido": campos[20].strip() in ("1", "true", "True"),
            }
        else:
            return None, f"tipo_desconocido({tipo})"
    except Exception as exc:
        return None, f"error_parseo: {exc}"

    if reg["node_id"] != node_id_topic:
        return None, f"node_id_mismatch({reg['node_id']}!={node_id_topic})"

    ahora_epoch = int(time.time())
    if ts_epoch > ahora_epoch + MAX_FUTURE_SKEW:
        return None, f"timestamp_futuro({ts_epoch})"

    if ts_epoch < MIN_VALID_EPOCH:
        if origen == "offline":
            return None, f"offline_sin_ntp({ts_epoch})"
        ts_dt = datetime.now(timezone.utc)
    else:
        ts_dt = datetime.fromtimestamp(ts_epoch, tz=timezone.utc)

    reg["ts"] = ts_dt
    reg["origen"] = origen
    return reg, None


def insertar_con_reintento(registro: dict, intentos: int = 3) -> None:
    ultimo_error = None
    for intento in range(1, intentos + 1):
        try:
            with pool.connection() as conn:
                conn.execute(SQL_INSERT, registro)
            return
        except psycopg.OperationalError as exc:
            ultimo_error = exc
            log.warning("Fallo transitorio en TimescaleDB (intento %d/%d): %s", intento, intentos, exc)
            time.sleep(0.5 * intento)
    raise ultimo_error


def on_connect(client, userdata, flags, reason_code, properties):
    if not reason_code.is_failure:
        log.info("Conectado a Mosquitto (%s:%d). Suscribiendo tópicos SIGMA (QoS 1)...", MQTT_HOST, MQTT_PORT)
        client.subscribe([
            ("sigma/nodos/+/telemetria", 1),
            ("sigma/nodos/+/offline", 1),
        ])
    else:
        log.error("Conexión MQTT rechazada: %s", reason_code)


def on_disconnect(client, userdata, disconnect_flags, reason_code, properties):
    if not detener_servicio:
        log.warning("Desconectado de Mosquitto (reason=%s). Reintentando...", reason_code)


def on_message(client, userdata, msg):
    payload = msg.payload.decode("utf-8", errors="replace")
    registro, error = parsear_trama(msg.topic, payload)

    if error:
        log.warning("Trama enviada a cuarentena [%s]: %s", msg.topic, error)
        guardar_cuarentena(msg.topic, payload, error)
        return

    try:
        insertar_con_reintento(registro)
        log.info(
            "Ingestado [%s] nodo=%s ciclo=%d ts=%s spec_ok=%s",
            registro["origen"],
            registro["node_id"],
            registro["ciclo"],
            registro["ts"].isoformat(),
            registro["spec_valido"],
        )
    except psycopg.errors.ForeignKeyViolation:
        log.warning("Nodo no registrado en tabla 'nodos': %s", registro["node_id"])
        guardar_cuarentena(msg.topic, payload, f"nodo_no_registrado({registro['node_id']})")
    except Exception as exc:
        log.error("Error definitivo insertando en TimescaleDB (%s): %s | payload=%s", msg.topic, exc, payload[:300])


def main():
    global pool, detener_servicio

    log.info("Inicializando pool de conexiones a TimescaleDB...")
    pool = ConnectionPool(conninfo=DB_DSN, min_size=1, max_size=5, open=True)
    pool.wait(timeout=30.0)
    log.info("Conexión con TimescaleDB verificada.")

    # clean_session=False + QoS 1: Mosquitto retiene mensajes durante reinicios breves del ingestor
    client = mqtt.Client(
        callback_api_version=mqtt.CallbackAPIVersion.VERSION2,
        client_id="sigma_ingestor",
        clean_session=False,
    )
    client.username_pw_set(MQTT_USER, MQTT_PASS)
    client.reconnect_delay_set(min_delay=1, max_delay=30)
    client.on_connect = on_connect
    client.on_disconnect = on_disconnect
    client.on_message = on_message

    def apagar(signum, frame):
        global detener_servicio
        detener_servicio = True
        log.info("Señal %s recibida. Cerrando ingestor limpiamente...", signum)
        client.disconnect()

    signal.signal(signal.SIGTERM, apagar)
    signal.signal(signal.SIGINT, apagar)

    try:
        while not detener_servicio:
            try:
                client.connect(MQTT_HOST, MQTT_PORT, keepalive=60)
                client.loop_forever()
            except Exception as exc:
                if detener_servicio:
                    break
                log.error("Error en bucle MQTT (%s). Reintentando en 5s...", exc)
                time.sleep(5)
    finally:
        if pool:
            pool.close()


if __name__ == "__main__":
    main()
