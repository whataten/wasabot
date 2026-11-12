"""ESP32 시리얼 수집기: 시리얼 → (10초 버퍼) → TimescaleDB, DB 장애 시 SQLite 임시 저장.

시리얼 프로토콜 v1 (한 줄 = 한 메시지, 쉼표 구분, 그 외 줄은 무시)
  R,<sensor_id>,<metric>,<value>      측정값      예) R,ds18b20-28E6E7A676250B8E,water_temperature,12.94
  E,<sensor_id>,<kind>,<message>      센서 오류    예) E,scd30,read_fail,not ready
                                      (같은 줄은 --error-repeat 간격으로만 기록)
  B,<fw_version>                      부팅 알림    예) B,0.2.0

  - 시각은 ESP32에 RTC가 없으므로 PC 수신 시각(UTC)을 씀.
  - 디버그 출력은 위 접두어만 피하면 자유롭게 섞어도 됨.
  - DS18B20 의 -127(미연결)·85(전원 리셋값)과 범위 밖 값은 측정값으로 넣지 않고 events 에 기록.

사용 (server/ 에서):
  .venv/Scripts/python collector/collector.py --port COM3
  .venv/Scripts/python collector/collector.py --port socket://127.0.0.1:7777   # fake_esp32 테스트용

주의: 수집기가 COM 포트를 잡고 있으면 펌웨어 업로드가 안 됨 (시리얼 모니터와 같음).
"""

from __future__ import annotations

import argparse
import json
import logging
import math
import re
import signal
import sqlite3
import time
from datetime import datetime, timezone
from pathlib import Path

import pg8000.dbapi as pg   # 순수 Python 드라이버 (Windows 스마트 앱 컨트롤에 막히는 C 확장 없음)
import serial

SERVER_DIR = Path(__file__).resolve().parent.parent
log = logging.getLogger("collector")

NAME_RE = re.compile(r"^[A-Za-z0-9_.\-]{1,64}$")
# metric 별 물리적으로 가능한 범위 (센서 사양 기준). 밖이면 오류로 취급.
# 이름 끝부분으로 판단: Grafana 쿼리의 '%temperature' / '%humidity' 와 같은 규칙
TEMP_RANGE = (-55.0, 125.0)                 # DS18B20 / SHT31 / SCD30 측정 범위 포함
HUMIDITY_RANGE = (0.0, 100.0)
CO2_RANGE = (0.0, 40000.0)                  # SCD30 측정 범위
DS18B20_SENTINELS = {-127.0, 85.0}


def is_temperature(metric: str) -> bool:
    # 'water_temperature', 'air_temp', 'temp' 등
    return metric.endswith(("temp", "temperature"))


def valid_range(metric: str) -> tuple[float, float]:
    if is_temperature(metric):
        return TEMP_RANGE
    if metric.endswith("humidity"):         # air_humidity, ambient_humidity, humidity
        return HUMIDITY_RANGE
    if metric.endswith("co2"):
        return CO2_RANGE
    return (-math.inf, math.inf)

# (머리, VALUES 한 행 자리표시자, 꼬리) — 여러 행을 한 문장으로 묶어 보냄 (insert_many)
INSERT_READING = ("INSERT INTO sensor_readings (time, device_id, sensor_id, metric, value) VALUES ",
                  "(%s, %s, %s, %s, %s)", " ON CONFLICT DO NOTHING")
INSERT_EVENT = ("INSERT INTO events (time, device_id, sensor_id, level, kind, message, details) VALUES ",
                "(%s, %s, %s, %s, %s, %s, CAST(%s AS jsonb))", "")
DB_ERRORS = (pg.Error, OSError)   # 연결 끊김은 드라이버에 따라 OSError 로 올라오기도 함


def insert_many(cur, stmt: tuple[str, str, str], rows: list[tuple], chunk: int = 500) -> None:
    """한 행씩 보내면 행마다 왕복이 생기므로 chunk 단위 다중 VALUES 로 보냄."""
    head, one, tail = stmt
    for i in range(0, len(rows), chunk):
        part = rows[i:i + chunk]
        cur.execute(head + ", ".join([one] * len(part)) + tail,
                    [v for row in part for v in row])


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


def load_env() -> dict[str, str]:
    env = {}
    for line in (SERVER_DIR / ".env").read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


