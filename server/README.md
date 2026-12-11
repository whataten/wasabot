# 데이터 서버 (TimescaleDB + Grafana)

처음 설치하는 방법은 저장소 맨 위 [README](../README.md) 참고. 이 문서는 운영·개발 상세.

## 시작 / 종료 (평소에는 이것만)
`server/` 에서 실행. 탐색기에서 `start.cmd` / `stop.cmd` 더블클릭도 가능.
```powershell
.\start.ps1                 # 전체 시작 (아래 순서)
.\start.ps1 -Port COM4      # ESP32 포트 직접 지정 (기본: 자동 탐색, device esp32-a)
.\start.ps1 -NoCollector    # 컨테이너만
.\start.ps1 -CheckOnly      # 준비 상태만 점검 (아무것도 켜지 않음)
.\stop.ps1                  # 수집기 정상 종료(남은 데이터 저장) → docker compose down
.\stop.ps1 -KeepDocker      # 수집기만 종료 (펌웨어 업로드 전 등)
```
start 순서: Docker 엔진(꺼져 있으면 실행) → `.env`(없으면 생성·필수값 검사) → `.venv`(없거나 다른 PC 것이면 생성·패키지 설치)
→ ESP32 포트 탐색(CH9102 등 USB 칩 ID) → 컨테이너 3개 → DB healthy → Tailscale 주소 확인(처음이면 `GRAFANA_ROOT_URL` 자동 설정)
→ Grafana 계정 동기화 → 수집기. 공통 함수는 `_common.ps1`.
- 수집기는 start 창에서 실행됨. 그 창에서 Ctrl+C 하면 수집기만 꺼지고 컨테이너는 유지
- stop 은 `collector/stop.flag` 를 만들어 수집기가 스스로 종료하게 함 (Windows 는 다른 창에 Ctrl+C 를 보낼 수 없음).
  20초 안에 안 끝나면 강제 종료
- stop 은 볼륨을 지우지 않음 (데이터·Grafana 계정·Tailscale 로그인 유지)
- start 는 매번 Grafana 관리자·조회 계정 비밀번호를 `.env` 값으로 맞춤 → `.env` 를 고치면 stop → start 만 하면 됨
  (단, `POSTGRES_*`, `COLLECTOR_PASSWORD`, `GRAFANA_DB_PASSWORD` 는 DB 최초 생성 때만 적용되므로 바꾸지 말 것)
- `.ps1` 실행이 정책으로 막히면 `.cmd` 를 쓰거나 `powershell -ExecutionPolicy Bypass -File .\start.ps1`

## 기동 / 정지 (docker 명령 직접)
```bash
docker compose up -d          # 기동
docker compose ps             # 상태 (timescaledb: healthy)
docker compose down           # 정지 (데이터 유지)
docker compose down -v        # 정지 + 데이터 전체 삭제 (스키마 재생성 시)
```

## 검증
```bash
# Git Bash
docker compose exec -T timescaledb psql -U postgres -d wasabot < db/verify.sql
# PowerShell (`<` 리다이렉트 미지원)
Get-Content db/verify.sql -Raw | docker compose exec -T timescaledb psql -U postgres -d wasabot
```
마지막 항목에서 `n = 1` 이 나오면 정상 (같은 행 2개 INSERT → 중복 제거 → 연속집계 실시간 반영).
PowerShell 5.1은 stdin을 CP949로 넘기므로 `.sql` 파일에 한글을 넣지 말 것.
Grafana: http://localhost:3000 (admin / `.env`의 `GRAFANA_ADMIN_PASSWORD`)

