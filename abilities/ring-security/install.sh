#!/usr/bin/env bash
# Ring Security ability — idempotent staging/repair for the optional
# ring-mqtt bridge component (Path B). See ABILITY.md for the contract.
#
# Scope, honestly: this script stages the pinned ring-mqtt upstream and
# go2rtc, prepares private state directories, applies proxy-egress
# patches, installs systemd *user* units, and checks network binds. It
# does NOT install the Path A ingest daemon, broker, or capture code —
# that source still needs a site-sanitization pass before public release
# (docs/manifest first, code second). If broker.js / ring_ingest.py are
# present alongside this script in a private deployment, the broker unit
# is installed too; otherwise that step is skipped with a notice.
#
# Known limitation (reference deployment, 2027-01-02): MQTT motion/ding
# delivery is broken where FCM egress is blocked (proxy-only networks).
# Authentication and discovery work; motion events do not arrive. This
# script does not fix that and must not be read as claiming otherwise.
# Path A polling remains the source of truth until a controlled trigger
# test proves MQTT event delivery end-to-end.
#
# Usage: install.sh [install|repair|status|stop|enable-ring|check-binds]
#   install/repair  stage app + go2rtc, prepare data/, install units.
#                   ring-mqtt is enabled only if a token already exists.
#   enable-ring     enable+start ring-mqtt. Refuses without a populated
#                   token file and a placeholder-free data/config.json.
#   status          show unit states (best effort).
#   stop            stop/disable units; data/config preserved.
#   check-binds     fail if 1883/8554/1984 listen on non-localhost.
#                   (55123, the auth UI, must never be left running.)
#
# Environment:
#   RING_SECURITY_HOME   install/state root (default: this script's dir)
#   HTTPS_PROXY          if set, outbound fetch is patched to use it
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${RING_SECURITY_HOME:-$SCRIPT_DIR}"
ACTION="${1:-install}"
RING_MQTT_TAG="v5.9.3"
GO2RTC_VERSION="v1.9.14"
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

# --- token guard: staging must never truncate a populated state file ---
TOKEN_BACKUP=""
guard_token_backup() {
  if [ -s "$ROOT/data/ring-state.json" ]; then
    TOKEN_BACKUP="$(mktemp)"
    cp -p "$ROOT/data/ring-state.json" "$TOKEN_BACKUP"
    chmod 600 "$TOKEN_BACKUP"
  fi
}
guard_token_restore() {
  if [ -n "$TOKEN_BACKUP" ] && [ -s "$TOKEN_BACKUP" ]; then
    if [ ! -s "$ROOT/data/ring-state.json" ]; then
      echo "WARNING: ring-state.json was emptied during staging; restoring backup" >&2
      mkdir -p "$ROOT/data"
      cp -p "$TOKEN_BACKUP" "$ROOT/data/ring-state.json"
      chmod 600 "$ROOT/data/ring-state.json"
    fi
    rm -f "$TOKEN_BACKUP"
    TOKEN_BACKUP=""
  fi
}

# --- proxy-egress patches (idempotent; re-applied on every stage) ---
# On proxy-only networks two upstream assumptions break: (a) the Ring
# client's fetch ignores proxy env vars, so route it through a
# ProxyAgent when HTTPS_PROXY is set; (b) the startup network check uses
# direct DNS/TCP probes that always fail behind a proxy, so skip it when
# a proxy is configured. A third patch replaces an atomic-write helper
# that chowns its temp file (fails in some containers, silently blocking
# token rotation) with a plain mode-600 write. Note: none of this makes
# FCM push delivery work through a proxy — see the header.
apply_patches() {
  python3 - "$ROOT" <<'PYEOF'
import pathlib, sys
root = pathlib.Path(sys.argv[1])

rc = root / 'app/node_modules/@tsightler/ring-client-api/lib/rest-client.js'
if rc.exists():
    s = rc.read_text()
    if 'ProxyAgent' not in s:
        s = s.replace("import { Agent } from 'undici';",
                      "import { Agent, ProxyAgent } from 'undici';")
        s = s.replace(
            "const fetchAgent = new Agent({",
            "const fetchAgent = process.env.HTTPS_PROXY "
            "? new ProxyAgent(process.env.HTTPS_PROXY) : new Agent({")
        rc.write_text(s)
        print('patched rest-client.js (ProxyAgent)')
    else:
        print('rest-client.js ProxyAgent patch already present')

mj = root / 'app/lib/main.js'
if mj.exists():
    s = mj.read_text()
    if 'HTTPS_PROXY' not in s:
        old = """    async waitForNetwork() {
        while (!(await isOnline())) {"""
        new = """    async waitForNetwork() {
        // Proxy-only egress: direct probes always fail; skip the check
        // when a proxy is configured.
        if (process.env.HTTPS_PROXY) return
        while (!(await isOnline())) {"""
        assert old in s, 'waitForNetwork pattern not found'
        mj.write_text(s.replace(old, new))
        print('patched lib/main.js (waitForNetwork proxy skip)')
    else:
        print('lib/main.js waitForNetwork patch already present')

sj = root / 'app/lib/state.js'
if sj.exists():
    s = sj.read_text()
    if 'await writeFileAtomic' in s:
        s = s.replace("import { readFile } from 'fs/promises'",
                      "import { readFile, writeFile } from 'fs/promises'")
        s = s.replace(
            "await writeFileAtomic(this.file, JSON.stringify(this.data))",
            "await writeFile(this.file, JSON.stringify(this.data), "
            "{ mode: 0o600 })")
        sj.write_text(s)
        print('patched lib/state.js (plain writeFile, no chown)')
    else:
        print('lib/state.js writeFile patch already present')
PYEOF
}

