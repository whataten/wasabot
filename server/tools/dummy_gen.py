"""더미 센서 데이터 생성기 — 센서 없이 DB → Grafana → 알림 파이프라인 검증용.

실제 센서 구성(DS18B20 ×2, SHT31-D, SCD30)과 같은 sensor_id/metric으로,
일주기 변화 + 느린 드리프트 + 측정 노이즈 + 센서 분해능을 흉내 낸 값을 만든다.
device_id 는 기본 'dummy' 라서 실제 데이터와 섞이지 않고 --purge 로 지울 수 있다.

사용 예 (server/ 에서):
  .venv/Scripts/python tools/dummy_gen.py backfill --days 3     # 과거 3일치 일괄 생성
  .venv/Scripts/python tools/dummy_gen.py live                   # 10초마다 실시간 생성
  .venv/Scripts/python tools/dummy_gen.py live --fault stuck --fault-metric water_temperature
  .venv/Scripts/python tools/dummy_gen.py purge                  # 더미 데이터 삭제

장애 주입 (--fault, live 전용, 알림 규칙 검증용):
  stuck   : 대상 metric 값이 고정됨       → '값 고정 10분' 알림
  high    : 대상 metric 값이 45 로 튐      → '40℃ 초과' 알림
  low     : 대상 metric 값이 -5 로 떨어짐  → '0℃ 미만' 알림
  dropout : 대상 metric 만 전송 중단       → 결측 알림
"""

from __future__ import annotations

import argparse
import math
import random
import sys
import time
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pg8000.dbapi as pg   # 순수 Python 드라이버 (Windows 스마트 앱 컨트롤에 막히는 C 확장 없음)

SERVER_DIR = Path(__file__).resolve().parent.parent
DB_ERRORS = (pg.Error, OSError)


# ---------------------------------------------------------------- 신호 모델
@dataclass
class Channel:
    sensor_id: str
    metric: str
    base: float          # 평균값
    daily_amp: float     # 일교차 진폭 (± 값)
    peak_hour: float     # 하루 중 최고점 시각 (KST, 시)
    drift_sd: float      # 느린 드리프트 세기 (AR(1) 랜덤워크)
    noise_sd: float      # 측정 노이즈
    resolution: float    # 센서 분해능 (값을 이 단위로 반올림)
    lo: float = -math.inf
    hi: float = math.inf
    _drift: float = field(default=0.0, repr=False)

    def sample(self, t: datetime, rng: random.Random, dt_s: float) -> float:
        kst_hour = (t.hour + 9 + t.minute / 60 + t.second / 3600) % 24
        daily = self.daily_amp * math.cos(2 * math.pi * (kst_hour - self.peak_hour) / 24)
        # AR(1): 시정수 약 2시간짜리 느린 흔들림
        a = math.exp(-dt_s / 7200)
        self._drift = a * self._drift + math.sqrt(1 - a * a) * rng.gauss(0, self.drift_sd)
        v = self.base + daily + self._drift + rng.gauss(0, self.noise_sd)
        v = round(v / self.resolution) * self.resolution
        return round(min(self.hi, max(self.lo, v)), 4)


def make_channels() -> list[Channel]:
    # 실제 펌웨어와 같은 sensor_id·metric. 와사비 적정: 수온 12~14℃, 기온 15~18℃, 습도 높게
    return [
        Channel("ds18b20-28E6E7A676250B8E", "water_temperature",
                13.0, 0.6, 16, 0.3, 0.03, 0.0625),
        # 실내(박스 안) — SCD30
        Channel("scd30", "air_temperature",
                16.0, 1.5, 16, 0.5, 0.05, 0.01),
        Channel("scd30", "air_humidity",
                78.0, -6.0, 16, 2.0, 0.3, 0.01, lo=0, hi=100),
        Channel("scd30", "co2",
                480.0, 60.0, 4, 20.0, 8.0, 1.0, lo=400),
        # 외기(박스 밖) — SHT31
        Channel("sht31", "ambient_temperature",
                20.0, 4.0, 15, 1.0, 0.05, 0.01),
        Channel("sht31", "ambient_humidity",
                55.0, -10.0, 15, 3.0, 0.3, 0.01, lo=0, hi=100),
    ]


