# 와사비 계측 서버 시작: Docker(DB·Grafana·Tailscale) → 수집기
#   .\start.ps1                     기본 (COM3, esp32-a)
#   .\start.ps1 -Port COM4          포트 지정
#   .\start.ps1 -NoCollector        컨테이너만 켜기
# 시작할 때마다 Grafana 관리자·조회 계정 비밀번호를 .env 값으로 맞춤.
# 수집기는 이 창에서 실행됨. Ctrl+C 로 수집기만 종료(컨테이너는 유지) → 전부 끄려면 stop.ps1
param(
    [string]$Port = "COM3",
    [string]$Device = "esp32-a",
    [switch]$NoCollector
)

# 실패는 $LASTEXITCODE 로 직접 판단 (5.1 에서 Stop + 2>$null 조합은 정상 stderr 도 예외로 만듦)
$ErrorActionPreference = "Continue"
Set-Location $PSScriptRoot

function Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Fail($msg) { Write-Host "[오류] $msg" -ForegroundColor Red; exit 1 }

# ---------------------------------------------------------------- Docker
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    $bin = Join-Path $env:LOCALAPPDATA "Programs\DockerDesktop\resources\bin"
    if (Test-Path (Join-Path $bin "docker.exe")) { $env:Path = "$bin;$env:Path" }
    else { Fail "docker 명령을 찾을 수 없음. Docker Desktop 설치를 확인하세요." }
}

function Test-DockerEngine {
    docker info --format "{{.ServerVersion}}" 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

Step "Docker 엔진 확인"
if (-not (Test-DockerEngine)) {
    $desktop = Join-Path $env:LOCALAPPDATA "Programs\DockerDesktop\Docker Desktop.exe"
    if (-not (Test-Path $desktop)) { $desktop = "C:\Program Files\Docker\Docker\Docker Desktop.exe" }
    Write-Host "Docker Desktop 실행 중... (최대 3분)"
    Start-Process $desktop
    $deadline = (Get-Date).AddMinutes(3)
    while (-not (Test-DockerEngine)) {
        if ((Get-Date) -gt $deadline) { Fail "Docker 엔진이 3분 안에 켜지지 않음" }
        Start-Sleep -Seconds 3
    }
}
Write-Host "OK"

Step "컨테이너 시작 (timescaledb, grafana, tailscale)"
docker compose up -d
if ($LASTEXITCODE -ne 0) { Fail "docker compose up 실패" }

Step "DB 준비 대기"
$deadline = (Get-Date).AddSeconds(90)
do {
    Start-Sleep -Seconds 2
    $health = docker inspect -f "{{.State.Health.Status}}" wasabot-timescaledb-1 2>$null
    if ((Get-Date) -gt $deadline) { Fail "DB 가 90초 안에 healthy 가 되지 않음 (docker compose logs timescaledb 확인)" }
} while ($health -ne "healthy")
Write-Host "OK"

$python = Join-Path $PSScriptRoot ".venv\Scripts\python.exe"
if (-not (Test-Path $python)) { Fail ".venv 가 없음. README 의 venv 설치 절차를 먼저 실행하세요." }

# ---------------------------------------------------------------- Grafana 계정 ← .env
# 관리자 비밀번호는 Grafana 를 처음 만들 때만 .env 에서 적용되고, 조회 계정은 스크립트로 만든 것이라
# 매번 .env 기준으로 맞춤. (.env 를 고친 뒤 stop → start 만 하면 반영됨)
Step "Grafana 계정을 .env 와 동기화"
$deadline = (Get-Date).AddSeconds(60)
$ready = $false
while (-not $ready) {
    try {
        $r = Invoke-WebRequest -UseBasicParsing -TimeoutSec 3 http://127.0.0.1:3000/api/health
        $ready = ($r.StatusCode -eq 200)
    } catch { }
    if (-not $ready) {
        if ((Get-Date) -gt $deadline) { break }
        Start-Sleep -Seconds 2
    }
}
if (-not $ready) {
    Write-Host "[주의] Grafana 가 60초 안에 응답하지 않아 계정 동기화를 건너뜀" -ForegroundColor Yellow
} else {
    # 비밀번호는 컨테이너 환경변수(.env 에서 주입)에서 바로 넘김 → 화면·명령줄에 노출 안 됨
    docker compose exec -T grafana sh -c 'printenv GF_SECURITY_ADMIN_PASSWORD | grafana cli admin reset-admin-password --password-from-stdin' *> $null
    if ($LASTEXITCODE -eq 0) { Write-Host "관리자(admin) 비밀번호: .env 값으로 설정" }
    else { Write-Host "[주의] 관리자 비밀번호 동기화 실패 (docker compose logs grafana 확인)" -ForegroundColor Yellow }

    & $python (Join-Path $PSScriptRoot "tools\grafana_setup.py")
    if ($LASTEXITCODE -ne 0) { Write-Host "[주의] 조회 계정 동기화 실패" -ForegroundColor Yellow }
}

docker compose ps --format "table {{.Service}}\t{{.Status}}"

$rootUrl = (Get-Content .env | Where-Object { $_ -match '^GRAFANA_ROOT_URL=' }) -replace '^GRAFANA_ROOT_URL=', ''
Write-Host ""
Write-Host "Grafana (이 PC) : http://localhost:3000"
if ($rootUrl) { Write-Host "Grafana (원격)  : $rootUrl" }

if ($NoCollector) { Write-Host "`n수집기는 실행하지 않음 (-NoCollector)"; exit 0 }

# ---------------------------------------------------------------- 수집기
$running = Get-CimInstance Win32_Process -Filter "Name = 'python.exe'" |
    Where-Object { $_.CommandLine -match 'collector[\\/]collector\.py' }
if ($running) {
    Write-Host "`n수집기가 이미 실행 중 (PID $($running.ProcessId -join ', ')). 새로 실행하지 않음." -ForegroundColor Yellow
    exit 0
}

$ports = [System.IO.Ports.SerialPort]::GetPortNames()
if ($ports -notcontains $Port) {
    Write-Host "`n[주의] $Port 가 보이지 않음 (현재: $($ports -join ', ')). ESP32 를 연결하면 자동으로 붙음." -ForegroundColor Yellow
}

Step "수집기 시작 ($Port, device=$Device)  — Ctrl+C: 수집기만 종료 / 전부 종료: stop.ps1"
& $python (Join-Path $PSScriptRoot "collector\collector.py") --port $Port --device $Device
