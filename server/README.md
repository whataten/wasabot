# 데이터 서버 (TimescaleDB + Grafana)

## 최초 1회
1. Docker Desktop 설치 (WSL 2 backend), 재부팅
2. `.env.example` → `.env` 복사 후 비밀번호 변경 (이미 있으면 생략)

## 기동 / 정지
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
```bash
python -m venv .venv
.venv/Scripts/python -m pip install -r requirements.txt

.venv/Scripts/python tools/dummy_gen.py backfill --days 3          # 과거 3일치
.venv/Scripts/python tools/dummy_gen.py live                        # 10초마다 실시간
.venv/Scripts/python tools/dummy_gen.py live --fault stuck          # 장애 주입: stuck|high|low|dropout
.venv/Scripts/python tools/dummy_gen.py live --fault dropout --fault-metric co2
.venv/Scripts/python tools/dummy_gen.py purge                       # 더미 데이터 삭제
```
연속집계 정책은 최근 1일만 갱신하므로, 그보다 오래된 구간에 넣은 데이터는
`CALL refresh_continuous_aggregate('readings_5m', 시작, 끝)` 으로 직접 갱신해야 집계에 반영됨
(생성기 backfill/purge는 자동으로 처리함. 수집기의 SQLite 재전송도 같은 문제가 있음).

## 접속 정보
| 용도 | 계정 | 권한 |
|---|---|---|
| 관리 | `postgres` | 전체 |
| 수집기 | `collector` | `sensor_readings`, `events` 쓰기 / `calibrations` 읽기 |
| Grafana | `grafana_reader` | 읽기 전용 |

DB: `localhost:5432/wasabot` (외부 노출 없음, 127.0.0.1에만 바인딩)

## 주의
- `db/init/*` 는 **볼륨이 비어 있을 때만** 실행됨. 스키마를 고치면 `down -v` 후 재기동.
- DB 파일은 Docker named volume에 저장됨 (OneDrive 동기화 대상 아님).
