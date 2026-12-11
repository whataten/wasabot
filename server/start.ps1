# 와사비 계측 서버 시작: 준비 점검 → Docker(DB·Grafana·Tailscale) → 수집기
#   .\start.ps1                     기본 (ESP32 포트 자동 탐색, device esp32-a)
#   .\start.ps1 -Port COM4          포트 직접 지정
#   .\start.ps1 -NoCollector        컨테이너만 켜기
#   .\start.ps1 -CheckOnly          준비 상태만 점검하고 아무것도 켜지 않음
#
# 처음 받은 PC 에서도 이것 하나로 시작됨:
#   .env 없으면 생성(비밀번호 무작위) · .venv 없으면 생성+패키지 설치 · Tailscale 주소 자동 설정
# 시작할 때마다 Grafana 관리자·조회 계정 비밀번호를 .env 값으로 맞춤.
# 수집기는 이 창에서 실행됨. Ctrl+C 로 수집기만 종료(컨테이너는 유지) → 전부 끄려면 stop.ps1
param(
    [string]$Port = "",
    [string]$Device = "esp32-a",
    [switch]$NoCollector,
    [switch]$CheckOnly
)

# 실패는 $LASTEXITCODE 로 직접 판단 (5.1 에서 Stop + 2>$null 조합은 정상 stderr 도 예외로 만듦)
$ErrorActionPreference = "Continue"
Set-Location $PSScriptRoot
. (Join-Path $PSScriptRoot "_common.ps1")

# ---------------------------------------------------------------- 1. Docker 엔진
Step "Docker 엔진 확인"
if (-not (Use-DockerCli)) { Fail "docker 명령을 찾을 수 없음. Docker Desktop 을 설치하세요 (README 참고)." }
if (-not (Test-DockerEngine)) {
    if ($CheckOnly) { Fail "Docker 엔진이 꺼져 있음. Docker Desktop 을 실행하세요." }
    $desktop = Get-DockerDesktopExe
    if (-not $desktop) { Fail "Docker Desktop 실행 파일을 찾을 수 없음" }
    Write-Host "Docker Desktop 실행 중... (최대 3분)"
    Start-Process $desktop
    $deadline = (Get-Date).AddMinutes(3)
    while (-not (Test-DockerEngine)) {
        if ((Get-Date) -gt $deadline) { Fail "Docker 엔진이 3분 안에 켜지지 않음" }
        Start-Sleep -Seconds 3
    }
}
Write-Host "OK"

# ---------------------------------------------------------------- 2. .env
Step "설정 파일(.env) 확인"
if ($CheckOnly -and -not (Test-Path $script:EnvPath)) {
    Warn ".env 없음 → start 하면 무작위 비밀번호로 자동 생성됨"
} else {
    Initialize-EnvFile
    $envMap = Test-EnvFile
    Write-Host "OK"
}

# ---------------------------------------------------------------- 3. Python 가상환경
Step "Python 가상환경 확인"
if ($CheckOnly) {
    if (Test-VenvUsable) { Write-Host "OK" }
    elseif (Find-BasePython) { Warn ".venv 없음(또는 다른 PC 에서 복사됨) → start 하면 자동으로 만듦" }
    else { Warn "Python 3.10 이상이 없음 → https://www.python.org/downloads/ 에서 설치 필요" }
} else {
    $python = Initialize-Venv
    Write-Host "OK"
}

# ---------------------------------------------------------------- 4. ESP32 포트
Step "ESP32 시리얼 포트 찾기"
if ($Port) {
    Write-Host "지정한 포트 사용: $Port"
} else {
    $found = @(Find-EspPorts)
    if ($found.Count -eq 1) {
        $Port = $found[0].Port
        Write-Host "찾음: $($found[0].Name)"
    } elseif ($found.Count -gt 1) {
        Write-Host "ESP32 로 보이는 포트가 여러 개:"
        $found | ForEach-Object { Write-Host "  $($_.Name)" }
        $Port = $found[0].Port
        Warn "$Port 를 사용. 다른 포트면 .\start.ps1 -Port COMx 로 지정"
    } else {
        $all = [System.IO.Ports.SerialPort]::GetPortNames()
        Warn ("ESP32 를 찾지 못함 (현재 포트: $(if ($all) { $all -join ', ' } else { '없음' })).`n" +
              "       USB 연결·드라이버(CH9102)를 확인하거나 .\start.ps1 -Port COMx 로 지정")
        $Port = "COM3"     # 수집기는 포트가 생길 때까지 재시도함
    }
}

if ($CheckOnly) { Write-Host "`n점검 완료 (-CheckOnly: 아무것도 켜지 않음)"; exit 0 }

