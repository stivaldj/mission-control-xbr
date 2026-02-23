#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"
ENV_FILE="$REPO_ROOT/.env"

OPENCLAW_CONFIG="$HOME/.openclaw/openclaw.json"
GATEWAY_LAUNCHD_LABEL="ai.openclaw.gateway"
LAUNCH_AGENT="$HOME/Library/LaunchAgents/ai.openclaw.gateway.plist"
AUTOSYNC_LABEL="ai.openclaw.mission-control-sync"
AUTOSYNC_PLIST="$HOME/Library/LaunchAgents/ai.openclaw.mission-control-sync.plist"

GATEWAY_PORT=18789
LOG_DIR="$HOME/.openclaw/logs"
GATEWAY_EXTERNAL_HOST="${GATEWAY_EXTERNAL_HOST:-}"  # empty = auto-detect

# ── Process management ────────────────────────────────────────────────────────

stop_openclaw_gateway() {
  echo "  Stopping OpenClaw gateway..."

  # 1. Unload launchd service to prevent KeepAlive from restarting it
  if launchctl list "$GATEWAY_LAUNCHD_LABEL" >/dev/null 2>&1; then
    launchctl bootout "gui/$UID" "$LAUNCH_AGENT" >/dev/null 2>&1 || \
    launchctl bootout "gui/$UID/$GATEWAY_LAUNCHD_LABEL" >/dev/null 2>&1 || true
    sleep 1
  fi

  # 2. Kill by port (reliable, independent of process name)
  local pids
  pids="$(lsof -t -i ":$GATEWAY_PORT" 2>/dev/null || true)"
  if [[ -n "$pids" ]]; then
    # shellcheck disable=SC2086
    kill -TERM $pids 2>/dev/null || true
    sleep 1
    # shellcheck disable=SC2086
    kill -KILL $pids 2>/dev/null || true
  fi

  # 3. Pkill with correct cmdline pattern (matches the actual argv)
  pkill -f 'openclaw/dist/index.js.*gateway' 2>/dev/null || true
  pkill -f '/Applications/OpenClaw.app/Contents/MacOS/OpenClaw' 2>/dev/null || true
}