## 더미 데이터 생성기
센서 없이 파이프라인을 검증할 때 씀. `device_id = 'dummy'`로 기록되므로 실제 데이터와 섞이지 않음.
`.venv` 는 start 가 만들어 둠 (`.\start.ps1 -CheckOnly` 로는 만들지 않으니 한 번은 start 실행).
```bash
.venv/Scripts/python tools/dummy_gen.py backfill --days 3          # 과거 3일치
.venv/Scripts/python tools/dummy_gen.py live                        # 10초마다 실시간
.venv/Scripts/python tools/dummy_gen.py live --fault stuck          # 장애 주입: stuck|high|low|dropout
.venv/Scripts/python tools/dummy_gen.py live --fault dropout --fault-metric co2
.venv/Scripts/python tools/dummy_gen.py purge                       # 더미 데이터 삭제
```
연속집계 정책은 최근 7일만 갱신하므로, 그보다 오래된 구간에 넣은 데이터는
`CALL refresh_continuous_aggregate('readings_5m', 시작, 끝)` 으로 직접 갱신해야 집계에 반영됨
(생성기 backfill/purge는 자동으로 처리함).

## 시리얼 수집기
ESP32 → USB 시리얼 → 10초마다 일괄 INSERT. DB가 죽어 있으면 `collector/buffer.db`(SQLite)에 쌓았다가
복구되면 오래된 것부터 재전송함 (중복은 ON CONFLICT 로 무시).
```bash
.venv/Scripts/python collector/collector.py --port COM3 --device esp32-a
```
- 수집기가 COM 포트를 잡고 있으면 **펌웨어 업로드 불가** → 업로드 전에 Ctrl+C 로 종료
- 포트를 열 때 DTR/RTS 를 내려서 ESP32 가 리셋되지 않게 함
- 기록되는 이벤트: `collector_start/stop`, `serial_connected/lost`, `data_silent/resumed`(60초 무응답),
  `boot`, `sensor_error/recovered`(DS18B20 -127·85, 범위 밖 값), 펌웨어 `E` 줄

### 시리얼 프로토콜 v1 (펌웨어가 출력해야 하는 형식)
```
R,<sensor_id>,<metric>,<value>     측정값    R,ds18b20-28E6E7A676250B8E,water_temperature,12.94
E,<sensor_id>,<kind>,<message>     센서 오류  E,scd30,read_fail,data not ready
B,<fw_version>                     부팅      B,0.2.0
```
이 세 접두어로 시작하지 않는 줄은 무시되므로 디버그 출력은 자유롭게 섞어도 됨.
`sensor_id`/`metric` 은 영문·숫자·`_.-` 만, 64자 이내.

### 하드웨어 없이 테스트
```bash
.venv/Scripts/python tools/fake_esp32.py                       # 터미널 1 (--unplug : DS18B20 -127 흉내)
.venv/Scripts/python collector/collector.py --port socket://127.0.0.1:7777 --device fake   # 터미널 2
.venv/Scripts/python tools/dummy_gen.py --device fake purge    # 정리
```

## 대시보드 · 알림
파일로 provisioning 되므로 컨테이너를 다시 만들어도 유지됨.
- 대시보드: http://localhost:3000/d/wasabot-main (`grafana/provisioning/dashboards/wasabot.json`)
  - 상단 `장치` 드롭다운으로 device 선택. 짧은 구간은 원본, 긴 구간(간격 5분 이상)은 `readings_5m` 사용
  - warn/error 이벤트는 그래프 위에 주황색 주석으로 표시
- 알림 규칙: `grafana/provisioning/alerting/rules.yml` (1분마다 평가)

| 규칙 | 조건 | 비고 |
|---|---|---|
| 온도 범위 이탈 | `*_temperature` 최근값 < 0℃ 또는 > 40℃ | 1분 지속 시 발송 |
| 센서 값 고정 | 구간 내 max − min = 0 | 수온 60분, 그 외 10분 |
| 데이터 결측 | 마지막 수신 후 2분 초과 | 최근 1시간 안에 들어온 시계열만 |

- Discord: `.env` 의 `DISCORD_WEBHOOK_URL` 에 웹후크 URL 을 넣고 stop → start (또는 `docker compose up -d grafana`)
  (형식은 `alerting/notify.yml` 의 템플릿, 같은 장치·규칙은 한 메시지로 묶임)