# ---------------------------------------------------------------- DB
def load_env() -> dict[str, str]:
    env = {}
    for line in (SERVER_DIR / ".env").read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


class DB:
    """pg8000 연결 래퍼. with 블록을 정상 종료하면 commit, 예외면 rollback 후 닫음."""

    def __init__(self, env: dict[str, str], admin: bool = False, autocommit: bool = False):
        user, pw = ((env["POSTGRES_USER"], env["POSTGRES_PASSWORD"]) if admin
                    else ("collector", env["COLLECTOR_PASSWORD"]))
        self.conn = pg.connect(host="127.0.0.1", port=5432, database=env["POSTGRES_DB"],
                               user=user, password=pw, timeout=10)
        self.conn.autocommit = autocommit

    def execute(self, sql: str, params=()):
        cur = self.conn.cursor()
        cur.execute(sql, params)
        return cur

    def insert_readings(self, rows: list[tuple], chunk: int = 500) -> None:
        # 한 행씩 보내면 행마다 왕복이 생기므로 다중 VALUES 로 묶음
        for i in range(0, len(rows), chunk):
            part = rows[i:i + chunk]
            self.execute(
                "INSERT INTO sensor_readings (time, device_id, sensor_id, metric, value) VALUES "
                + ", ".join(["(%s, %s, %s, %s, %s)"] * len(part)) + " ON CONFLICT DO NOTHING",
                [v for row in part for v in row])

    def close(self) -> None:
        try:
            self.conn.close()
        except Exception:
            pass

    def __enter__(self):
        return self

    def __exit__(self, exc_type, *_):
        if not self.conn.autocommit:
            (self.conn.rollback if exc_type else self.conn.commit)()
        self.close()


def connect(env: dict[str, str], admin: bool = False, autocommit: bool = False) -> DB:
    return DB(env, admin=admin, autocommit=autocommit)


def log_event(db: DB, device: str, kind: str, message: str, level: str = "info",
              details: str | None = None) -> None:
    db.execute(
        "INSERT INTO events (device_id, level, kind, message, details) "
        "VALUES (%s, %s, %s, %s, CAST(%s AS jsonb))",
        (device, level, kind, message, details))


def refresh_cagg(env, start: datetime, end: datetime) -> None:
    """정책은 최근 7일만 갱신하므로, 과거 구간 백필 후엔 직접 갱신해야 집계에 반영됨."""
    with connect(env, admin=True, autocommit=True) as db:
        db.execute("CALL refresh_continuous_aggregate('readings_5m', "
                   "CAST(%s AS timestamptz), CAST(%s AS timestamptz))", (start, end))


# ---------------------------------------------------------------- 명령
def cmd_backfill(args, env) -> None:
    rng = random.Random(args.seed)
    chans = make_channels()
    end = datetime.now(timezone.utc).replace(microsecond=0)
    start = end - timedelta(days=args.days)
    step = timedelta(seconds=args.interval)
    n_ticks = int((end - start) / step)

    print(f"backfill {start:%Y-%m-%d %H:%M} ~ {end:%Y-%m-%d %H:%M} UTC, "
          f"{n_ticks} ticks x {len(chans)} = {n_ticks * len(chans)} rows")

    t0 = time.monotonic()
    rows: list[tuple] = []
    with connect(env) as db:
        t = start
        while t < end:
            for c in chans:
                rows.append((t, args.device, c.sensor_id, c.metric,
                             c.sample(t, rng, args.interval)))
            t += step
            if len(rows) >= 5000:
                db.insert_readings(rows)
                rows.clear()
        if rows:
            db.insert_readings(rows)
        log_event(db, args.device, "backfill",
                  f"dummy backfill {args.days}d @ {args.interval}s")
    print(f"inserted in {time.monotonic() - t0:.1f}s, refreshing readings_5m ...")
    refresh_cagg(env, start - timedelta(minutes=5), end)
    print("done")