start_openclaw_gateway() {
  # Try to start via launchd bootstrap first (preferred: managed, survives reboots)
  if [[ -f "$LAUNCH_AGENT" ]]; then
    echo "  Bootstrapping launchd service: $GATEWAY_LAUNCHD_LABEL"
    launchctl bootstrap "gui/$UID" "$LAUNCH_AGENT" >/dev/null 2>&1 || true
    sleep 1
    if lsof -t -i ":$GATEWAY_PORT" >/dev/null 2>&1; then
      return 0
    fi
    echo "  launchd start did not bind port, falling back to manual start..."
  fi

  # Fallback: start manually via node
  echo "  Starting gateway manually..."
  if [[ ! -f "$OPENCLAW_CONFIG" ]]; then
    echo "ERROR: OpenClaw config not found at $OPENCLAW_CONFIG" >&2
    return 1
  fi

  local token
  token="$(jq -r '.gateway.auth.token // empty' "$OPENCLAW_CONFIG")"
  if [[ -z "$token" ]]; then
    echo "ERROR: gateway.auth.token missing in $OPENCLAW_CONFIG" >&2
    return 1
  fi

  # Discover the most recent openclaw module and a compatible node binary
  local node_bin="" gateway_script=""
  for candidate in \
    "$HOME/.nvm/versions/node"/*/lib/node_modules/openclaw/dist/index.js; do
    [[ -f "$candidate" ]] && gateway_script="$candidate"
  done
  # Prefer node v25+ if available, else any nvm node
  for candidate in \
    "$HOME/.nvm/versions/node/v25."*/bin/node \
    "$HOME/.nvm/versions/node"/*/bin/node \
    "$HOME/.volta/bin/node" \
    "/usr/local/bin/node"; do
    if [[ -x "$candidate" ]]; then
      node_bin="$candidate"
      break
    fi
  done

  if [[ -z "$node_bin" || -z "$gateway_script" ]]; then
    echo "ERROR: Cannot locate node binary or openclaw module." >&2
    echo "  node_bin=$node_bin  gateway_script=$gateway_script" >&2
    return 1
  fi

  mkdir -p "$LOG_DIR"
  nohup env \
    HOME="$HOME" \
    OPENCLAW_GATEWAY_TOKEN="$token" \
    OPENCLAW_GATEWAY_PORT="$GATEWAY_PORT" \
    PATH="$(dirname "$node_bin"):$HOME/.nvm/versions/node/v25.6.0/bin:$HOME/.nvm/versions/node/v22.22.0/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" \
    "$node_bin" "$gateway_script" gateway --port "$GATEWAY_PORT" \
    >>"$LOG_DIR/gateway.log" 2>>"$LOG_DIR/gateway.err.log" &
  disown
  echo "  Gateway started (manual, PID: $!)"
}

wait_gateway_ready() {
  local port=$1
  local attempts=0
  echo -n "  Waiting for gateway on port $port"
  until python3 - "$port" <<'PY' 2>/dev/null
import socket, sys
s = socket.socket()
s.settimeout(1.0)
try:
    s.connect(("127.0.0.1", int(sys.argv[1])))
    s.close()
except Exception:
    sys.exit(1)
PY
  do
    attempts=$((attempts + 1))
    if ((attempts >= 25)); then
      echo ""
      echo "ERROR: Gateway did not bind on port $port after $attempts seconds." >&2
      if [[ -f "$LOG_DIR/gateway.err.log" ]]; then
        echo "Last lines of $LOG_DIR/gateway.err.log:" >&2
        tail -10 "$LOG_DIR/gateway.err.log" >&2
      fi
      return 1
    fi
    echo -n "."
    sleep 1
  done
  echo " ready!"
}

# ── Deployment detection ──────────────────────────────────────────────────────

detect_deployment_mode() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "native"
    return
  fi
  docker ps --format '{{.Names}}' 2>/dev/null \
    | grep -qE '^openclaw-mission-control-backend-[0-9]+$' \
    && echo "docker" || echo "native"
}

get_effective_external_host() {
  if [[ -n "$GATEWAY_EXTERNAL_HOST" ]]; then
    echo "$GATEWAY_EXTERNAL_HOST"
    return
  fi
  local mode
  mode="$(detect_deployment_mode)"
  [[ "$mode" == "docker" ]] && echo "host.docker.internal" || echo "127.0.0.1"
}

_get_backend_container() {
  docker ps --format '{{.Names}}' 2>/dev/null \
    | grep -E '^openclaw-mission-control-backend-[0-9]+$' \
    | head -1 || true
}

# ── Device bootstrap ──────────────────────────────────────────────────────────
# When MC runs in Docker, its backend connects to the gateway via host.docker.internal.
# The gateway treats non-localhost connections as "remote" and requires device approval
# for the first connection. Bootstrapping connects from localhost (a secure context)
# using the MC backend's own keypair, which auto-approves the device with full scopes.
# This only needs to happen once; approvals persist in the gateway's on-disk state.

_bootstrap_mc_device() {
  local mode
  mode="$(detect_deployment_mode)"

  local device_json
  if [[ "$mode" == "docker" ]]; then
    local container
    container="$(_get_backend_container)"
    if [[ -z "$container" ]]; then
      echo "  WARNING: MC backend container not found. Skipping device bootstrap." >&2
      return 0
    fi
    device_json="$(docker exec "$container" sh -c \
      'cat /root/.openclaw/identity/device.json 2>/dev/null || true')"
    if [[ -z "$device_json" ]]; then
      echo "  WARNING: MC device identity not found in container. Start Mission Control first." >&2
      return 0
    fi
  else
    # Native mode: backend connects from localhost → gateway auto-approves → no bootstrap needed
    return 0
  fi

  local gateway_token
  gateway_token="$(jq -r '.gateway.auth.token // empty' "$OPENCLAW_CONFIG")"
  if [[ -z "$gateway_token" ]]; then
    echo "  WARNING: Cannot read gateway token for bootstrap." >&2
    return 0
  fi

  echo "  Bootstrapping MC device identity via localhost..."
  _DEVICE_JSON="$device_json" \
  _GATEWAY_TOKEN="$gateway_token" \
  _GATEWAY_PORT="$GATEWAY_PORT" \
  python3 - <<'PY'
import asyncio, json, os, base64
from time import time
from uuid import uuid4

try:
    import websockets
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
except ImportError as e:
    print(f"  WARNING: Cannot bootstrap (missing dep: {e}). Run: pip install websockets cryptography")
    raise SystemExit(0)

data = json.loads(os.environ["_DEVICE_JSON"])
device_id   = data["deviceId"]
pub_pem     = data["publicKeyPem"]
priv_pem    = data["privateKeyPem"]
token       = os.environ["_GATEWAY_TOKEN"]
port        = int(os.environ["_GATEWAY_PORT"])

def b64u(raw): return base64.urlsafe_b64encode(raw).decode().rstrip("=")

def pub_b64(pem):
    k = serialization.load_pem_public_key(pem.encode())
    return b64u(k.public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw))

def sign(pem, payload):
    k = serialization.load_pem_private_key(pem.encode(), password=None)
    return b64u(k.sign(payload.encode()))

SCOPES = ["operator.read", "operator.admin", "operator.approvals", "operator.pairing"]

async def bootstrap():
    url = f"ws://127.0.0.1:{port}?token={token}"
    try:
        async with websockets.connect(url, ping_interval=None) as ws:
            first = json.loads(await asyncio.wait_for(ws.recv(), timeout=3))
            nonce = (first.get("payload") or {}).get("nonce") \
                    if first.get("event") == "connect.challenge" else None

            signed_at_ms = int(time() * 1000)
            ver = "v2" if nonce else "v1"
            parts = [ver, device_id, "gateway-client", "backend", "operator",
                     ",".join(SCOPES), str(signed_at_ms), token]
            if nonce:
                parts.append(nonce)
            payload_str = "|".join(parts)

            dev = {
                "id": device_id,
                "publicKey": pub_b64(pub_pem),
                "signature": sign(priv_pem, payload_str),
                "signedAt": signed_at_ms,
            }
            if nonce:
                dev["nonce"] = nonce

            cid = str(uuid4())
            await ws.send(json.dumps({
                "type": "req", "id": cid, "method": "connect",
                "params": {
                    "minProtocol": 3, "maxProtocol": 3,
                    "role": "operator", "scopes": SCOPES,
                    "auth": {"token": token}, "device": dev,
                    "client": {"id": "gateway-client", "version": "1.0.0",
                               "platform": "python", "mode": "backend"},
                },
            }))
            resp = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
            if resp.get("ok"):
                scopes = (resp.get("payload") or {}).get("auth", {}).get("scopes", [])
                print(f"  Device approved. Granted scopes: {scopes}")
            else:
                msg = (resp.get("error") or {}).get("message", "unknown")
                print(f"  Bootstrap notice: {msg}")
    except Exception as e:
        print(f"  WARNING: Device bootstrap failed: {e}")

asyncio.run(bootstrap())
PY
}

# ── Registration ──────────────────────────────────────────────────────────────

_preflight_check() {
  local ext_host="$1"
  local mode
  mode="$(detect_deployment_mode)"
  [[ "$mode" != "docker" ]] && return 0

  local container
  container="$(_get_backend_container)"
  if [[ -z "$container" ]]; then
    echo "  WARNING: Mission Control backend container not found. Skipping preflight." >&2
    return 0
  fi

  echo "  Pre-flight: $ext_host:$GATEWAY_PORT reachable from container $container..."
  local result
  result="$(docker exec "$container" python3 -c "
import socket
try:
    s = socket.socket()
    s.settimeout(3)
    s.connect(('$ext_host', $GATEWAY_PORT))
    s.close()
    print('ok')
except Exception as e:
    print(f'fail:{e}')
" 2>/dev/null || echo "exec-failed")"

  if [[ "$result" == "ok" ]]; then
    echo "  Pre-flight passed."
    return 0
  fi

  echo "" >&2
  echo "ERROR: Backend container cannot reach $ext_host:$GATEWAY_PORT" >&2
  echo "       ($result)" >&2
  echo "" >&2
  echo "Troubleshooting:" >&2
  echo "  1. Is OpenClaw gateway running?  lsof -i :$GATEWAY_PORT" >&2
  echo "  2. Is gateway.bind set to 'lan' in $OPENCLAW_CONFIG?" >&2
  echo "  3. For non-Docker Mission Control: GATEWAY_EXTERNAL_HOST=127.0.0.1 $SCRIPT_PATH sync" >&2
  return 1
}

register_gateway_with_mission_control() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: .env not found at $ENV_FILE" >&2
    return 1
  fi
  if [[ ! -f "$OPENCLAW_CONFIG" ]]; then
    echo "ERROR: OpenClaw config not found at $OPENCLAW_CONFIG" >&2
    return 1
  fi

  local ext_host
  ext_host="$(get_effective_external_host)"
  local mode
  mode="$(detect_deployment_mode)"

  echo "  Mode: $mode | Gateway URL: ws://$ext_host:$GATEWAY_PORT"

  _bootstrap_mc_device
  _preflight_check "$ext_host"

  ENV_FILE_PATH="$ENV_FILE" \
  OPENCLAW_CFG_PATH="$OPENCLAW_CONFIG" \
  _EXT_HOST="$ext_host" \
  _GATEWAY_PORT="$GATEWAY_PORT" \
  python3 - <<'PY'
import json, os, pathlib, urllib.error, urllib.request
from urllib.parse import urlencode

def parse_env(path):
    env = {}
    for raw in pathlib.Path(path).read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        env[k.strip()] = v.strip()
    return env

env = parse_env(os.environ["ENV_FILE_PATH"])
mc_token = env.get("LOCAL_AUTH_TOKEN", "").strip()
if not mc_token:
    raise SystemExit("LOCAL_AUTH_TOKEN missing in .env")

backend_port = env.get("BACKEND_PORT", "8000")
api_base = f"http://localhost:{backend_port}/api/v1"

cfg = json.loads(pathlib.Path(os.environ["OPENCLAW_CFG_PATH"]).read_text())
gw_cfg = cfg.get("gateway", {})
agents_defaults = cfg.get("agents", {}).get("defaults", {})
workspace_root = agents_defaults.get("workspace") or \
    os.path.join(os.path.expanduser("~"), ".openclaw", "workspace")
workspace_root = os.path.expanduser(workspace_root)

auth_token = gw_cfg.get("auth", {}).get("token")
if not auth_token:
    raise SystemExit("gateway.auth.token missing in OpenClaw config")

port = int(os.environ.get("_GATEWAY_PORT", gw_cfg.get("port", 18789)))
ext_host = os.environ.get("_EXT_HOST", "127.0.0.1")
gateway_url = f"ws://{ext_host}:{port}"

headers = {"Authorization": f"Bearer {mc_token}", "Content-Type": "application/json"}

def api(method, path, payload=None):
    url = f"{api_base}{path}"
    data = json.dumps(payload).encode() if payload else None
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req) as resp:
            body = resp.read().decode()
            return json.loads(body) if body else {}
    except urllib.error.HTTPError as e:
        body = e.read().decode(errors="ignore")
        raise SystemExit(
            f"\nHTTP {e.code} on {method} {url}\n{body}\n\n"
            f"  Is LOCAL_AUTH_TOKEN in .env correct?\n"
            f"  Gateway URL being sent: {gateway_url}\n"
            f"  For Docker, URL must be ws://host.docker.internal:<port>\n"
        )
    except urllib.error.URLError as e:
        raise SystemExit(
            f"\nCannot reach Mission Control at {api_base}\nReason: {e.reason}\n"
            f"Is Mission Control running? (docker compose ps)\n"
        )

# Find existing registration (match any common host alias for the same port)
resp = api("GET", "/gateways?" + urlencode({"limit": 200}))
existing = None
aliases = {"host.docker.internal", "localhost", "127.0.0.1", ext_host}
candidate_urls = {f"ws://{a}:{port}" for a in aliases}
for entry in resp.get("items", []):
    if entry.get("url") in candidate_urls:
        existing = entry
        break

payload = {
    "name": "Local OpenClaw Gateway",
    "url": gateway_url,
    "workspace_root": workspace_root,
    "token": auth_token,
    "allow_insecure_tls": False,
    "disable_device_pairing": False,
}

if existing:
    r = api("PATCH", f"/gateways/{existing['id']}", payload)
    print(f"  Updated gateway {r.get('id')} → {r.get('url')}")
else:
    r = api("POST", "/gateways", payload)
    print(f"  Created gateway {r.get('id')} → {r.get('url')}")
PY
}

# ── Subcommand handlers ───────────────────────────────────────────────────────

cmd_start() {
  echo "=== Starting OpenClaw gateway + registering with Mission Control ==="
  stop_openclaw_gateway
  start_openclaw_gateway
  wait_gateway_ready "$GATEWAY_PORT"
  echo "  Letting gateway finish initialisation..."
  sleep 5
  register_gateway_with_mission_control
  echo ""
  echo "Done. Run '$0 status' to verify."
}

cmd_stop() {
  echo "=== Stopping OpenClaw gateway ==="
  stop_openclaw_gateway
  echo "Gateway stopped."
}

cmd_sync() {
  echo "=== Syncing gateway registration with Mission Control ==="
  register_gateway_with_mission_control
  echo "Sync complete."
}

cmd_status() {
  echo "=== OpenClaw gateway status ==="
  local owner_pid
  owner_pid="$(lsof -t -i ":$GATEWAY_PORT" 2>/dev/null | head -1 || true)"
  if [[ -n "$owner_pid" ]]; then
    echo "  Gateway : RUNNING (PID $owner_pid, port $GATEWAY_PORT)"
    ps -p "$owner_pid" -o pid,comm 2>/dev/null | tail -1 || true
  else
    echo "  Gateway : NOT RUNNING on port $GATEWAY_PORT"
  fi

  echo ""
  if launchctl list "$GATEWAY_LAUNCHD_LABEL" >/dev/null 2>&1; then
    echo "  LaunchAgent ($GATEWAY_LAUNCHD_LABEL) : LOADED"
  else
    echo "  LaunchAgent ($GATEWAY_LAUNCHD_LABEL) : not loaded"
  fi

  echo ""
  if launchctl list "$AUTOSYNC_LABEL" >/dev/null 2>&1; then
    echo "  Auto-sync ($AUTOSYNC_LABEL) : ACTIVE"
  else
    echo "  Auto-sync ($AUTOSYNC_LABEL) : not installed  (run: $0 install-autosync)"
  fi

  echo ""
  local mode ext_host
  mode="$(detect_deployment_mode)"
  ext_host="$(get_effective_external_host)"
  echo "  Deployment mode : $mode"
  echo "  Gateway URL (MC) : ws://$ext_host:$GATEWAY_PORT"
}

# ── launchd auto-sync ─────────────────────────────────────────────────────────

cmd_install_autosync() {
  echo "=== Installing auto-sync launchd agent ==="

  # Discover tool paths to bake into the plist PATH
  local docker_dir jq_dir py3_dir brew_bin
  docker_dir="$(dirname "$(command -v docker 2>/dev/null || echo /usr/local/bin/docker)")"
  jq_dir="$(dirname "$(command -v jq    2>/dev/null || echo /usr/local/bin/jq)")"
  py3_dir="$(dirname "$(command -v python3 2>/dev/null || echo /usr/bin/python3)")"
  brew_bin="/opt/homebrew/bin"

  local plist_path_var
  plist_path_var="$(printf '%s:%s:%s:%s:/usr/local/bin:/usr/bin:/bin' \
    "$docker_dir" "$jq_dir" "$py3_dir" "$brew_bin" \
    | tr ':' '\n' | awk '!seen[$0]++' | tr '\n' ':' | sed 's/:$//')"

  mkdir -p "$LOG_DIR"

  python3 - "$AUTOSYNC_PLIST" "$SCRIPT_PATH" "$OPENCLAW_CONFIG" \
            "$LOG_DIR" "$HOME" "$plist_path_var" <<'PYEOF'
import sys, pathlib
plist_path, script_path, watch_path, log_dir, home, path_var = sys.argv[1:]
content = f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>ai.openclaw.mission-control-sync</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>{script_path}</string>
        <string>sync</string>
    </array>

    <key>WatchPaths</key>
    <array>
        <string>{watch_path}</string>
    </array>

    <key>StandardOutPath</key>
    <string>{log_dir}/mission-control-sync.log</string>
    <key>StandardErrorPath</key>
    <string>{log_dir}/mission-control-sync.err.log</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>{home}</string>
        <key>PATH</key>
        <string>{path_var}</string>
    </dict>
</dict>
</plist>
"""
pathlib.Path(plist_path).write_text(content)
print(f"  Wrote: {plist_path}")
PYEOF

  if launchctl list "$AUTOSYNC_LABEL" >/dev/null 2>&1; then
    echo "  Reloading existing agent..."
    launchctl bootout "gui/$UID/$AUTOSYNC_LABEL" >/dev/null 2>&1 || true
    sleep 1
  fi
  launchctl bootstrap "gui/$UID" "$AUTOSYNC_PLIST"

  echo "  Agent loaded: $AUTOSYNC_LABEL"
  echo ""
  echo "Auto-sync active. When ~/.openclaw/openclaw.json changes,"
  echo "Mission Control registration updates automatically."
  echo "Sync logs: $LOG_DIR/mission-control-sync.log"
}

cmd_uninstall_autosync() {
  echo "=== Uninstalling auto-sync agent ==="
  if launchctl list "$AUTOSYNC_LABEL" >/dev/null 2>&1; then
    launchctl bootout "gui/$UID/$AUTOSYNC_LABEL" >/dev/null 2>&1 || true
    echo "  Agent unloaded."
  fi
  [[ -f "$AUTOSYNC_PLIST" ]] && rm -f "$AUTOSYNC_PLIST" && echo "  Plist removed."
  echo "Auto-sync uninstalled."
}

# ── Router ────────────────────────────────────────────────────────────────────

SUBCOMMAND="${1:-start}"
case "$SUBCOMMAND" in
  start)              cmd_start ;;
  stop)               cmd_stop ;;
  sync)               cmd_sync ;;
  status)             cmd_status ;;
  install-autosync)   cmd_install_autosync ;;
  uninstall-autosync) cmd_uninstall_autosync ;;
  *)
    echo "Usage: $0 {start|stop|sync|status|install-autosync|uninstall-autosync}" >&2
    echo ""                                                                         >&2
    echo "  start              Stop/start gateway then register with Mission Control" >&2
    echo "  stop               Stop the gateway process"                             >&2
    echo "  sync               Update MC registration only (no gateway restart)"     >&2
    echo "  status             Show current state"                                   >&2
    echo "  install-autosync   Install launchd agent for auto-sync on token change"  >&2
    echo "  uninstall-autosync Remove the auto-sync agent"                           >&2
    exit 1
    ;;
esac
