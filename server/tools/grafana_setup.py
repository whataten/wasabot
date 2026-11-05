"""Grafana 초기 설정 (여러 번 실행해도 안전).

- 팀 공유용 조회 계정(Viewer) 생성. 이미 있으면 비밀번호와 권한을 .env 값으로 맞춤
- 조직 홈 대시보드를 '와사비 계측'으로 지정 (로그인하면 바로 대시보드가 뜸)

계정 정보는 server/.env:
  GRAFANA_VIEWER_USER=viewer
  GRAFANA_VIEWER_PASSWORD=...      # 없으면 이 스크립트가 무작위로 만들어 .env 에 추가

사용 (server/ 에서, Grafana 가 켜져 있을 때):
  .venv/Scripts/python tools/grafana_setup.py
Grafana 볼륨을 지우고 다시 만든 뒤에도 이 스크립트만 다시 실행하면 됨.
"""

from __future__ import annotations

import base64
import json
import secrets
import string
import sys
import urllib.error
import urllib.request
from pathlib import Path

SERVER_DIR = Path(__file__).resolve().parent.parent
ENV_PATH = SERVER_DIR / ".env"
GRAFANA = "http://127.0.0.1:3000"
HOME_DASHBOARD_UID = "wasabot-main"


def load_env() -> dict[str, str]:
    env = {}
    for line in ENV_PATH.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            env[k.strip()] = v.strip()
    return env


def ensure_viewer_credentials(env: dict[str, str]) -> tuple[str, str]:
    user = env.get("GRAFANA_VIEWER_USER") or "viewer"
    pw = env.get("GRAFANA_VIEWER_PASSWORD")
    added = []
    if "GRAFANA_VIEWER_USER" not in env:
        added.append(f"GRAFANA_VIEWER_USER={user}")
    if not pw:
        alphabet = string.ascii_letters + string.digits
        pw = "".join(secrets.choice(alphabet) for _ in range(16))
        added.append(f"GRAFANA_VIEWER_PASSWORD={pw}")
    if added:
        text = ENV_PATH.read_text(encoding="utf-8")
        if not text.endswith("\n"):
            text += "\n"
        text += "# Grafana 팀 공유 조회 계정 (tools/grafana_setup.py)\n" + "\n".join(added) + "\n"
        ENV_PATH.write_text(text, encoding="utf-8", newline="\n")
        print(f"added to .env: {', '.join(a.split('=')[0] for a in added)}")
    return user, pw


def api(method: str, path: str, auth: tuple[str, str], body: dict | None = None):
    token = base64.b64encode(f"{auth[0]}:{auth[1]}".encode()).decode()
    req = urllib.request.Request(
        GRAFANA + path, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Content-Type": "application/json", "Authorization": "Basic " + token})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, raw.decode(errors="replace")


def main() -> None:
    env = load_env()
    admin = (env.get("GRAFANA_ADMIN_USER", "admin"), env["GRAFANA_ADMIN_PASSWORD"])
    user, pw = ensure_viewer_credentials(env)

    status, health = api("GET", "/api/health", admin)
    if status != 200:
        sys.exit(f"Grafana not reachable at {GRAFANA} ({status})")

    # 1) 조회 계정
    status, found = api("GET", f"/api/users/lookup?loginOrEmail={user}", admin)
    if status == 200:
        uid = found["id"]
        api("PUT", f"/api/admin/users/{uid}/password", admin, {"password": pw})
        print(f"viewer '{user}': exists (id={uid}), password synced with .env")
    else:
        status, res = api("POST", "/api/admin/users", admin,
                          {"name": "팀 조회용", "login": user, "password": pw, "OrgId": 1})
        if status != 200:
            sys.exit(f"create user failed: {status} {res}")
        uid = res["id"]
        print(f"viewer '{user}': created (id={uid})")

    status, res = api("PATCH", f"/api/org/users/{uid}", admin, {"role": "Viewer"})
    if status != 200:
        sys.exit(f"set role failed: {status} {res}")

    # 2) 홈 대시보드
    status, res = api("PATCH", "/api/org/preferences", admin, {"homeDashboardUID": HOME_DASHBOARD_UID})
    if status != 200:
        sys.exit(f"set home dashboard failed: {status} {res}")
    print(f"org home dashboard: {HOME_DASHBOARD_UID}")
    print("done")


if __name__ == "__main__":
    main()
