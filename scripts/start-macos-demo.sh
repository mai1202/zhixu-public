#!/usr/bin/env bash
set -Eeuo pipefail

# Local macOS demo runner. Data and generated keys stay outside the repository.
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
DATA_DIR="${ZHIXU_DATA_DIR:-$HOME/Library/Application Support/ZhixuDemo}"
PORT="${ZHIXU_PORT:-8080}"
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1024 && PORT <= 65533 )) || {
  echo "ZHIXU_PORT must be an integer from 1024 through 65533" >&2; exit 2;
}
AGENT_PORT=$((PORT + 1))
LOGIN_PORT=$((PORT + 2))
BASE_URL="http://127.0.0.1:${PORT}"
mkdir -p "$DATA_DIR/private" "$DATA_DIR/logs"
chmod 700 "$DATA_DIR" "$DATA_DIR/private" "$DATA_DIR/logs"

for tool in python3 uv node npm curl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "Missing prerequisite: $tool" >&2; exit 2; }
done
node - <<'JS' || { echo "Node.js 22.19 or later is required" >&2; exit 2; }
const [major, minor] = process.versions.node.split('.').map(Number);
if (major < 22 || (major === 22 && minor < 19)) process.exit(1);
JS

echo "Installing locked backend dependencies..."
(cd "$ROOT/backend" && uv sync --locked --link-mode copy)
PYTHON_BIN="$ROOT/backend/.venv/bin/python"
"$PYTHON_BIN" - <<'PY' || { echo "Python 3.12–3.14 is required" >&2; exit 2; }
import sys
if not (3, 12) <= sys.version_info[:2] < (3, 15):
    print(f"Python 3.12–3.14 is required; found {sys.version.split()[0]}", file=sys.stderr)
    sys.exit(1)
PY

KEY_FILE="$DATA_DIR/private/keys.env"
if [[ ! -f "$KEY_FILE" ]]; then
  umask 077
  "$PYTHON_BIN" - "$KEY_FILE" <<'PY'
import base64, secrets, sys
with open(sys.argv[1], "x", encoding="utf-8") as f:
    f.write("AUTH_HMAC_KEY=" + secrets.token_urlsafe(48) + "\n")
    f.write("LLM_ENCRYPTION_KEY=" + base64.urlsafe_b64encode(secrets.token_bytes(32)).decode("ascii") + "\n")
PY
  chmod 600 "$KEY_FILE"
fi
chmod 600 "$KEY_FILE"
# Generated key values contain only shell-safe URL/base64 characters.
source "$KEY_FILE"
export AUTH_HMAC_KEY LLM_ENCRYPTION_KEY
export APP_ENV=development MAIL_TRANSPORT=disabled
export DATA_DIR DATABASE_URL="sqlite:///$DATA_DIR/notification_management.sqlite3"
export SERVER_LISTEN="127.0.0.1:$PORT" SESSION_COOKIE_SECURE=false
export TRUSTED_ORIGINS="$BASE_URL" PI_AGENT_URL="http://127.0.0.1:$AGENT_PORT"
export PI_AGENT_PORT="$AGENT_PORT" PI_CALLBACK_URL="$BASE_URL"
export PI_BRIDGE_TOKEN="$(python3 -c 'import hashlib,hmac,os; print(hmac.new(os.environ["AUTH_HMAC_KEY"].encode(), b"notification-pi-bridge-v1", hashlib.sha256).hexdigest())')"

PIDS=()
LOGIN_PID=""
cleanup() {
  trap - EXIT INT TERM
  if [[ -n "$LOGIN_PID" ]]; then kill "$LOGIN_PID" 2>/dev/null || true; fi
  for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  for pid in "${PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
  echo "Demo services stopped. Data retained at: $DATA_DIR"
}
trap cleanup EXIT INT TERM

echo "Installing locked Node dependencies..."
(cd "$ROOT" && npm ci --ignore-scripts && npm run build)

(cd "$ROOT/backend" && uv run --locked python -m alembic upgrade head)
(cd "$ROOT/backend" && exec uv run --locked python -m notification_app.server) \
  >"$DATA_DIR/logs/api.log" 2>&1 & PIDS+=("$!")

ready=false
for _ in {1..80}; do
  if curl --fail --silent "$BASE_URL/api/v1/health" >/dev/null; then ready=true; break; fi
  sleep 0.5
done
if [[ "$ready" != true ]]; then echo "API did not become ready; see $DATA_DIR/logs/api.log" >&2; exit 1; fi

(cd "$ROOT" && exec node agent-service/src/server.mjs) >"$DATA_DIR/logs/agent.log" 2>&1 & PIDS+=("$!")
agent_ready=false
for _ in {1..80}; do
  if curl --fail --silent -H "Authorization: Bearer $PI_BRIDGE_TOKEN" "http://127.0.0.1:$AGENT_PORT/health" >/dev/null; then agent_ready=true; break; fi
  sleep 0.5
done
if [[ "$agent_ready" != true ]]; then echo "Agent did not become ready; see $DATA_DIR/logs/agent.log" >&2; exit 1; fi

(cd "$ROOT/backend" && exec uv run --locked python -m notification_app.jobs.worker) \
  >"$DATA_DIR/logs/worker.log" 2>&1 & PIDS+=("$!")
# The one-shot callback seeds synthetic demo data and issues a short-lived login cookie.
(cd "$ROOT/backend" && exec uv run --locked python "$ROOT/scripts/demo_login_server.py" \
  --reset-demo --issue-session --port "$LOGIN_PORT" --target "$BASE_URL/today") \
  >"$DATA_DIR/logs/demo-login.log" 2>&1 & LOGIN_PID="$!"
login_ready=false
for _ in {1..40}; do
  if ! kill -0 "$LOGIN_PID" 2>/dev/null; then break; fi
  if python3 - "$LOGIN_PORT" <<'PY'
import socket,sys
s=socket.socket(); s.settimeout(.2)
try: sys.exit(0 if s.connect_ex(("127.0.0.1",int(sys.argv[1]))) == 0 else 1)
finally: s.close()
PY
  then login_ready=true; break; fi
  sleep 0.25
done
if [[ "$login_ready" != true ]]; then echo "Demo login callback did not start; see $DATA_DIR/logs/demo-login.log" >&2; exit 1; fi

echo "Demo ready: http://127.0.0.1:$LOGIN_PORT/demo-qa-login"
echo "Open the URL above to log into the synthetic account. Press Ctrl-C to stop."
if [[ "${ZHIXU_OPEN_BROWSER:-1}" == 1 ]]; then
  open "http://127.0.0.1:$LOGIN_PORT/demo-qa-login"
fi
while :; do
  for pid in "${PIDS[@]}"; do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "A service exited; inspect logs in $DATA_DIR/logs" >&2
      exit 1
    fi
  done
  sleep 2
done
