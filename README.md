# 와사비 스마트팜 계측 시스템 (wasabot)

ESP32 에 연결된 센서 값을 PC 로 받아 DB 에 저장하고, Grafana 대시보드·Discord 알림·원격 접속(Tailscale)으로 보는 시스템.

```
센서 ── ESP32 ──USB── 수집기(Python) ── TimescaleDB ── Grafana ──┬─ 브라우저 (이 PC: localhost:3000)
                                       (Docker)        (Docker)  ├─ Discord 알림
                                                                  └─ Tailscale ── 팀원 기기 (원격)
```

| 위치 | 센서 | 항목 |
|---|---|---|
| 수온 | DS18B20 | `water_temperature` |
| 실내 (재배 박스 안) | SCD30 | `air_temperature`, `air_humidity`, `co2` |
| 외기 (박스 밖) | SHT31-D | `ambient_temperature`, `ambient_humidity` |

| 폴더 | 내용 |
|---|---|
| `server/` | 서버 (DB·Grafana·Tailscale·수집기·시작/종료 스크립트). 상세: [server/README.md](server/README.md) |
| `wasabi-monitor/` | ESP32 펌웨어 (PlatformIO). 장비는 이미 업로드된 상태로 전달됨 |

---

## 처음 받았을 때 (Windows)

### 1. 설치할 것
| 프로그램 | 비고 |
|---|---|
| [Docker Desktop](https://www.docker.com/products/docker-desktop/) | 설치 후 재부팅. 작업관리자 → 성능 → CPU 에서 **가상화: 사용** 이어야 함 (꺼져 있으면 BIOS 에서 켜기) |
| [Python 3.10 이상](https://www.python.org/downloads/) | 설치 화면에서 **Add python.exe to PATH** 체크 |
| [Git](https://git-scm.com/download/win) | 코드 받기용 |

### 2. 코드 받기
**반드시 `git clone` 으로** 받으세요.
```bash
git clone https://github.com/whataten/wasabot.git
```
- 다른 PC 의 폴더를 통째로 복사하면 그 PC 의 비밀번호(`.env`)·Python 환경(`.venv`)·미전송 데이터(`buffer.db`)까지 따라옴
- GitHub 에서 ZIP 으로 받으면 Windows 가 스크립트 실행을 막을 수 있음

### 3. ESP32 연결
USB 로 PC 에 연결. 장치 관리자 → 포트(COM & LPT) 에 `USB-Enhanced-SERIAL CH9102 (COMx)` 가 보이면 OK.
보이지 않으면 CH9102(CH343) 드라이버 설치.

### 4. 시작
`wasabot\server` 폴더의 **`start.cmd` 더블클릭** (또는 PowerShell 에서 `.\start.ps1`).

처음 실행하면 자동으로:
- `server\.env` 생성 (DB·Grafana 비밀번호는 무작위)
- Python 가상환경 생성 + 패키지 설치
- ESP32 포트 탐색
- Docker 이미지 내려받기 (수 분 걸림) → DB·Grafana 시작

창 마지막에 수집기 로그가 5초마다 올라오면 정상. **이 창을 닫으면 수집이 멈춤.**

준비만 점검하려면: `.\start.ps1 -CheckOnly`

### 5. 대시보드 보기
http://localhost:3000 → 아이디 `admin`, 비밀번호는 `server\.env` 의 `GRAFANA_ADMIN_PASSWORD`

### 6. (선택) Discord 알림
`server\.env` 의 `DISCORD_WEBHOOK_URL` 에 웹후크 URL 을 넣고 stop → start.
(Discord 채널 설정 → 연동 → 웹후크 → 새 웹후크 → URL 복사)

### 7. (선택) 원격 접속 — Tailscale
1. [Tailscale](https://login.tailscale.com) 관리 콘솔 → DNS 에서 **MagicDNS**, **HTTPS Certificates** 켜기
2. Settings → Keys → **Generate auth key** (Reusable·Ephemeral 끔) → `server\.env` 의 `TS_AUTHKEY` 에 붙여 넣기
3. 같은 tailnet 에 다른 서버가 이미 `wasabot` 이름을 쓰고 있으면 `.env` 의 `TS_HOSTNAME` 을 다르게 (예: `wasabot-b`)
4. stop → start. 창에 `Grafana (원격) : https://....ts.net` 이 나오면 성공
5. 관리 콘솔 Machines 에서 새 장치의 **Disable key expiry**
6. 접속할 기기에 Tailscale 앱을 설치하고 같은 tailnet 으로 로그인 → 위 주소로 접속 (조회 계정 `viewer`, 비밀번호는 `.env` 의 `GRAFANA_VIEWER_PASSWORD`)

---

## 평소 사용
| 하고 싶은 것 | 방법 (`server` 폴더) |
|---|---|
| 시작 | `start.cmd` 더블클릭 / `.\start.ps1` |
| 전부 종료 | `stop.cmd` 더블클릭 / `.\stop.ps1` |
| 수집기만 종료 (펌웨어 업로드 전) | `.\stop.ps1 -KeepDocker` |
| ESP32 포트가 자동으로 안 잡힐 때 | `.\start.ps1 -Port COM5` |

- 재부팅 후 자동으로 켜지지 않음 → 다시 `start`
- 종료해도 데이터·설정은 유지됨 (Docker 볼륨)

## 문제 해결
| 증상 | 확인 |
|---|---|
| `[오류] .env 의 필수 값이...` | `server\.env` 를 열어 표시된 항목 채우기. 처음이면 `.env` 를 지우고 start (자동 생성) |
| `.env 가 없는데 이 PC 에 기존 DB 가 있음` | 예전 `.env` 를 되돌려 놓기. 데이터를 버리려면 `docker compose down -v` 후 start |
| `docker compose up 실패` | 다른 프로그램이 5432(PostgreSQL)·3000 포트를 쓰는지 확인 |
| `ESP32 를 찾지 못함` | USB 케이블·드라이버 확인, 또는 `-Port COMx` 로 지정 |
| 수집기 로그가 안 올라옴 | 시리얼 모니터 등 다른 프로그램이 COM 포트를 잡고 있지 않은지 확인 |
| 원격 주소가 "찾을 수 없음" | 접속 기기의 Tailscale 이 Connected 인지, 같은 tailnet 인지. PC 브라우저는 "보안 DNS 사용" 끄기 |
| `애플리케이션 제어 정책에서 이 파일을 차단했습니다` | Windows 스마트 앱 컨트롤. 이 프로젝트는 순수 Python 패키지만 써서 정상이라면 안 남. 패키지를 새로 추가했다면 C 확장이 없는지 확인 |