stage_app() {
  guard_token_backup
  if [ ! -f "$ROOT/app/ring-mqtt.js" ]; then
    echo "staging ring-mqtt $RING_MQTT_TAG into app/ ..."
    rm -rf "$ROOT/app"
    git clone --depth 1 --branch "$RING_MQTT_TAG" \
      https://github.com/tsightler/ring-mqtt.git "$ROOT/app"
  fi
  if [ ! -d "$ROOT/app/node_modules" ]; then
    echo "npm install (app/) ..."
    (cd "$ROOT/app" && npm install --omit=dev)
  fi
  if [ ! -x "$ROOT/bin/go2rtc" ]; then
    echo "fetching go2rtc $GO2RTC_VERSION ..."
    mkdir -p "$ROOT/bin"
    local arch
    case "$(uname -m)" in
      x86_64) arch="amd64" ;;
      aarch64|arm64) arch="arm64" ;;
      *) echo "unsupported arch $(uname -m) for go2rtc" >&2; exit 1 ;;
    esac
    curl -fsSL -o "$ROOT/bin/go2rtc" \
      "https://github.com/AlexxIT/go2rtc/releases/download/${GO2RTC_VERSION}/go2rtc_linux_${arch}"
    chmod +x "$ROOT/bin/go2rtc"
  fi
  "$ROOT/bin/go2rtc" --version >/dev/null
  # Secrets live in data/ (mode 600); upstream standard runmode looks in
  # app/, so symlink the state file across.
  mkdir -p "$ROOT/data"
  [ -f "$ROOT/data/ring-state.json" ] || touch "$ROOT/data/ring-state.json"
  chmod 600 "$ROOT/data/ring-state.json"
  ln -sfn ../data/ring-state.json "$ROOT/app/ring-state.json"
  apply_patches
  guard_token_restore
  echo "app staged: ring-mqtt $RING_MQTT_TAG, go2rtc $GO2RTC_VERSION"
}

install_units() {
  mkdir -p "$UNIT_DIR"
  # ring-mqtt bridge unit. Generated here so no site path is committed.
  cat > "$UNIT_DIR/ring-mqtt.service" <<EOF
[Unit]
Description=ring-mqtt bridge (Ring Security ability, Path B)
After=network-online.target

[Service]
Type=simple
WorkingDirectory=$ROOT/app
Environment=RINGMQTT_CONFIG=../data/config.json
Environment=PATH=$ROOT/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=/usr/bin/env node $ROOT/app/ring-mqtt.js
Restart=always
RestartSec=10

[Install]
WantedBy=default.target
EOF
  echo "unit written: $UNIT_DIR/ring-mqtt.service"
  if [ -f "$ROOT/broker.js" ]; then
    cat > "$UNIT_DIR/ring-mqtt-broker.service" <<EOF
[Unit]
Description=Localhost MQTT broker (Ring Security ability)
After=network.target

[Service]
Type=simple
WorkingDirectory=$ROOT
ExecStart=/usr/bin/env node $ROOT/broker.js
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
    echo "unit written: $UNIT_DIR/ring-mqtt-broker.service"
  else
    echo "notice: broker.js not present (not yet published); broker unit skipped" >&2
    echo "notice: provide a localhost-only MQTT broker on 127.0.0.1:1883" >&2
  fi
  systemctl --user daemon-reload 2>/dev/null || \
    echo "notice: systemctl --user unavailable; units written but not loaded" >&2
}

