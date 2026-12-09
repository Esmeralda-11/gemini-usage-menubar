#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
HOST_NAME="com.esmeralda.gemini_usage_bridge"
EXT_ID="nnicicidikekpkldgibphoolhpaaegjg"

find_node_bin() {
  local -a candidates=()
  if [[ -n "${NODE_BIN:-}" ]]; then
    candidates+=("$NODE_BIN")
  fi
  local path_node
  path_node="$(command -v node 2>/dev/null || true)"
  if [[ -n "$path_node" ]]; then
    candidates+=("$path_node")
  fi
  candidates+=(
    "/opt/homebrew/bin/node"
    "/usr/local/bin/node"
    "$HOME/.local/bin/node"
    "$HOME/.volta/bin/node"
    "$HOME/.fnm/current/bin/node"
  )

  local -a nvm_nodes=("$HOME"/.nvm/versions/node/*/bin/node(N))
  if (( ${#nvm_nodes[@]} > 0 )); then
    local -a sorted_nvm=("${(@f)$(printf '%s\n' "${nvm_nodes[@]}" | sort -t. -k1,1V -k2,2n -k3,3n 2>/dev/null || printf '%s\n' "${nvm_nodes[@]}")}")
    local idx
    for (( idx=${#sorted_nvm[@]}; idx>=1; idx-- )); do
      candidates+=("${sorted_nvm[$idx]}")
    done
  fi

  local candidate major
  for candidate in "${candidates[@]}"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      major="$("$candidate" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
      if [[ "$major" =~ ^[0-9]+$ ]] && (( major >= 18 )); then
        printf '%s\n' "${candidate:A}"
        return 0
      fi
    fi
  done
  return 1
}

REAL_NODE="$(find_node_bin || true)"
if [[ -z "$REAL_NODE" ]]; then
  echo "Error: Node.js >= 18 is required to run the Native Messaging bridge, but no compatible node binary was found." >&2
  exit 1
fi
NODE_VERSION="$("$REAL_NODE" -v)"
echo "Found Node.js ${NODE_VERSION} at ${REAL_NODE}"

# Deploy Native Messaging host + shared parser.js onto internal user directory
STATE_DIR="$HOME/.gemini-usage"
LOCAL_HOST_DIR="$STATE_DIR/host"
HOST_EXEC="$LOCAL_HOST_DIR/run-bridge-host.sh"
HOST_SCRIPT="$LOCAL_HOST_DIR/bridge-host.mjs"
HOST_PARSER="$LOCAL_HOST_DIR/parser.js"
NODE_FALLBACK_FILE="$LOCAL_HOST_DIR/node-path"

mkdir -p "$STATE_DIR" "$STATE_DIR/hosts" "$STATE_DIR/snapshots" "$LOCAL_HOST_DIR"
chmod 700 "$STATE_DIR" "$STATE_DIR/hosts" "$STATE_DIR/snapshots" "$LOCAL_HOST_DIR"

# Sync a stable local copy of chrome-bridge into ~/.gemini-usage/chrome-bridge so
# moving the app to /Applications or deleting the build checkout never breaks "Open Extension Folder".
LOCAL_EXT_DIR="$STATE_DIR/chrome-bridge"
rm -rf "$LOCAL_EXT_DIR"
cp -R "$ROOT_DIR/chrome-bridge" "$LOCAL_EXT_DIR"
chmod 700 "$LOCAL_EXT_DIR"
xattr -cr "$LOCAL_EXT_DIR" 2>/dev/null || true

cp "$ROOT_DIR/bridge/bridge-host.mjs" "$HOST_SCRIPT"
cp "$ROOT_DIR/chrome-bridge/parser.js" "$HOST_PARSER"
cp "$ROOT_DIR/bridge/run-bridge-host.sh" "$HOST_EXEC"
printf '%s\n' "$REAL_NODE" > "$NODE_FALLBACK_FILE"

chmod 700 "$HOST_EXEC" "$HOST_SCRIPT"
chmod 600 "$HOST_PARSER" "$NODE_FALLBACK_FILE"
xattr -c "$HOST_EXEC" "$HOST_SCRIPT" "$HOST_PARSER" "$NODE_FALLBACK_FILE" 2>/dev/null || true

CHROME_BASE="$HOME/Library/Application Support/Google/Chrome"
TARGET_DIR="$CHROME_BASE/NativeMessagingHosts"
MANIFEST_PATH="$TARGET_DIR/${HOST_NAME}.json"
mkdir -p "$TARGET_DIR"
chmod 700 "$TARGET_DIR" 2>/dev/null || true
cat > "$MANIFEST_PATH" <<EOF
{
  "name": "${HOST_NAME}",
  "description": "Gemini Usage MenuBar Native Messaging Bridge",
  "path": "${HOST_EXEC}",
  "type": "stdio",
  "allowed_origins": [
    "chrome-extension://${EXT_ID}/"
  ]
}
EOF
chmod 600 "$MANIFEST_PATH"
xattr -c "$MANIFEST_PATH" 2>/dev/null || true
echo "Registered: $MANIFEST_PATH -> $HOST_EXEC"

# Snapshot zero-PII Chrome profile directory list (dir + displayName + extensionInstalled, NEVER emails)
# into ~/.gemini-usage/chrome-profiles-cache.json (0600) so macOS 15+ App Data Protection never
# blocks the menu bar app or Native Messaging host from discovering profiles.
"$REAL_NODE" --input-type=module - "$HOST_SCRIPT" <<'JS'
import { pathToFileURL } from "node:url";

const hostScript = process.argv[2];
try {
  const mod = await import(pathToFileURL(hostScript).href);
  if (typeof mod.discoverChromeProfiles === "function" && typeof mod.writeChromeProfilesCache === "function") {
    const profiles = mod.discoverChromeProfiles(undefined, { allowCacheWrite: false });
    if (profiles.length > 0 && mod.writeChromeProfilesCache(profiles)) {
      console.log(`Synced Chrome profiles cache: ${profiles.length} profile(s)`);
    }
  }
} catch {}
JS

# Built-in clean-env (env -i HOME="$HOME") Native Messaging framing self-test
"$REAL_NODE" - "$HOST_EXEC" <<'JS'
const { spawnSync } = require("node:child_process");

const hostExec = process.argv[2];
const req = Buffer.from(JSON.stringify({ type: "ping" }), "utf8");
const header = Buffer.alloc(4);
header.writeUInt32LE(req.length, 0);

const res = spawnSync("/usr/bin/env", ["-i", `HOME=${process.env.HOME}`, hostExec], {
  input: Buffer.concat([header, req]),
  timeout: 5000,
});

if (res.error) {
  console.error("Self-test spawn error:", res.error);
  process.exit(1);
}

const out = res.stdout || Buffer.alloc(0);
if (out.length < 4) {
  const errText = (res.stderr || Buffer.alloc(0)).toString("utf8").trim();
  console.error(`Self-test failed: empty stdout (rc=${res.status}, err=${errText})`);
  process.exit(1);
}

const frames = [];
let offset = 0;
while (offset + 4 <= out.length) {
  const frameLen = out.readUInt32LE(offset);
  if (offset + 4 + frameLen > out.length) break;
  frames.push(JSON.parse(out.subarray(offset + 4, offset + 4 + frameLen).toString("utf8")));
  offset += 4 + frameLen;
}
const payload = frames.find((f) => f && f.type === "pong");
if (!payload) {
  console.error(`Self-test failed: no pong frame in ${JSON.stringify(frames)}`);
  process.exit(1);
}
if (payload.schemaVersion !== undefined && payload.schemaVersion !== 5) {
  console.error(`Self-test failed: expected schemaVersion 5, got ${JSON.stringify(payload)}`);
  process.exit(1);
}

console.log(`Native Messaging env -i self-test: OK (v${payload.schemaVersion ?? 5} pong from pid=${payload.pid ?? "unknown"}, profile=${payload.boundProfileDir ?? "unbound"})`);
JS
