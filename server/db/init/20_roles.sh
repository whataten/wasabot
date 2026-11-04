#!/bin/bash
# 수집기(쓰기)와 Grafana(읽기 전용) 계정 생성
set -euo pipefail

psql -v ON_ERROR_STOP=1 \
     --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
     -v dbname="$POSTGRES_DB" \
     -v collector_pw="$COLLECTOR_PASSWORD" \
     -v grafana_pw="$GRAFANA_DB_PASSWORD" <<'EOSQL'
CREATE ROLE collector      LOGIN PASSWORD :'collector_pw';
CREATE ROLE grafana_reader LOGIN PASSWORD :'grafana_pw';

GRANT CONNECT ON DATABASE :"dbname" TO collector, grafana_reader;
GRANT USAGE   ON SCHEMA public       TO collector, grafana_reader;

-- 수집기: 측정값/이벤트 기록, 보정값 조회
GRANT SELECT, INSERT ON sensor_readings, events TO collector;
GRANT SELECT         ON calibrations            TO collector;
GRANT USAGE, SELECT  ON SEQUENCE events_id_seq  TO collector;

-- Grafana: 전부 읽기 전용
GRANT SELECT ON ALL TABLES IN SCHEMA public TO grafana_reader;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO grafana_reader;
EOSQL
