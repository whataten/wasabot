-- 와사비 스마트팜 계측 스키마
-- 최초 기동 시(볼륨이 비어 있을 때)에만 자동 실행됨.

CREATE EXTENSION IF NOT EXISTS timescaledb;

-- ---------------------------------------------------------------
-- 1. 측정값 (long format: 항목 추가 시 스키마 변경 불필요)
-- ---------------------------------------------------------------
CREATE TABLE sensor_readings (
    time        TIMESTAMPTZ      NOT NULL,              -- PC 수신 시각 (UTC)
    device_id   TEXT             NOT NULL,              -- 예: 'esp32-a'
    sensor_id   TEXT             NOT NULL,              -- 예: 'ds18b20-28E6E7A676250B8E', 'sht31', 'scd30'
    metric      TEXT             NOT NULL,              -- 예: 'water_temp', 'air_temp', 'humidity', 'co2'
    value       DOUBLE PRECISION NOT NULL,
    ingested_at TIMESTAMPTZ      NOT NULL DEFAULT now() -- DB 기록 시각 (SQLite 재전송 지연 추적용)
);

SELECT create_hypertable('sensor_readings', by_range('time', INTERVAL '1 day'));

-- 중복 방지: SQLite 버퍼 재전송 시 ON CONFLICT DO NOTHING 으로 사용
CREATE UNIQUE INDEX sensor_readings_uniq
    ON sensor_readings (device_id, sensor_id, metric, time);

CREATE INDEX sensor_readings_metric_time
    ON sensor_readings (metric, time DESC);

-- 7일 지난 청크 압축
ALTER TABLE sensor_readings SET (
    timescaledb.compress,
    timescaledb.compress_segmentby = 'device_id, sensor_id, metric',
    timescaledb.compress_orderby   = 'time DESC'
);
SELECT add_compression_policy('sensor_readings', INTERVAL '7 days');

-- ---------------------------------------------------------------
-- 2. 5분 연속집계
-- ---------------------------------------------------------------
CREATE MATERIALIZED VIEW readings_5m
WITH (timescaledb.continuous, timescaledb.materialized_only = false) AS
SELECT
    time_bucket(INTERVAL '5 minutes', time) AS bucket,
    device_id,
    sensor_id,
    metric,
    avg(value)   AS avg_value,
    min(value)   AS min_value,
    max(value)   AS max_value,
    count(*)     AS n
FROM sensor_readings
GROUP BY bucket, device_id, sensor_id, metric
WITH NO DATA;

-- 갱신은 변경(invalidation)된 버킷만 재계산하므로 범위를 넓혀도 비용이 작음.
-- 7일 = 압축 경계. SQLite 버퍼 재전송 등 늦게 들어온 데이터도 자동 반영됨.
SELECT add_continuous_aggregate_policy('readings_5m',
    start_offset      => INTERVAL '7 days',
    end_offset        => INTERVAL '5 minutes',
    schedule_interval => INTERVAL '5 minutes');

-- ---------------------------------------------------------------
-- 3. 이벤트 (부팅, 센서 오류, 결측, 수동 메모 등)
-- ---------------------------------------------------------------
CREATE TABLE events (
    id        BIGSERIAL   PRIMARY KEY,
    time      TIMESTAMPTZ NOT NULL DEFAULT now(),
    device_id TEXT,
    sensor_id TEXT,
    level     TEXT        NOT NULL DEFAULT 'info'
              CHECK (level IN ('debug', 'info', 'warn', 'error')),
    kind      TEXT        NOT NULL,                     -- 예: 'boot', 'sensor_error', 'gap', 'note'
    message   TEXT,
    details   JSONB
);
CREATE INDEX events_time ON events (time DESC);

-- ---------------------------------------------------------------
-- 4. 보정 이력 (보정값 = raw * scale + offset)
-- ---------------------------------------------------------------
CREATE TABLE calibrations (
    id         BIGSERIAL        PRIMARY KEY,
    sensor_id  TEXT             NOT NULL,
    metric     TEXT             NOT NULL,
    scale      DOUBLE PRECISION NOT NULL DEFAULT 1.0,
    "offset"   DOUBLE PRECISION NOT NULL DEFAULT 0.0,
    valid_from TIMESTAMPTZ      NOT NULL DEFAULT now(),
    valid_to   TIMESTAMPTZ,                             -- NULL = 현재 유효
    reference  TEXT,                                    -- 기준기/방법 (예: '얼음물 0℃')
    note       TEXT,
    created_at TIMESTAMPTZ      NOT NULL DEFAULT now(),
    CHECK (valid_to IS NULL OR valid_to > valid_from)
);
CREATE INDEX calibrations_lookup ON calibrations (sensor_id, metric, valid_from DESC);