# ---------------------------------------------------------------- SQLite 버퍼
class LocalBuffer:
    """DB에 못 넣은 데이터를 보관. 재전송은 오래된 것부터, DB 커밋 후 삭제."""

    def __init__(self, path: Path):
        self.db = sqlite3.connect(path)
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS readings (
                id INTEGER PRIMARY KEY, time TEXT, device_id TEXT,
                sensor_id TEXT, metric TEXT, value REAL);
            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY, time TEXT, device_id TEXT, sensor_id TEXT,
                level TEXT, kind TEXT, message TEXT, details TEXT);
        """)
        self.db.commit()

    def put(self, readings: list[tuple], events: list[tuple]) -> None:
        self.db.executemany(
            "INSERT INTO readings (time, device_id, sensor_id, metric, value) VALUES (?,?,?,?,?)",
            [(r[0].isoformat(), *r[1:]) for r in readings])
        self.db.executemany(
            "INSERT INTO events (time, device_id, sensor_id, level, kind, message, details) "
            "VALUES (?,?,?,?,?,?,?)",
            [(e[0].isoformat(), *e[1:]) for e in events])
        self.db.commit()

    def count(self) -> int:
        return sum(self.db.execute(f"SELECT count(*) FROM {t}").fetchone()[0]
                   for t in ("readings", "events"))

    def take(self, table: str, limit: int) -> tuple[list[int], list[tuple]]:
        rows = self.db.execute(
            f"SELECT * FROM {table} ORDER BY id LIMIT ?", (limit,)).fetchall()
        ids = [r[0] for r in rows]
        data = [(datetime.fromisoformat(r[1]), *r[2:]) for r in rows]
        return ids, data

    def delete(self, table: str, ids: list[int]) -> None:
        self.db.executemany(f"DELETE FROM {table} WHERE id = ?", [(i,) for i in ids])
        self.db.commit()


# ---------------------------------------------------------------- 수집기
class Collector:
    def __init__(self, args, env):
        self.args = args
        self.env = env
        self.device = args.device
        self.ser: serial.SerialBase | None = None
        self.conn: pg.Connection | None = None
        self.buffer = LocalBuffer(Path(args.buffer))
        self.readings: list[tuple] = []
        self.events: list[tuple] = []
        self.sensor_err: dict[tuple[str, str], str] = {}   # (sensor, metric) -> 오류 내용
        self.fw_err_seen: dict[tuple, float] = {}          # E 줄 중복 억제용 마지막 기록 시각
        self.next_flush = time.monotonic() + args.flush_interval
        self.next_serial_try = 0.0
        self.next_db_try = 0.0
        self.last_line_at: float | None = None
        self.silent_logged = False
        self.stats = {"lines": 0, "readings": 0, "ignored": 0, "rejected": 0}
        self.running = True
        # stop.ps1 이 이 파일을 만들면 남은 데이터를 저장하고 종료 (Windows 에선 다른 창에 Ctrl+C 를 못 보냄)
        self.stop_file = Path(args.stop_file)
        self.stop_file.unlink(missing_ok=True)

    # ---------- 이벤트
    def event(self, kind: str, message: str = "", level: str = "info",
              sensor_id: str | None = None, details: dict | None = None) -> None:
        log.log(logging.WARNING if level in ("warn", "error") else logging.INFO,
                "event %s/%s %s %s", level, kind, sensor_id or "", message)
        self.events.append((utcnow(), self.device, sensor_id, level, kind, message,
                            json.dumps(details) if details else None))

    # ---------- 시리얼
    def open_serial(self) -> None:
        if time.monotonic() < self.next_serial_try:
            return
        try:
            ser = serial.serial_for_url(self.args.port, baudrate=self.args.baud,
                                        timeout=1, do_not_open=True)
            # 포트를 열 때 DTR/RTS 가 토글되면 ESP32 가 리셋됨 → 미리 내려 둠
            ser.dtr = False
            ser.rts = False
            ser.open()
            ser.reset_input_buffer()
        except (serial.SerialException, OSError, ValueError) as e:
            log.debug("serial open failed: %s", e)
            self.next_serial_try = time.monotonic() + 3
            return
        self.ser = ser
        self.last_line_at = time.monotonic()
        self.silent_logged = False
        self.event("serial_connected", self.args.port)

    def close_serial(self, reason: str) -> None:
        if self.ser is not None:
            try:
                self.ser.close()
            except Exception:
                pass
            self.ser = None
            self.event("serial_lost", reason, level="warn")
        self.next_serial_try = time.monotonic() + 3

    def read_line(self) -> None:
        if self.ser is None:
            self.open_serial()
            if self.ser is None:
                time.sleep(0.5)
                return
        try:
            raw = self.ser.readline()
        except (serial.SerialException, OSError) as e:
            self.close_serial(str(e))
            return
        if raw:
            self.last_line_at = time.monotonic()
            if self.silent_logged:
                self.silent_logged = False
                self.event("data_resumed")
            self.handle_line(raw.decode("ascii", errors="replace").strip())
        elif (self.last_line_at is not None and not self.silent_logged
              and time.monotonic() - self.last_line_at > self.args.silence_timeout):
            # 포트는 열려 있는데 데이터가 안 옴 (펌웨어 멈춤, 리셋 루프 등)
            self.silent_logged = True
            self.event("data_silent", f"no data for {self.args.silence_timeout:.0f}s",
                       level="warn")

    # ---------- 파싱
    def handle_line(self, line: str) -> None:
        self.stats["lines"] += 1
        parts = line.split(",", 3)
        tag = parts[0] if parts else ""
        try:
            if tag == "R" and len(parts) == 4:
                self.handle_reading(parts[1], parts[2], parts[3])
            elif tag == "E" and len(parts) >= 3:
                sid = parts[1] if NAME_RE.match(parts[1]) else None
                kind = parts[2] if NAME_RE.match(parts[2]) else "sensor_error"
                msg = parts[3][:500] if len(parts) == 4 else ""
                # 펌웨어가 같은 오류를 매 주기 보내도 10분에 한 번만 기록
                key, now = (sid, kind, msg), time.monotonic()
                if now - self.fw_err_seen.get(key, -math.inf) >= self.args.error_repeat:
                    self.fw_err_seen[key] = now
                    self.event(kind, msg, level="warn", sensor_id=sid)
            elif tag == "B" and len(parts) >= 2:
                self.event("boot", "", details={"fw": ",".join(parts[1:])[:64]})
            else:
                self.stats["ignored"] += 1
                log.debug("ignored: %r", line[:120])
        except ValueError as e:
            self.stats["rejected"] += 1
            log.warning("rejected %r: %s", line[:120], e)

    def handle_reading(self, sensor_id: str, metric: str, value_s: str) -> None:
        if not NAME_RE.match(sensor_id) or not NAME_RE.match(metric):
            raise ValueError("bad name")
        value = float(value_s)            # ValueError 는 handle_line 에서 처리
        if not math.isfinite(value):
            raise ValueError("not finite")

        key = (sensor_id, metric)
        problem = None
        if sensor_id.startswith("ds18b20") and value in DS18B20_SENTINELS:
            problem = f"sentinel {value:g} (disconnected or not converted)"
        else:
            lo, hi = valid_range(metric)
            if not lo <= value <= hi:
                problem = f"out of range {value:g} (valid {lo:g}..{hi:g})"

        if problem:
            self.stats["rejected"] += 1
            # 같은 오류가 2초마다 반복돼도 이벤트는 상태가 바뀔 때만 기록
            if key not in self.sensor_err:
                self.sensor_err[key] = problem
                self.event("sensor_error", problem, level="warn", sensor_id=sensor_id,
                           details={"metric": metric, "value": value})
            return
        if key in self.sensor_err:
            del self.sensor_err[key]
            self.event("sensor_recovered", metric, sensor_id=sensor_id)

        self.stats["readings"] += 1
        self.readings.append((utcnow(), self.device, sensor_id, metric, value))

    # ---------- DB
    def db(self) -> pg.Connection | None:
        if self.conn is not None:
            return self.conn
        if time.monotonic() < self.next_db_try:
            return None
        try:
            self.conn = pg.connect(
                host=self.args.db_host, port=self.args.db_port,
                database=self.env["POSTGRES_DB"], user="collector",
                password=self.env["COLLECTOR_PASSWORD"], timeout=5)
            log.info("DB connected")
            return self.conn
        except DB_ERRORS as e:
            log.warning("DB connect failed: %s", str(e).strip().splitlines()[0] if str(e).strip() else type(e).__name__)
            self.next_db_try = time.monotonic() + self.args.db_retry
            return None

    def close_db(self) -> None:
        if self.conn is not None:
            try:
                self.conn.close()
            except Exception:
                pass                        # 이미 끊긴 연결이면 close 도 실패할 수 있음
            self.conn = None

    def write(self, conn, readings, events) -> None:
        """한 트랜잭션으로 기록. 실패하면 롤백 후 예외를 그대로 올림."""
        cur = conn.cursor()
        try:
            if events:
                insert_many(cur, INSERT_EVENT, events)
            if readings:
                insert_many(cur, INSERT_READING, readings)
            conn.commit()
        except Exception:
            try:
                conn.rollback()
            except Exception:
                pass
            raise

    def flush(self) -> None:
        readings, events = self.readings, self.events
        self.readings, self.events = [], []
        conn = self.db()
        try:
            if conn is None:
                raise ConnectionError("DB unavailable")
            self.write(conn, readings, events)
            self.drain(conn)
        except DB_ERRORS as e:
            if conn is not None:
                msg = str(e).strip().splitlines()[0] if str(e).strip() else type(e).__name__
                log.warning("DB write failed: %s", msg)
                self.close_db()
                self.next_db_try = time.monotonic() + self.args.db_retry
            if readings or events:
                self.buffer.put(readings, events)
                log.info("buffered %d readings, %d events locally (total %d)",
                         len(readings), len(events), self.buffer.count())

    def drain(self, conn, batch: int = 5000, max_batches: int = 10) -> None:
        """로컬 버퍼를 오래된 것부터 재전송. 한 번에 너무 오래 막지 않도록 횟수 제한."""
        sent = 0
        for _ in range(max_batches):
            e_ids, evs = self.buffer.take("events", batch)
            r_ids, rds = self.buffer.take("readings", batch)
            if not e_ids and not r_ids:
                break
            self.write(conn, rds, evs)
            # DB 커밋 후 삭제. 그 사이 죽으면 재전송되지만 readings 는 ON CONFLICT 로 무시됨
            self.buffer.delete("events", e_ids)
            self.buffer.delete("readings", r_ids)
            sent += len(e_ids) + len(r_ids)
        if sent:
            log.info("drained %d buffered rows (remaining %d)", sent, self.buffer.count())

    # ---------- 메인 루프
    def run(self) -> None:
        log.info("collector start: port=%s device=%s buffer=%s (pending %d)",
                 self.args.port, self.device, self.args.buffer, self.buffer.count())
        self.event("collector_start", self.args.port)
        last_stats = time.monotonic()
        while self.running:
            if self.stop_file.exists():
                log.info("stop requested via %s", self.stop_file.name)
                self.stop_file.unlink(missing_ok=True)
                break
            self.read_line()
            now = time.monotonic()
            if now >= self.next_flush:
                self.next_flush = now + self.args.flush_interval
                self.flush()
            if now - last_stats >= 60:
                last_stats = now
                log.info("stats %s, buffer %d", self.stats, self.buffer.count())
        self.event("collector_stop")
        self.flush()
        if self.ser is not None:
            self.ser.close()
        log.info("stopped, stats %s", self.stats)


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--port", default="COM3",
                   help="COM3, 또는 pyserial URL (socket://127.0.0.1:7777)")
    p.add_argument("--baud", type=int, default=115200)
    p.add_argument("--device", default="esp32-a", help="device_id")
    p.add_argument("--flush-interval", type=float, default=10, help="DB 일괄 INSERT 주기(초)")
    p.add_argument("--silence-timeout", type=float, default=60,
                   help="이 시간 동안 데이터가 없으면 data_silent 이벤트(초)")
    p.add_argument("--error-repeat", type=float, default=600,
                   help="펌웨어의 같은 E 줄을 다시 기록하기까지 최소 간격(초)")
    p.add_argument("--db-host", default="127.0.0.1")
    p.add_argument("--db-port", type=int, default=5432)
    p.add_argument("--db-retry", type=float, default=30, help="DB 장애 시 재접속 간격(초)")
    p.add_argument("--buffer", default=str(SERVER_DIR / "collector" / "buffer.db"))
    p.add_argument("--stop-file", default=str(SERVER_DIR / "collector" / "stop.flag"),
                   help="이 파일이 생기면 정상 종료 (stop.ps1 이 사용)")
    p.add_argument("-v", "--verbose", action="store_true")
    args = p.parse_args()

    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)-7s %(message)s", datefmt="%H:%M:%S")
    logging.getLogger("pg8000").setLevel(logging.ERROR)

    c = Collector(args, load_env())

    def stop(*_):
        c.running = False
    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)
    if hasattr(signal, "SIGBREAK"):                     # Windows: Ctrl+Break / 콘솔 종료
        signal.signal(signal.SIGBREAK, stop)
    c.run()


if __name__ == "__main__":
    main()
