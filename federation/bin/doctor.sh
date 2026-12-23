#!/usr/bin/env bash
set -euo pipefail

resolve_self() {
  local src="${BASH_SOURCE[0]}"
  while [[ -L "$src" ]]; do
    local dir
    dir="$(cd -P -- "$(dirname -- "$src")" && pwd -P)"
    src="$(readlink "$src")"
    [[ "$src" != /* ]] && src="$dir/$src"
  done
  cd -P -- "$(dirname -- "$src")" && pwd -P
}

export PATH="$HOME/.local/bin:$PATH"
BIN_DIR="$(resolve_self)"
SYNC_SCRIPT="$BIN_DIR/sync-federation.sh"
QUOTA_BIN="$BIN_DIR/empire-quota"

detect_role() {
  if [[ -n "${EMPIRE_ROLE:-}" ]]; then
    printf '%s\n' "$EMPIRE_ROLE"
    return 0
  fi
  local hn=""
  hn="$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)"
  if [[ "$hn" == godecor-core* ]]; then
    printf 'center\n'
    return 0
  fi
  if port_open 127.0.0.1 18870; then
    printf 'center\n'
    return 0
  fi
  printf 'client\n'
}

port_open() {
  local host="$1" port="$2"
  python3 - "$host" "$port" <<'PY' 2>/dev/null
import socket, sys
host, port = sys.argv[1], int(sys.argv[2])
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.settimeout(0.8)
try:
    sys.exit(0 if s.connect_ex((host, port)) == 0 else 1)
finally:
    s.close()
PY
}

FAIL=0
WARN=0

ok()   { printf '[OK]   %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*"; WARN=$((WARN + 1)); }
fail() { printf '[FAIL] %s\n' "$*"; FAIL=$((FAIL + 1)); }

ROLE="$(detect_role)"
HOST="$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf 'unknown')"
if [[ "$ROLE" == "center" ]]; then
  MCP_PORT=18870
else
  MCP_PORT=18876
fi

echo "== Federation Doctor =="
echo "Host: $HOST | Role: $ROLE | OS: $(uname -s) $(uname -m)"
echo

# 1. Core CLI tools
for tool in git python3 uv node tmux; do
  if command -v "$tool" >/dev/null 2>&1; then
    ok "$tool: $(command -v "$tool")"
  else
    if [[ "$tool" == "git" || "$tool" == "python3" ]]; then
      fail "$tool: not found"
    else
      warn "$tool: not found"
    fi
  fi
done

echo
# 2. AI CLIs
if command -v agy >/dev/null 2>&1; then
  agy_ver="$(agy --version 2>&1 | head -n 1 || true)"
  ok "agy: ${agy_ver:-installed}"
else
  warn "agy: not found"
fi

if command -v codex >/dev/null 2>&1; then
  cx_ver="$(codex --version 2>&1 | head -n 1 || true)"
  ok "codex: ${cx_ver:-installed}"
else
  warn "codex: not found"
fi

echo
# 3. GitHub SSH auth (ssh -T exits 1 on successful auth with no shell)
if command -v ssh >/dev/null 2>&1; then
  ssh_out="$(ssh -T -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new git@github.com 2>&1 || true)"
  if [[ "$ssh_out" == *"successfully authenticated"* ]]; then
    ok "github ssh: authenticated"
  else
    warn "github ssh: ${ssh_out:-unreachable}"
  fi
else
  warn "ssh: not found"
fi

echo
# 4. L0 files
for f in "$HOME/.gemini/config/GEMINI.md" "$HOME/.codex/AGENTS.md" "$HOME/.codex-godecor-spb/AGENTS.md"; do
  if [[ -f "$f" ]]; then
    ok "L0 file: $f"
  else
    warn "L0 file missing: $f"
  fi
done

echo
# 5. sync-federation --check
if [[ -x "$SYNC_SCRIPT" ]]; then
  if sync_out="$("$SYNC_SCRIPT" --check 2>&1)"; then
    ok "sync-federation --check"
    printf '       %s\n' "$sync_out"
  else
    fail "sync-federation --check"
    printf '%s\n' "$sync_out" | sed 's/^/       /'
  fi
else
  fail "missing executable: $SYNC_SCRIPT"
fi

echo
# 6. empire-quota
if [[ -x "$QUOTA_BIN" ]]; then
  if q_out="$("$QUOTA_BIN" 2>&1)"; then
    ok "empire-quota:"
    printf '%s\n' "$q_out" | head -n 8 | sed 's/^/       /'
  else
    warn "empire-quota returned non-zero"
  fi
elif command -v empire-quota >/dev/null 2>&1; then
  if q_out="$(empire-quota 2>&1)"; then
    ok "empire-quota:"
    printf '%s\n' "$q_out" | head -n 8 | sed 's/^/       /'
  else
    warn "empire-quota returned non-zero"
  fi
else
  warn "empire-quota: not found"
fi

echo
# 7. MCP Hub
if port_open 127.0.0.1 "$MCP_PORT"; then
  ok "MCP Hub godecor: http://127.0.0.1:${MCP_PORT}/mcp (listening)"
else
  warn "MCP Hub godecor: 127.0.0.1:${MCP_PORT} not reachable"
fi

# 8. Egress proxy on center
if [[ "$ROLE" == "center" ]]; then
  if port_open 127.0.0.1 10808; then
    ok "Egress proxy: 127.0.0.1:10808 (listening)"
  else
    warn "Egress proxy: 127.0.0.1:10808 not listening"
  fi
fi

# 9. Architecture & SSOT audit on center
if [[ "$ROLE" == "center" ]]; then
  echo
  if audit_out="$("$BIN_DIR/fed" audit 2>&1)"; then
    ok "fed audit"
    printf '%s\n' "$audit_out" | tail -n 1 | sed 's/^/       /'
  else
    fail "fed audit"
    printf '%s\n' "$audit_out" | sed 's/^/       /'
  fi
fi

echo
echo "Summary: failures=$FAIL warnings=$WARN"
if ((FAIL > 0)); then
  exit 1
fi
exit 0
