# 와사비 계측 서버 종료: 수집기(남은 데이터 저장 후) → 컨테이너
#   .\stop.ps1            수집기 + 컨테이너 종료 (데이터·설정·Tailscale 로그인 유지)
#   .\stop.ps1 -KeepDocker 수집기만 종료
# 볼륨(데이터)은 절대 지우지 않음. 전부 지우려면 직접 `docker compose down -v`.
param(
    [switch]$KeepDocker
)

# 실패는 $LASTEXITCODE 로 직접 판단 (5.1 에서 Stop + 2>$null 조합은 정상 stderr 도 예외로 만듦)
$ErrorActionPreference = "Continue"
Set-Location $PSScriptRoot

function Step($msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }

# ---------------------------------------------------------------- 수집기
Step "수집기 종료"
$procs = Get-CimInstance Win32_Process -Filter "Name = 'python.exe'" |
    Where-Object { $_.CommandLine -match 'collector[\\/]collector\.py' }
if (-not $procs) {
    Write-Host "실행 중인 수집기 없음"
} else {
    # stop.flag 를 만들면 수집기가 버퍼를 DB 에 저장하고 스스로 종료함
    $flag = Join-Path $PSScriptRoot "collector\stop.flag"
    New-Item -ItemType File -Path $flag -Force | Out-Null
    $ids = @($procs.ProcessId)
    Write-Host "종료 요청 보냄 (PID $($ids -join ', ')), 대기 중..."
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Process -Id $ids -ErrorAction SilentlyContinue) -and ((Get-Date) -lt $deadline)) {
        Start-Sleep -Milliseconds 500
    }
    $left = Get-Process -Id $ids -ErrorAction SilentlyContinue
    if ($left) {
        Write-Host "20초 안에 끝나지 않아 강제 종료 (최대 10초치 미저장 데이터 손실 가능)" -ForegroundColor Yellow
        $left | Stop-Process -Force
    } else {
        Write-Host "OK (남은 데이터 저장 후 종료)"
    }
    Remove-Item $flag -ErrorAction SilentlyContinue
}

if ($KeepDocker) { Write-Host "`n컨테이너는 유지 (-KeepDocker)"; exit 0 }

# ---------------------------------------------------------------- Docker
if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    $bin = Join-Path $env:LOCALAPPDATA "Programs\DockerDesktop\resources\bin"
    if (Test-Path (Join-Path $bin "docker.exe")) { $env:Path = "$bin;$env:Path" }
}
docker info --format "{{.ServerVersion}}" 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Host "`nDocker 엔진이 꺼져 있음 — 컨테이너도 이미 꺼진 상태"; exit 0 }

Step "컨테이너 종료 (데이터 유지)"
docker compose down
Write-Host "`n종료 완료. 다시 켜려면 start.ps1"
