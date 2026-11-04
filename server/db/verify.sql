-- Schema check (ASCII only: PowerShell 5.1 pipes stdin as CP949)
-- docker compose exec -T timescaledb psql -U postgres -d wasabot < db/verify.sql
\echo '--- TimescaleDB version'
SELECT extversion FROM pg_extension WHERE extname = 'timescaledb';

\echo '--- hypertables / compression'
SELECT hypertable_name, compression_enabled FROM timescaledb_information.hypertables;

\echo '--- jobs (compression + cagg refresh)'
SELECT job_id, proc_name, hypertable_name, schedule_interval FROM timescaledb_information.jobs
WHERE proc_name IN ('policy_compression', 'policy_refresh_continuous_aggregate');

\echo '--- tables / views'
SELECT table_name, table_type FROM information_schema.tables
WHERE table_schema = 'public' ORDER BY 1;

\echo '--- roles'
SELECT rolname FROM pg_roles WHERE rolname IN ('collector', 'grafana_reader');

\echo '--- test insert -> realtime cagg -> rollback (expect n = 1)'
BEGIN;
INSERT INTO sensor_readings (time, device_id, sensor_id, metric, value) VALUES
    (now(), 'test', 'test', 'water_temp', 12.5),
    (now(), 'test', 'test', 'water_temp', 12.5) ON CONFLICT DO NOTHING;
SELECT bucket, metric, avg_value, n FROM readings_5m WHERE device_id = 'test';
ROLLBACK;
