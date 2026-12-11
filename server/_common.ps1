# start.ps1 / stop.ps1 공통 함수 (직접 실행하지 않음, dot-source 로 불러 씀)
#
# 다른 PC 에서 처음 받아도 동작하도록:
#   - Docker CLI 위치 찾기 (사용자 설치 / 모든 사용자 설치)
#   - .env 가 없으면 무작위 비밀번호로 생성, 있으면 필수 값 검사
#   - Python 가상환경(.venv)이 없거나 다른 PC 에서 복사된 것이면 다시 만들고 패키지 설치
#   - ESP32 USB 시리얼 포트 자동 탐색
#   - Tailscale 로그인 상태·실제 접속 주소 확인

$script:ServerDir   = $PSScriptRoot
$script:EnvPath     = Join-Path $PSScriptRoot ".env"
$script:EnvExample  = Join-Path $PSScriptRoot ".env.example"
$script:VenvDir     = Join-Path $PSScriptRoot ".venv"
$script:VenvPython  = Join-Path $PSScriptRoot ".venv\Scripts\python.exe"
$script:DbVolume    = "wasabot_tsdb-data"          # compose 프로젝트명(wasabot) + 볼륨명

function Step($msg)  { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Warn($msg)  { Write-Host "[주의] $msg" -ForegroundColor Yellow }
function Fail($msg)  { Write-Host "[오류] $msg" -ForegroundColor Red; exit 1 }

# ============================================================== Docker
# Docker Desktop 은 "사용자 설치"(LOCALAPPDATA) 와 "모든 사용자 설치"(Program Files) 두 위치가 있음.
# 설치 직후에는 열려 있던 창의 PATH 에 아직 반영되지 않았을 수 있어 직접 찾아서 추가.
function Use-DockerCli {
    if (Get-Command docker -ErrorAction SilentlyContinue) { return $true }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\DockerDesktop\resources\bin"),
        (Join-Path $env:ProgramFiles "Docker\Docker\resources\bin")
    )
    foreach ($bin in $candidates) {
        if (Test-Path (Join-Path $bin "docker.exe")) { $env:Path = "$bin;$env:Path"; return $true }
    }
    return $false
}

function Get-DockerDesktopExe {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\DockerDesktop\Docker Desktop.exe"),
        (Join-Path $env:ProgramFiles "Docker\Docker\Docker Desktop.exe")
    )
    foreach ($exe in $candidates) { if (Test-Path $exe) { return $exe } }
    return $null
}

function Test-DockerEngine {
    docker info --format "{{.ServerVersion}}" 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Test-DockerVolume($name) {
    docker volume inspect $name 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

# ============================================================== .env
function Read-EnvFile($path) {
    $map = [ordered]@{}
    foreach ($line in [IO.File]::ReadAllLines($path)) {
        $t = $line.Trim()
        if ($t -eq "" -or $t.StartsWith("#") -or -not $t.Contains("=")) { continue }
        $i = $t.IndexOf("=")
        $map[$t.Substring(0, $i).Trim()] = $t.Substring($i + 1).Trim()
    }
    return $map
}

# .env 는 docker compose 가 읽으므로 BOM 없는 UTF-8 로 저장
function Write-TextNoBom($path, $text) {
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding($false)))
}

function Set-EnvValue($path, $key, $value) {
    $lines = [IO.File]::ReadAllLines($path)
    $found = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^\s*$([regex]::Escape($key))\s*=") { $lines[$i] = "$key=$value"; $found = $true }
    }
    if (-not $found) { $lines += "$key=$value" }
    Write-TextNoBom $path (($lines -join "`r`n") + "`r`n")
}

function New-RandomSecret([int]$length = 24) {
    $chars = [char[]]"ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789"
    $bytes = New-Object byte[] $length
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    return -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
}

# 필수 값: 비어 있거나 예시 값이면 시작 불가
$script:RequiredEnv = @("POSTGRES_DB", "POSTGRES_USER", "POSTGRES_PASSWORD",
                        "COLLECTOR_PASSWORD", "GRAFANA_DB_PASSWORD", "GRAFANA_ADMIN_PASSWORD")

function Test-Placeholder($value) {
    return ([string]::IsNullOrWhiteSpace($value) -or $value -eq "change-me" -or $value -match "xxxx")
}

# .env 가 없으면 .env.example 에서 만들고 비밀번호를 무작위로 채움.
# 단, 이 PC 에 이미 DB 볼륨이 있으면 만들지 않음 (DB 계정 비밀번호는 처음 만들 때 고정되므로
# 새 비밀번호로는 접속할 수 없음 → 예전 .env 를 되살려야 함)
function Initialize-EnvFile {
    if (Test-Path $script:EnvPath) { return }
    if (-not (Test-Path $script:EnvExample)) { Fail ".env 와 .env.example 이 모두 없음" }
    if (Test-DockerVolume $script:DbVolume) {
        Fail (".env 가 없는데 이 PC 에 기존 DB($($script:DbVolume))가 있음.`n" +
              "       DB 비밀번호가 처음 만든 .env 값으로 고정돼 있으므로 예전 .env 를 server 폴더에 되돌려 놓으세요.`n" +
              "       (데이터를 버리고 새로 시작하려면: docker compose down -v 후 다시 start)")
    }
    $text = [IO.File]::ReadAllText($script:EnvExample)
    $lines = $text -split "`r?`n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*([A-Z_]+)\s*=\s*change-me\s*$') {
            $lines[$i] = "$($Matches[1])=$(New-RandomSecret)"
        }
    }
    Write-TextNoBom $script:EnvPath (($lines -join "`r`n").TrimEnd() + "`r`n")
    Write-Host ".env 를 새로 만들었음 (DB·Grafana 비밀번호는 무작위로 생성)" -ForegroundColor Green
}

