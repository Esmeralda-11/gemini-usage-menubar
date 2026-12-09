#!/bin/sh
set -eu
umask 077

export PATH="${PATH:+$PATH:}/usr/bin:/bin:/usr/sbin:/sbin"

HOST_DIR="$(CDPATH= cd -- "$(dirname "$0")" && pwd)"

if [ -z "${HOME:-}" ]; then
  case "$HOST_DIR" in
    */.gemini-usage/host)
      HOME="${HOST_DIR%/.gemini-usage/host}"
      ;;
    *)
      _gu_user="$(id -un 2>/dev/null || true)"
      if [ -n "$_gu_user" ] && [ -d "/Users/$_gu_user" ]; then
        HOME="/Users/$_gu_user"
      else
        echo "[host-boot] ERROR: Cannot resolve valid user HOME directory; refusing /tmp fallback." >&2
        exit 1
      fi
      ;;
  esac
  export HOME
fi

STATE_DIR="$HOME/.gemini-usage"
LOG_FILE="$STATE_DIR/host-boot.log"
mkdir -p "$STATE_DIR" 2>/dev/null || true
chmod 700 "$STATE_DIR" 2>/dev/null || true
if [ ! -f "$LOG_FILE" ]; then
  : > "$LOG_FILE" 2>/dev/null || true
fi
chmod 600 "$LOG_FILE" 2>/dev/null || true
exec 2>>"$LOG_FILE"

is_node18_plus() {
  _cand="$1"
  [ -n "$_cand" ] && [ -x "$_cand" ] || return 1
  _maj="$("$_cand" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
  case "$_maj" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "$_maj" -ge 18 ]
}

RESOLVED_NODE=""

# 1. Explicit NODE_BIN environment variable
if is_node18_plus "${NODE_BIN:-}"; then
  RESOLVED_NODE="$NODE_BIN"
fi

# 2. Current PATH lookup
if [ -z "$RESOLVED_NODE" ]; then
  _path_node="$(command -v node 2>/dev/null || true)"
  if is_node18_plus "$_path_node"; then
    RESOLVED_NODE="$_path_node"
  fi
fi

# 3-7. Standard macOS & Node version manager locations
if [ -z "$RESOLVED_NODE" ]; then
  for _candidate in \
    "/opt/homebrew/bin/node" \
    "/usr/local/bin/node" \
    "$HOME/.local/bin/node" \
    "$HOME/.volta/bin/node" \
    "$HOME/.fnm/current/bin/node"; do
    if is_node18_plus "$_candidate"; then
      RESOLVED_NODE="$_candidate"
      break
    fi
  done
fi

# 9. Latest version under $HOME/.nvm/versions/node/*/bin/node
if [ -z "$RESOLVED_NODE" ]; then
  _best_nvm=""
  _best_score=-1
  for _candidate in "$HOME"/.nvm/versions/node/*/bin/node; do
    if [ -x "$_candidate" ]; then
      _ver_dir="${_candidate%/bin/node}"
      _ver_str="${_ver_dir##*/}"
      _ver_str="${_ver_str#v}"
      _maj="${_ver_str%%.*}"
      _rest="${_ver_str#*.}"
      if [ "$_rest" = "$_ver_str" ]; then
        _min=0
        _pat=0
      else
        _min="${_rest%%.*}"
        _pat="${_rest#*.}"
        if [ "$_pat" = "$_rest" ]; then
          _pat=0
        else
          _pat="${_pat%%.*}"
        fi
      fi
      _maj="${_maj%%[!0-9]*}"
      _min="${_min%%[!0-9]*}"
      _pat="${_pat%%[!0-9]*}"
      _score=$(( ${_maj:-0} * 1000000 + ${_min:-0} * 1000 + ${_pat:-0} ))
      if [ "$_score" -ge "$_best_score" ]; then
        _best_score="$_score"
        _best_nvm="$_candidate"
      fi
    fi
  done
  if [ -n "$_best_nvm" ]; then
    RESOLVED_NODE="$_best_nvm"
  fi
fi

# 10. Optional local fallback recorded during register-bridge.sh
if [ -z "$RESOLVED_NODE" ] && [ -r "$HOST_DIR/node-path" ]; then
  IFS= read -r _saved_node < "$HOST_DIR/node-path" || true
  if is_node18_plus "${_saved_node:-}"; then
    RESOLVED_NODE="$_saved_node"
  fi
fi

if [ -z "$RESOLVED_NODE" ]; then
  _ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "unknown-time")"
  printf '[%s] [host-boot] ERROR: Node.js >= 18 executable not found. Checked NODE_BIN, PATH, /opt/homebrew/bin/node, /usr/local/bin/node, $HOME/.local/bin/node, $HOME/.volta/bin/node, $HOME/.fnm/current/bin/node, and $HOME/.nvm/versions/node/*/bin/node.\n' "$_ts" >> "$LOG_FILE"
  exit 127
fi

NODE_BIN="$RESOLVED_NODE"
exec "$NODE_BIN" --no-warnings "$HOST_DIR/bridge-host.mjs" "$@"