def cmd_live(args, env) -> None:
    rng = random.Random(args.seed)
    chans = make_channels()
    metrics = {c.metric for c in chans}
    if args.fault and args.fault_metric not in metrics:
        sys.exit(f"--fault-metric must be one of {sorted(metrics)}")

    stuck_value: float | None = None
    conn = None
    print(f"live: device={args.device} interval={args.interval}s "
          f"fault={args.fault or '-'}{'/' + args.fault_metric if args.fault else ''}"
          "  (Ctrl+C 로 종료)")
    try:
        while True:
            tick = time.monotonic()
            now = datetime.now(timezone.utc)
            rows = []
            for c in chans:
                v = c.sample(now, rng, args.interval)
                if args.fault and c.metric == args.fault_metric:
                    if args.fault == "dropout":
                        continue
                    if args.fault == "stuck":
                        stuck_value = v if stuck_value is None else stuck_value
                        v = stuck_value
                    elif args.fault == "high":
                        v = 45.0
                    elif args.fault == "low":
                        v = -5.0
                rows.append((now, args.device, c.sensor_id, c.metric, v))

            try:
                if conn is None:
                    conn = connect(env, autocommit=True)
                    log_event(conn, args.device, "boot", "dummy generator started",
                              details=None if not args.fault else
                              f'{{"fault": "{args.fault}", "metric": "{args.fault_metric}"}}')
                conn.insert_readings(rows)
                summary = "  ".join(f"{r[3]}={r[4]:g}" for r in rows)
                print(f"{now.astimezone():%H:%M:%S}  {summary}", flush=True)
            except DB_ERRORS as e:
                # DB 장애 시 이번 tick 은 버리고 다음 tick 에 재접속 (버퍼링은 수집기 담당)
                print(f"{now.astimezone():%H:%M:%S}  DB error: {e or type(e).__name__}", flush=True)
                if conn is not None:
                    conn.close()
                conn = None

            time.sleep(max(0.0, args.interval - (time.monotonic() - tick)))
    except KeyboardInterrupt:
        print("\nstopped")
    finally:
        if conn is not None:
            conn.close()


def cmd_purge(args, env) -> None:
    with connect(env, admin=True, autocommit=True) as db:
        span = db.execute(
            "SELECT min(time), max(time), count(*) FROM sensor_readings WHERE device_id = %s",
            (args.device,)).fetchone()
        n_ev = db.execute("DELETE FROM events WHERE device_id = %s",
                          (args.device,)).rowcount
        db.execute("DELETE FROM sensor_readings WHERE device_id = %s", (args.device,))
    print(f"deleted {span[2]} readings, {n_ev} events (device={args.device})")
    if span[2]:
        refresh_cagg(env, span[0] - timedelta(minutes=5), span[1] + timedelta(minutes=5))


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--device", default="dummy", help="device_id (기본: dummy)")
    sub = p.add_subparsers(dest="cmd", required=True)

    b = sub.add_parser("backfill", help="과거 데이터 일괄 생성")
    b.add_argument("--days", type=float, default=3)
    b.add_argument("--interval", type=float, default=10, help="샘플 간격(초)")
    b.add_argument("--seed", type=int, default=42)

    lv = sub.add_parser("live", help="실시간 생성")
    lv.add_argument("--interval", type=float, default=10, help="샘플 간격(초)")
    lv.add_argument("--seed", type=int, default=None)
    lv.add_argument("--fault", choices=["stuck", "high", "low", "dropout"])
    lv.add_argument("--fault-metric", default="water_temperature")

    sub.add_parser("purge", help="해당 device 의 더미 데이터 삭제")

    args = p.parse_args()
    env = load_env()
    {"backfill": cmd_backfill, "live": cmd_live, "purge": cmd_purge}[args.cmd](args, env)


if __name__ == "__main__":
    main()