- 테스트: `tools/dummy_gen.py --device dummy-x live --fault high` 등 → 1~2분 뒤 발송.
  끝나면 `--device dummy-x purge`

## 원격 접속 (Tailscale)
`docker compose up -d` 하면 tailscale 컨테이너가 tailnet 에 `TS_HOSTNAME`(기본 `wasabot`) 장치로 참가해
**https://<TS_HOSTNAME>.<tailnet 이름>.ts.net** → Grafana 로 연결함. `stop`/`down` 하면 같이 닫힘.
실제 주소는 start 가 출력하고, 처음이면 `.env` 의 `GRAFANA_ROOT_URL` 에 자동으로 적음.
- tailnet 에 초대된 기기(Tailscale 앱 로그인)에서만 접속 가능. funnel(인터넷 공개)은 꺼 둠
- Grafana 만 전달하고 DB(5432)는 전달하지 않음
- 모든 컨테이너 `restart: "no"` → PC 재부팅 후 자동으로 켜지지 않음 (`docker compose up -d` 필요)

처음 설정 / 장치를 새로 등록할 때:
1. Tailscale 관리 콘솔 DNS 에서 MagicDNS, HTTPS Certificates 켜기
2. Settings → Keys 에서 auth key 발급 (Reusable·Ephemeral 끔) → `.env` 의 `TS_AUTHKEY`
   - 링크 로그인은 컨테이너가 60초만 기다리고 종료되므로 auth key 를 쓸 것
3. 같은 tailnet 에 서버가 이미 있으면 `TS_HOSTNAME` 을 다르게 (예: `wasabot-b`). 같은 이름이면 `wasabot-1` 처럼 바뀜
4. start → Machines 에서 새 장치의 Disable key expiry
5. 인증 상태는 `tailscale-state` 볼륨에 저장됨. `down -v` 하면 지워지므로 2~4 다시 필요
6. `GRAFANA_ROOT_URL` 이 실제 주소와 다르면 start 가 경고함 (tailnet 이름을 바꾼 경우 등) → `.env` 수정

팀 공유 조회 계정: start 가 매번 실행 (직접 실행: `.venv/Scripts/python tools/grafana_setup.py`)
- `.env` 의 `GRAFANA_VIEWER_USER` / `GRAFANA_VIEWER_PASSWORD` 로 Viewer 계정 생성 (없으면 비밀번호 자동 생성)
- 로그인하면 홈으로 '와사비 계측' 대시보드가 바로 열림
- 대시보드 조회만 가능. 대시보드·알림·사용자 수정 불가 (데이터소스 설정은 보이지만 비밀번호는 안 보임)
- 비밀번호를 바꾸려면 `.env` 값을 고치고 스크립트를 다시 실행. Grafana 볼륨을 새로 만든 뒤에도 다시 실행

## 접속 정보
| 용도 | 계정 | 권한 |
|---|---|---|
| 관리 | `postgres` | 전체 |
| 수집기 | `collector` | `sensor_readings`, `events` 쓰기 / `calibrations` 읽기 |
| Grafana | `grafana_reader` | 읽기 전용 |

DB: `localhost:5432/wasabot` (외부 노출 없음, 127.0.0.1에만 바인딩)

## 주의
- DB 드라이버는 순수 Python 인 `pg8000` 을 씀. `psycopg[binary]` 같은 C 확장 패키지는 Windows 11
  스마트 앱 컨트롤(켜짐 상태)이 `.pyd` 를 차단해 `애플리케이션 제어 정책에서 이 파일을 차단했습니다` 오류가 남.
  새 Python 패키지를 추가할 때도 C 확장이 없는지 확인할 것.
- `db/init/*` 는 **볼륨이 비어 있을 때만** 실행됨. 스키마를 고치면 `down -v` 후 재기동.
- DB 파일은 Docker named volume에 저장됨 (OneDrive 동기화 대상 아님).