# ---------------------------------------------------------------- 5. 컨테이너
Step "컨테이너 시작 (timescaledb, grafana, tailscale)"
docker compose up -d
if ($LASTEXITCODE -ne 0) {
    Fail ("docker compose up 실패. 5432·3000 포트를 다른 프로그램(PostgreSQL, 다른 Grafana 등)이 쓰고 있는지 확인하세요.`n" +
          "       docker compose logs 로 원인 확인")
}

Step "DB 준비 대기"
$deadline = (Get-Date).AddSeconds(90)
do {
    Start-Sleep -Seconds 2
    $health = docker inspect -f "{{.State.Health.Status}}" wasabot-timescaledb-1 2>$null
    if ((Get-Date) -gt $deadline) { Fail "DB 가 90초 안에 healthy 가 되지 않음 (docker compose logs timescaledb 확인)" }
} while ($health -ne "healthy")
Write-Host "OK"

# ---------------------------------------------------------------- 6. Tailscale (원격 접속)
Step "Tailscale 원격 접속 확인"
$ts = Get-TailscaleStatus
$rootUrl = $envMap["GRAFANA_ROOT_URL"]
switch ($ts.State) {
    "Running" {
        Write-Host "접속 주소: $($ts.Url)"
        if (Test-Placeholder $rootUrl) {
            # 처음 설치: 실제 주소를 .env 에 적고 Grafana 를 그 주소로 다시 만듦 (알림 링크·로그인 리다이렉트용)
            Set-EnvValue $script:EnvPath "GRAFANA_ROOT_URL" $ts.Url
            $rootUrl = $ts.Url
            Write-Host ".env 의 GRAFANA_ROOT_URL 을 이 주소로 설정, Grafana 재생성"
            docker compose up -d grafana 2>&1 | Out-Null
        } elseif ($rootUrl.TrimEnd("/") -ne $ts.Url) {
            Warn ("GRAFANA_ROOT_URL($rootUrl) 이 실제 주소와 다름 → Discord 알림의 대시보드 링크가 열리지 않음.`n" +
                  "       .env 의 GRAFANA_ROOT_URL 을 $($ts.Url) 로 고친 뒤 다시 start")
        }
    }
    { $_ -in "NeedsLogin", "NeedsMachineAuth" } {
        Warn ("Tailscale 로그인 안 됨 → 원격 접속 불가 (이 PC 의 localhost:3000 은 정상).`n" +
              "       Tailscale 관리 콘솔에서 auth key 를 발급해 .env 의 TS_AUTHKEY 에 넣고 다시 start (README 참고)")
    }
    default {
        Warn "Tailscale 상태를 확인하지 못함 (docker compose logs tailscale 확인). 이 PC 의 localhost:3000 은 정상"
    }
}

# ---------------------------------------------------------------- 7. Grafana 계정 ← .env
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
    Warn "Grafana 가 60초 안에 응답하지 않아 계정 동기화를 건너뜀"
} else {
    # 비밀번호는 컨테이너 환경변수(.env 에서 주입)에서 바로 넘김 → 화면·명령줄에 노출 안 됨
    docker compose exec -T grafana sh -c 'printenv GF_SECURITY_ADMIN_PASSWORD | grafana cli admin reset-admin-password --password-from-stdin' *> $null
    if ($LASTEXITCODE -eq 0) { Write-Host "관리자(admin) 비밀번호: .env 값으로 설정" }
    else { Warn "관리자 비밀번호 동기화 실패 (docker compose logs grafana 확인)" }

    & $python (Join-Path $PSScriptRoot "tools\grafana_setup.py")
    if ($LASTEXITCODE -ne 0) { Warn "조회 계정 동기화 실패" }
}

docker compose ps --format "table {{.Service}}\t{{.Status}}"
Write-Host ""
Write-Host "Grafana (이 PC) : http://localhost:3000"
if ($ts.State -eq "Running") { Write-Host "Grafana (원격)  : $($ts.Url)" }

if ($NoCollector) { Write-Host "`n수집기는 실행하지 않음 (-NoCollector)"; exit 0 }

# ---------------------------------------------------------------- 8. 수집기
$running = Get-CimInstance Win32_Process -Filter "Name = 'python.exe'" |
    Where-Object { $_.CommandLine -match 'collector[\\/]collector\.py' }
if ($running) {
    Warn "수집기가 이미 실행 중 (PID $($running.ProcessId -join ', ')). 새로 실행하지 않음."
    exit 0
}

Step "수집기 시작 ($Port, device=$Device)  — Ctrl+C: 수집기만 종료 / 전부 종료: stop.ps1"
& $python (Join-Path $PSScriptRoot "collector\collector.py") --port $Port --device $Device
