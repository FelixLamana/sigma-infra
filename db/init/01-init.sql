-- /opt/sigma-infra/db/init/01-init.sql
CREATE EXTENSION IF NOT EXISTS timescaledb;

-- 1. Catálogo relacional de nodos desplegados (OE2 / OE8)
CREATE TABLE IF NOT EXISTS nodos (
    node_id          VARCHAR(32) PRIMARY KEY,
    centro_educativo VARCHAR(120) NOT NULL,
    ubicacion        VARCHAR(120) DEFAULT '',
    latitud          DOUBLE PRECISION,
    longitud         DOUBLE PRECISION,
    firmware_ver     VARCHAR(16) DEFAULT 'v2.0',
    activo           BOOLEAN NOT NULL DEFAULT TRUE,
    creado_en        TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 2. Hypertable principal de telemetría (Contrato v1.0 - 21 campos + metadatos)
CREATE TABLE IF NOT EXISTS telemetria (
    ts               TIMESTAMPTZ NOT NULL,
    node_id          VARCHAR(32) NOT NULL REFERENCES nodos(node_id),
    ciclo            BIGINT NOT NULL,
    temperatura      REAL,
    humedad          REAL,
    presion          REAL,
    pm1_0            REAL,
    pm2_5            REAL,
    pm4_0            REAL,
    pm10_0           REAL,
    voc_index        REAL,
    nox_index        REAL,
    co_ppm           REAL,
    no2_ppm          REAL,
    so2_ppm          REAL,
    h2s_ppm          REAL,
    vsc_ppm          REAL,
    ruido_db         REAL,
    uv_index         REAL,
    sen65_status     BIGINT NOT NULL DEFAULT 0,
    spec_valido      BOOLEAN NOT NULL DEFAULT FALSE,
    origen           VARCHAR(10) NOT NULL DEFAULT 'realtime',
    recibido_en      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (ts, node_id)
);

SELECT create_hypertable('telemetria', 'ts', chunk_time_interval => INTERVAL '30 days', if_not_exists => TRUE);
CREATE INDEX IF NOT EXISTS idx_telemetria_node_ts ON telemetria (node_id, ts DESC);

-- Compresión automática de particiones antiguas (>30 días)
ALTER TABLE telemetria SET (
    timescaledb.compress,
    timescaledb.compress_segmentby = 'node_id',
    timescaledb.compress_orderby = 'ts DESC'
);
SELECT add_compression_policy('telemetria', INTERVAL '30 days', if_not_exists => TRUE);

-- 3. Cuarentena para auditoría (tramas sin NTP, malformadas o de nodos no registrados)
CREATE TABLE IF NOT EXISTS telemetria_cuarentena (
    id               BIGSERIAL PRIMARY KEY,
    recibido_en      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    topic            TEXT NOT NULL,
    payload          TEXT NOT NULL,
    motivo           TEXT NOT NULL
);

-- 4. Vista continua horaria para dashboards de Grafana e informes (OE9)
CREATE MATERIALIZED VIEW IF NOT EXISTS telemetria_horaria
WITH (timescaledb.continuous) AS
SELECT
    time_bucket('1 hour', ts) AS hora,
    node_id,
    COUNT(*)                  AS muestras,
    AVG(temperatura)          AS temp_avg,
    AVG(humedad)              AS hum_avg,
    AVG(presion)              AS pres_avg,
    AVG(pm1_0)                AS pm1_avg,
    AVG(pm2_5)                AS pm25_avg,
    AVG(pm4_0)                AS pm4_avg,
    AVG(pm10_0)               AS pm10_avg,
    AVG(voc_index)            AS voc_avg,
    AVG(nox_index)            AS nox_avg,
    AVG(co_ppm)  FILTER (WHERE spec_valido) AS co_avg,
    AVG(no2_ppm) FILTER (WHERE spec_valido) AS no2_avg,
    AVG(so2_ppm) FILTER (WHERE spec_valido) AS so2_avg,
    AVG(h2s_ppm) FILTER (WHERE spec_valido) AS h2s_avg,
    AVG(vsc_ppm) FILTER (WHERE spec_valido) AS vsc_avg,
    AVG(ruido_db)             AS ruido_avg,
    MAX(ruido_db)             AS ruido_max,
    AVG(uv_index)             AS uv_avg,
    COUNT(*) FILTER (WHERE sen65_status <> 0) AS errores_sen65
FROM telemetria
GROUP BY hora, node_id
WITH NO DATA;

SELECT add_continuous_aggregate_policy(
    'telemetria_horaria',
    start_offset      => INTERVAL '7 days',
    end_offset        => INTERVAL '1 hour',
    schedule_interval => INTERVAL '1 hour',
    if_not_exists     => TRUE
);