check_binds() {
  # Fail loudly if any ability port listens beyond localhost. 55123 is
  # the transient auth UI: warn if it is listening at all.
  if ! command -v ss >/dev/null 2>&1; then
    echo "check-binds: ss not available; cannot verify binds" >&2
    return 1
  fi
  local rc=0 port line lines
  for port in 1883 8554 1984; do
    lines="$(ss -tln 2>/dev/null | grep -E "[:.]$port[[:space:]]" || true)"
    [ -z "$lines" ] && continue
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      case "$line" in
        *127.0.0.1:$port*|*'[::1]':$port*) ;;
        *) echo "BIND VIOLATION: port $port non-localhost: $line" >&2; rc=1 ;;
      esac
    done <<EOF
$lines
EOF
  done
  if ss -tln 2>/dev/null | grep -qE '[:.]55123[[:space:]]'; then
    echo "WARNING: auth UI port 55123 is listening; stop it when auth is done" >&2
  fi
  [ "$rc" -eq 0 ] && echo "check-binds: 1883/8554/1984 localhost-only (or not listening)"
  return "$rc"
}

prepare_data() {
  mkdir -p "$ROOT/data" "$ROOT/logs" "$ROOT/captures"
  if [ ! -f "$ROOT/data/config.json" ]; then
    if [ -f "$SCRIPT_DIR/config.example.json" ]; then
      cp "$SCRIPT_DIR/config.example.json" "$ROOT/data/config.json"
      echo "data/config.json created from config.example.json — replace every REPLACE_ME before enabling" >&2
    else
      echo "MISSING data/config.json and no config.example.json alongside" >&2
      exit 1
    fi
  fi
  chmod 600 "$ROOT/data/config.json"
  [ -f "$ROOT/data/ring-state.json" ] || touch "$ROOT/data/ring-state.json"
  chmod 600 "$ROOT/data/ring-state.json"
}

case "$ACTION" in
  stop)
    systemctl --user disable --now ring-mqtt.service 2>/dev/null || true
    systemctl --user disable --now ring-mqtt-broker.service 2>/dev/null || true
    echo "stopped bridge/broker units (data/config preserved)"
    ;;
  status)
    systemctl --user status ring-mqtt-broker.service --no-pager 2>/dev/null || \
      echo "broker unit: not loaded/active"
    systemctl --user status ring-mqtt.service --no-pager 2>/dev/null || \
      echo "ring-mqtt unit: not loaded/active"
    check_binds || true
    ;;
  check-binds)
    check_binds
    ;;
  enable-ring)
    if [ ! -s "$ROOT/data/ring-state.json" ]; then
      echo "REFUSING: data/ring-state.json is empty — no Ring token yet." >&2
      echo "The owner enters credentials only into ring-mqtt's own auth flow" >&2
      echo "(password + authenticator-app 2FA), on a page verified reachable" >&2
      echo "first. Never paste credentials into chat or this repo." >&2
      exit 1
    fi
    if grep -q 'REPLACE_ME' "$ROOT/data/config.json" 2>/dev/null; then
      echo "REFUSING: data/config.json still contains REPLACE_ME placeholders." >&2
      exit 1
    fi
    stage_app
    install_units
    systemctl --user enable --now ring-mqtt.service
    echo "ring-mqtt enabled+started"
    echo "reminder: MQTT motion delivery is broken where FCM egress is" >&2
    echo "blocked; verify with a controlled trigger before relying on it." >&2
    check_binds || true
    ;;
  install|repair)
    prepare_data
    stage_app
    install_units
    if [ -f "$ROOT/broker.js" ]; then
      systemctl --user enable --now ring-mqtt-broker.service 2>/dev/null || true
    fi
    # Bridge stays disabled until a token exists; once one does, repair
    # keeps it enabled+running (VM-replacement recovery).
    if [ -s "$ROOT/data/ring-state.json" ] && \
       ! grep -q 'REPLACE_ME' "$ROOT/data/config.json" 2>/dev/null; then
      systemctl --user enable --now ring-mqtt.service 2>/dev/null || true
      echo "ring-mqtt enabled+started (token present, config complete)"
    else
      systemctl --user disable ring-mqtt.service 2>/dev/null || true
      echo "ring-mqtt staged but not enabled (no token and/or placeholder config)"
    fi
    check_binds || true
    echo "done. Path A ingest code is not installed by this script (see header)."
    ;;
  *)
    echo "usage: $0 [install|repair|status|stop|enable-ring|check-binds]" >&2
    exit 2
    ;;
esac