# 반환: 오류가 있으면 exit. 경고는 출력만.
function Test-EnvFile {
    $envMap = Read-EnvFile $script:EnvPath
    $errors = @()
    foreach ($k in $script:RequiredEnv) {
        if (-not $envMap.Contains($k) -or (Test-Placeholder $envMap[$k])) { $errors += $k }
    }
    if ($errors.Count) {
        Fail (".env 의 필수 값이 비어 있거나 예시 값(change-me)임: $($errors -join ', ')`n" +
              "       server\.env 를 열어 채우세요. (처음이라면 .env 를 지우고 start 하면 자동 생성됨)")
    }
    if (Test-Placeholder $envMap["DISCORD_WEBHOOK_URL"]) {
        Warn "DISCORD_WEBHOOK_URL 이 설정되지 않음 → Discord 알림이 발송되지 않음 (README 참고)"
    }
    return $envMap
}

# ============================================================== Python 가상환경
# 다른 PC 에서 복사해 온 .venv 는 원래 PC 의 Python 경로를 가리켜 실행되지 않으므로 다시 만듦.
function Find-BasePython {
    $found = @()
    if (Get-Command py -ErrorAction SilentlyContinue) {
        $exe = (& py -3 -c "import sys; print(sys.executable)" 2>$null)
        if ($LASTEXITCODE -eq 0 -and $exe) { $found += $exe.Trim() }
    }
    foreach ($c in (Get-Command python, python3 -All -ErrorAction SilentlyContinue)) {
        $found += $c.Source
    }
    foreach ($exe in $found) {
        if (-not $exe) { continue }
        if ($exe -like "*\WindowsApps\*") { continue }                 # Microsoft Store 바로가기(설치 안 된 상태일 수 있음)
        if ($exe -like "$($script:VenvDir)*") { continue }             # 이 프로젝트의 .venv 자신
        & $exe -c "import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)" 2>$null
        if ($LASTEXITCODE -eq 0) { return $exe }
    }
    return $null
}

function Test-VenvUsable {
    if (-not (Test-Path $script:VenvPython)) { return $false }
    try { & $script:VenvPython -c "import sys" 2>$null } catch { return $false }
    return ($LASTEXITCODE -eq 0)
}

function Initialize-Venv {
    if (-not (Test-VenvUsable)) {
        $base = Find-BasePython
        if (-not $base) {
            Fail ("Python 3.10 이상을 찾을 수 없음. https://www.python.org/downloads/ 에서 설치하세요.`n" +
                  "       (설치 화면에서 'Add python.exe to PATH' 체크)")
        }
        if (Test-Path $script:VenvDir) {
            Write-Host "기존 .venv 가 이 PC 에서 실행되지 않아 다시 만듦 (다른 PC 에서 복사된 경우)"
            Remove-Item -Recurse -Force $script:VenvDir
        }
        Write-Host "가상환경 생성: $base"
        & $base -m venv $script:VenvDir | Out-Host      # Out-Host: 함수 반환값에 출력이 섞이지 않게
        if ($LASTEXITCODE -ne 0 -or -not (Test-VenvUsable)) { Fail "가상환경(.venv) 생성 실패" }
    }
    # 필요한 패키지가 없으면 설치 (requirements.txt 가 바뀐 경우 포함)
    & $script:VenvPython -c "import pg8000, serial" 2>$null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Python 패키지 설치 중 (requirements.txt)..."
        & $script:VenvPython -m pip install --disable-pip-version-check -q -r (Join-Path $script:ServerDir "requirements.txt") | Out-Host
        if ($LASTEXITCODE -ne 0) { Fail "패키지 설치 실패 (인터넷 연결 확인)" }
        & $script:VenvPython -c "import pg8000, serial" 2>$null
        if ($LASTEXITCODE -ne 0) { Fail "패키지를 설치했지만 불러올 수 없음" }
    }
    return $script:VenvPython
}

# ============================================================== ESP32 시리얼 포트
# USB-시리얼 칩 제조사 ID 로 찾음:
#   1A86 = WCH (CH9102, CH340 — 우리 DevKitC 는 CH9102)
#   10C4 = Silicon Labs (CP210x),  303A = Espressif (USB 내장 칩),  0403 = FTDI
function Find-EspPorts {
    Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '\((COM\d+)\)' -and $_.PNPDeviceID -match 'VID_(1A86|10C4|303A|0403)' } |
        ForEach-Object {
            [void]($_.Name -match '\((COM\d+)\)')
            [pscustomobject]@{ Port = $Matches[1]; Name = $_.Name }
        }
}

# ============================================================== Tailscale
# 컨테이너 안의 tailscale 상태: Running(로그인됨) / NeedsLogin / 그 외
function Get-TailscaleStatus([int]$waitSec = 20) {
    $deadline = (Get-Date).AddSeconds($waitSec)
    do {
        $json = docker compose exec -T tailscale tailscale status --json 2>$null
        if ($LASTEXITCODE -eq 0 -and $json) {
            try {
                $s = ($json -join "`n") | ConvertFrom-Json
                if ($s.BackendState -in @("Running", "NeedsLogin", "NeedsMachineAuth")) {
                    $dns = if ($s.Self -and $s.Self.DNSName) { $s.Self.DNSName.TrimEnd(".") } else { "" }
                    return [pscustomobject]@{ State = $s.BackendState; Url = $(if ($dns) { "https://$dns" } else { "" }) }
                }
            } catch { }
        }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    return [pscustomobject]@{ State = "Unknown"; Url = "" }
}
