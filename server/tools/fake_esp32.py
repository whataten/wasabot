"""가짜 ESP32: 시리얼 프로토콜 v1 을 TCP 로 흉내 냄 (수집기 테스트용).

수집기를 --port socket://127.0.0.1:7777 로 붙이면 실제 pyserial 경로 그대로 테스트됨.
정상 측정값 사이사이에 부팅 쓰레기·디버그 출력·DS18B20 -127·깨진 줄을 섞어 보냄.

  .venv/Scripts/python tools/fake_esp32.py                 # 2초 간격
  .venv/Scripts/python tools/fake_esp32.py --unplug        # 수온 DS18B20 을 뽑은 상태(-127)
"""

from __future__ import annotations

import argparse
import random
import socket
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from dummy_gen import make_channels  # noqa: E402

FW = "0.2.0-fake"


def session(conn: socket.socket, args, rng: random.Random) -> None:
    chans = make_channels()
    send = lambda s: conn.sendall((s + "\r\n").encode())   # noqa: E731
    conn.sendall(b"\x00\xff ets Jun  8 2016 00:22:57\r\nrst:0x1 (POWERON_RESET)\r\n")
    send(f"B,{FW}")
    send("found 2 DS18B20 device(s)")                       # 디버그 출력 (무시돼야 함)
    n = 0
    while True:
        now = datetime.now(timezone.utc)
        for i, c in enumerate(chans):
            v = c.sample(now, rng, args.interval)
            if args.unplug and c.sensor_id.startswith("ds18b20"):
                v = -127.0
            send(f"R,{c.sensor_id},{c.metric},{v:.4f}")
        n += 1
        if n % 5 == 0:
            send("R,sht31,ambient_humidity,abc")                    # 깨진 값 (거부돼야 함)
            send("E,scd30,read_fail,data not ready")        # 센서 오류 이벤트
        time.sleep(args.interval)


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--port", type=int, default=7777)
    p.add_argument("--interval", type=float, default=2)
    p.add_argument("--unplug", action="store_true", help="수온 DS18B20 을 -127 로 (미연결 흉내)")
    args = p.parse_args()
    rng = random.Random()

    srv = socket.create_server(("127.0.0.1", args.port))
    print(f"fake ESP32 listening on 127.0.0.1:{args.port}", flush=True)
    while True:
        conn, _ = srv.accept()
        print("collector connected", flush=True)
        try:
            session(conn, args, rng)
        except OSError:
            print("collector disconnected", flush=True)
        finally:
            conn.close()


if __name__ == "__main__":
    main()
