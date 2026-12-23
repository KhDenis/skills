#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<EOF
Usage: ${0##*/} [--overlay <dir>] [--workspace <dir>] [--role center|client] [--check]

Idempotent federation sync for Antigravity (agy) and Codex (codex).
EOF
}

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

realpath_safe() {
  python3 - "$1" <<'PY' 2>/dev/null || printf '%s\n' "$1"
import os, sys
print(os.path.realpath(os.path.expanduser(sys.argv[1])))
PY
}

port_open() {
  local host="$1" port="$2"
  python3 - "$host" "$port" <<'PY' 2>/dev/null
import socket, sys
host, port = sys.argv[1], int(sys.argv[2])
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.settimeout(0.5)
try:
    sys.exit(0 if s.connect_ex((host, port)) == 0 else 1)
finally:
    s.close()
PY
}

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

BIN_DIR="$(resolve_self)"
MODE="sync"
OVERLAY_ARG="${EMPIRE_OVERLAY_DIR:-}"
WORKSPACE_ARG="${EMPIRE_WORKSPACE:-}"
ROLE_ARG="${EMPIRE_ROLE:-}"

while (($#)); do
  case "$1" in
    --overlay)
      [[ $# -ge 2 ]] || { echo "ERROR: --overlay requires a directory" >&2; exit 2; }
      OVERLAY_ARG="$2"; shift 2 ;;
    --workspace)
      [[ $# -ge 2 ]] || { echo "ERROR: --workspace requires a directory" >&2; exit 2; }
      WORKSPACE_ARG="$2"; shift 2 ;;
    --role)
      [[ $# -ge 2 ]] || { echo "ERROR: --role requires center or client" >&2; exit 2; }
      ROLE_ARG="$2"; shift 2 ;;
    --check)
      MODE="check"; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# Auto-discover overlay directory
if [[ -n "$OVERLAY_ARG" ]]; then
  OVERLAY_DIR="$OVERLAY_ARG"
elif [[ -d "$HOME/workspace/domains/godecor/empire" ]]; then
  OVERLAY_DIR="$HOME/workspace/domains/godecor/empire"
elif [[ -d "$HOME/Projects/GoDecor/source/empire" ]]; then
  OVERLAY_DIR="$HOME/Projects/GoDecor/source/empire"
else
  OVERLAY_DIR="$HOME/.config/empire"
fi

if [[ ! -d "$OVERLAY_DIR" ]]; then
  echo "ERROR: Overlay directory not found: $OVERLAY_DIR" >&2
  exit 1
fi
OVERLAY_REAL="$(realpath_safe "$OVERLAY_DIR")"

# Auto-discover workspace directory
if [[ -n "$WORKSPACE_ARG" ]]; then
  WORKSPACE_DIR="$WORKSPACE_ARG"
elif [[ -d "$HOME/workspace" ]]; then
  WORKSPACE_DIR="$HOME/workspace"
elif [[ -d "$HOME/Projects" ]]; then
  WORKSPACE_DIR="$HOME/Projects"
else
  WORKSPACE_DIR="$HOME/workspace"
fi
WORKSPACE_DIR="${WORKSPACE_DIR%/}"

# Detect role
if [[ -n "$ROLE_ARG" ]]; then
  ROLE="$ROLE_ARG"
else
  ROLE="$(detect_role)"
fi

case "$ROLE" in
  center) MCP_URL="http://127.0.0.1:18870/mcp" ;;
  client) MCP_URL="http://127.0.0.1:18876/mcp" ;;
  *) echo "ERROR: Invalid role '$ROLE' (expected center or client)" >&2; exit 2 ;;
esac

EMPIRE_CFG="$HOME/.config/empire"
EMPIRE_CFG_REAL="$(realpath_safe "$EMPIRE_CFG")"
ERRORS=0
err() { echo "ERROR: $*" >&2; ERRORS=$((ERRORS + 1)); }

sync_symlink() {
  local src="$1" dst="$2"
  local src_real
  src_real="$(realpath_safe "$src")"
  if [[ "$MODE" == "sync" ]]; then
    mkdir -p -- "$(dirname -- "$dst")"
    if [[ -L "$dst" ]]; then
      local cur
      cur="$(readlink "$dst")"
      if [[ "$cur" != "$src_real" ]]; then
        ln -sfn -- "$src_real" "$dst"
      fi
    elif [[ -e "$dst" ]]; then
      # Do not clobber non-symlink user files silently if identical or different;
      # replace empire overlay links only when source is strictly inside a different overlay.
      local dst_real
      dst_real="$(realpath_safe "$dst")"
      if [[ "$dst_real" != "$src_real" ]]; then
        err "Refusing to overwrite non-symlink path: $dst (expected symlink -> $src_real)"
      fi
    else
      ln -s -- "$src_real" "$dst"
    fi
  else
    if [[ ! -L "$dst" ]]; then
      err "Missing or non-symlink: $dst (expected -> $src_real)"
    else
      local cur
      cur="$(readlink "$dst")"
      if [[ "$(realpath_safe "$cur")" != "$src_real" ]]; then
        err "Symlink mismatch: $dst -> $cur (expected -> $src_real)"
      fi
    fi
  fi
}

sync_copy_file() {
  local src="$1" dst="$2"
  if [[ ! -f "$src" ]]; then
    return 0
  fi
  if [[ "$MODE" == "sync" ]]; then
    mkdir -p -- "$(dirname -- "$dst")"
    if [[ -f "$dst" ]] && cmp -s -- "$src" "$dst"; then
      return 0
    fi
    local tmp
    tmp="$(mktemp "$(dirname -- "$dst")/.sync.XXXXXX")"
    cp -- "$src" "$tmp"
    mv -f -- "$tmp" "$dst"
  else
    if [[ ! -f "$dst" ]]; then
      err "Missing L0 file: $dst (source: $src)"
    elif ! cmp -s -- "$src" "$dst"; then
      err "Out-of-sync L0 file: $dst differs from $src"
    fi
  fi
}

# 1. Symlink overlay items into ~/.config/empire/ (NEVER touch quota.json!)
if [[ "$MODE" == "sync" ]]; then
  mkdir -p -- "$EMPIRE_CFG"
fi

if [[ "$OVERLAY_REAL" != "$EMPIRE_CFG_REAL" ]]; then
  OVERLAY_ITEMS=(
    "GLOBAL_AGENTS.md"
    "TOPOLOGY.md"
    "FEDERAL_CONSTITUTION.md"
    "SKILLS.md"
    "skills"
    "workspace-manifest.json"
    "ARCHITECTURE.md"
  )
  for item in "${OVERLAY_ITEMS[@]}"; do
    if [[ "$item" == "quota.json" ]]; then
      continue
    fi
    src="$OVERLAY_REAL/$item"
    dst="$EMPIRE_CFG/$item"
    if [[ -e "$src" ]]; then
      sync_symlink "$src" "$dst"
    fi
  done
fi

# 2. Sync L0 files
CODEX_DIR="$HOME/.codex"
CODEX_SPB_DIR="$HOME/.codex-godecor-spb"
CODEX_SAME_PROFILE=0
if [[ -e "$CODEX_DIR" && -e "$CODEX_SPB_DIR" ]]; then
  if [[ "$(realpath_safe "$CODEX_DIR")" == "$(realpath_safe "$CODEX_SPB_DIR")" ]]; then
    CODEX_SAME_PROFILE=1
  fi
elif [[ -L "$CODEX_DIR" ]]; then
  codex_link_real="$(realpath_safe "$CODEX_DIR")"
  spb_target_real="$(realpath_safe "$CODEX_SPB_DIR")"
  if [[ "$codex_link_real" == "$spb_target_real" ]]; then
    CODEX_SAME_PROFILE=1
  fi
fi

if [[ -d "$OVERLAY_REAL/l0" ]]; then
  sync_copy_file "$OVERLAY_REAL/l0/GEMINI.md" "$HOME/.gemini/config/GEMINI.md"
  if ((CODEX_SAME_PROFILE == 0)); then
    sync_copy_file "$OVERLAY_REAL/l0/codex-personal.AGENTS.md" "$CODEX_DIR/AGENTS.md"
  fi
  sync_copy_file "$OVERLAY_REAL/l0/codex-godecor.AGENTS.md" "$CODEX_SPB_DIR/AGENTS.md"
fi

# 3. Sync e-* skills with frontmatter validation & stale symlink cleanup
SSOT_SKILLS="$EMPIRE_CFG/skills"
if [[ ! -d "$SSOT_SKILLS" && -d "$OVERLAY_REAL/skills" ]]; then
  SSOT_SKILLS="$OVERLAY_REAL/skills"
fi

extract_frontmatter_name() {
  local file="$1"
  awk '
    NR == 1 { if ($0 != "---") exit 1; in_fm = 1; next }
    in_fm && $0 == "---" { exit 0 }
    in_fm && $0 ~ /^name:[[:space:]]*/ {
      val = $0
      sub(/^name:[[:space:]]*/, "", val)
      sub(/[[:space:]]*(#.*)?$/, "", val)
      gsub(/^["'\'']|["'\'']$/, "", val)
      print val
      exit 0
    }
  ' "$file"
}

SKILL_COUNT=0
if [[ -d "$SSOT_SKILLS" ]]; then
  SSOT_SKILLS_REAL="$(realpath_safe "$SSOT_SKILLS")"
  shopt -s nullglob
  SKILLS=()
  for entry in "$SSOT_SKILLS_REAL"/*; do
    [[ -d "$entry" ]] || continue
    name="${entry##*/}"
    [[ "$name" == e-* ]] || continue
    if [[ ! -f "$entry/SKILL.md" ]]; then
      err "Missing SKILL.md in $entry"
      continue
    fi
    fm_name="$(extract_frontmatter_name "$entry/SKILL.md" || true)"
    if [[ "$fm_name" != "$name" ]]; then
      err "Frontmatter name mismatch in $entry/SKILL.md (expected '$name', got '${fm_name:-<empty>}')"
      continue
    fi
    SKILLS+=("$name")
  done
  SKILL_COUNT="${#SKILLS[@]}"

  is_active_skill() {
    local needle="$1" s
    for s in "${SKILLS[@]}"; do
      [[ "$s" == "$needle" ]] && return 0
    done
    return 1
  }

  TARGETS=("$HOME/.gemini/config/skills")
  if ((CODEX_SAME_PROFILE == 0)); then
    TARGETS+=("$CODEX_DIR/skills")
  fi
  TARGETS+=("$CODEX_SPB_DIR/skills")

  for target in "${TARGETS[@]}"; do
    if [[ "$MODE" == "sync" ]]; then
      mkdir -p -- "$target"
    elif [[ ! -d "$target" ]]; then
      err "Missing skills target directory: $target"
      continue
    fi

    for name in "${SKILLS[@]}"; do
      src="$SSOT_SKILLS_REAL/$name"
      dst="$target/$name"
      if [[ "$MODE" == "sync" ]]; then
        if [[ -L "$dst" ]]; then
          cur="$(readlink "$dst")"
          if [[ "$(realpath_safe "$cur")" != "$src" ]]; then
            ln -sfn -- "$src" "$dst"
          fi
        elif [[ -e "$dst" ]]; then
          err "Refusing to overwrite non-symlink skill path: $dst"
        else
          ln -s -- "$src" "$dst"
        fi
      else
        if [[ ! -L "$dst" ]]; then
          err "Missing or non-symlink skill link: $dst"
        elif [[ "$(realpath_safe "$(readlink "$dst")")" != "$src" ]]; then
          err "Skill symlink mismatch: $dst -> $(readlink "$dst") (expected $src)"
        fi
      fi
    done

    # Clean/check broken or stale symlinks pointing into SSOT
    for entry in "$target"/*; do
      base="${entry##*/}"
      [[ "$base" == ".system" || "$base" == "synced" ]] && continue
      [[ -L "$entry" ]] || continue
      dest="$(readlink "$entry")"
      if [[ "$dest" == "$SSOT_SKILLS_REAL/"* || "$dest" == "$OVERLAY_REAL/skills/"* || "$dest" == "$EMPIRE_CFG/skills/"* ]]; then
        if ! is_active_skill "$base" || [[ ! -d "$dest" || ! -f "$dest/SKILL.md" ]]; then
          if [[ "$MODE" == "sync" ]]; then
            rm -f -- "$entry"
          else
            err "Stale/broken SSOT skill symlink: $entry -> $dest"
          fi
        fi
      fi
    done
  done
  shopt -u nullglob
else
  err "Skills directory not found: $SSOT_SKILLS"
fi

# 4. Configure unified godecor MCP for Gemini & Codex
update_gemini_mcp() {
  python3 - "$HOME/.gemini/config/mcp_config.json" "$MCP_URL" "$MODE" <<'PY'
import json, pathlib, sys, tempfile, os

path = pathlib.Path(sys.argv[1])
url = sys.argv[2]
mode = sys.argv[3]

if path.exists():
    raw = path.read_text(encoding="utf-8")
    data = json.loads(raw) if raw.strip() else {}
else:
    data = {}

if not isinstance(data, dict):
    print(f"ERROR: invalid JSON object in {path}", file=sys.stderr)
    sys.exit(1)

servers = data.setdefault("mcpServers", {})
if not isinstance(servers, dict):
    print(f"ERROR: mcpServers is not an object in {path}", file=sys.stderr)
    sys.exit(1)

existing = servers.get("godecor")
if isinstance(existing, dict):
    key = "url" if ("url" in existing and "serverUrl" not in existing) else "serverUrl"
    desired = dict(existing)
    desired[key] = url
else:
    desired = {"serverUrl": url}

if existing == desired:
    sys.exit(0)

if mode == "check":
    print(f"ERROR: {path} mcpServers.godecor out of sync (expected {desired}, got {existing})", file=sys.stderr)
    sys.exit(1)

servers["godecor"] = desired
path.parent.mkdir(parents=True, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix=".mcp_config.", suffix=".tmp", dir=str(path.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(data, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
    os.replace(tmp, path)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
}

MANIFEST_FILE=""
if [[ -f "$OVERLAY_REAL/workspace-manifest.json" ]]; then
  MANIFEST_FILE="$OVERLAY_REAL/workspace-manifest.json"
elif [[ -f "$EMPIRE_CFG/workspace-manifest.json" ]]; then
  MANIFEST_FILE="$EMPIRE_CFG/workspace-manifest.json"
fi

update_codex_toml() {
  local cfg="$1"
  python3 - "$cfg" "$MCP_URL" "$WORKSPACE_DIR" "$MODE" "$ROLE" "$MANIFEST_FILE" <<'PY'
import json, os, pathlib, re, sys, tempfile

path = pathlib.Path(sys.argv[1])
url = sys.argv[2]
workspace = sys.argv[3]
mode = sys.argv[4]
role = sys.argv[5]
manifest_path = sys.argv[6]

text = path.read_text(encoding="utf-8") if path.exists() else ""
lines = text.splitlines(keepends=True)

header_re = re.compile(r"^\s*(\[\[?[^\]]+\]\]?)\s*(?:#.*)?$")

def split_sections(src_lines):
    preamble = []
    sections = []
    cur_name = None
    cur_body = []
    for line in src_lines:
        m = header_re.match(line)
        if m:
            if cur_name is not None:
                sections.append((cur_name, cur_body))
            cur_name = m.group(1).strip()
            cur_body = [line]
        else:
            if cur_name is None:
                preamble.append(line)
            else:
                cur_body.append(line)
    if cur_name is not None:
        sections.append((cur_name, cur_body))
    return preamble, sections

def normalize_key(name):
    return re.sub(r"\s+", "", name)

def upsert_kv(body, key, value_toml):
    pat = re.compile(rf"^\s*{re.escape(key)}\s*=")
    new_line = f"{key} = {value_toml}\n"
    out = []
    found = False
    for line in body:
        if pat.match(line):
            if not found:
                out.append(new_line)
                found = True
        else:
            out.append(line)
    if not found:
        # Insert before trailing blank lines
        insert_at = len(out)
        while insert_at > 1 and out[insert_at - 1].strip() == "":
            insert_at -= 1
        out.insert(insert_at, new_line)
    return out

preamble, sections = split_sections(lines)

def apply_section(sec_list, target_header, key, value_toml):
    target_token = f"[{target_header}]"
    target_norm = normalize_key(target_token)
    matched_indices = [i for i, (n, _) in enumerate(sec_list) if normalize_key(n) == target_norm]
    if matched_indices:
        keep_idx = matched_indices[0]
        header, body = sec_list[keep_idx]
        sec_list[keep_idx] = (header, upsert_kv(body, key, value_toml))
        # Deduplicate any extra identical sections
        for extra in reversed(matched_indices[1:]):
            del sec_list[extra]
    else:
        if sec_list and sec_list[-1][1] and not sec_list[-1][1][-1].endswith("\n"):
            sec_list[-1][1][-1] += "\n"
        body = [f"{target_token}\n", f"{key} = {value_toml}\n"]
        sec_list.append((target_token, body))

url_toml = '"' + url.replace('\\', '\\\\').replace('"', '\\"') + '"'
ws_escaped = workspace.replace('\\', '\\\\').replace('"', '\\"')
proj_header = f'projects."{ws_escaped}"'

apply_section(sections, "mcp_servers.godecor", "url", url_toml)
apply_section(sections, proj_header, "trust_level", '"trusted"')

if role == "center" and manifest_path and pathlib.Path(manifest_path).is_file():
    mdata = json.loads(pathlib.Path(manifest_path).read_text(encoding="utf-8"))
    ws_path = pathlib.Path(workspace).expanduser()
    for grp, items in (mdata.get("groups") or {}).items():
        if not isinstance(items, dict):
            continue
        for key, spec in items.items():
            if not isinstance(spec, dict):
                continue
            rel = spec.get("path") or f"{grp}/{key}"
            p = pathlib.Path(os.path.expandvars(os.path.expanduser(rel)))
            if not p.is_absolute():
                p = ws_path / p
            if p.exists():
                p_esc = str(p).replace("\\", "\\\\").replace('"', '\\"')
                apply_section(sections, f'projects."{p_esc}"', "trust_level", '"trusted"')

parts = []
if preamble:
    parts.append("".join(preamble))
for idx, (_, body) in enumerate(sections):
    chunk = "".join(body)
    if parts and not parts[-1].endswith("\n\n"):
        if not parts[-1].endswith("\n"):
            parts.append("\n\n")
        else:
            parts.append("\n")
    parts.append(chunk)

new_text = "".join(parts)
if new_text and not new_text.endswith("\n"):
    new_text += "\n"

if new_text == text:
    sys.exit(0)

if mode == "check":
    print(f"ERROR: {path} needs update for [mcp_servers.godecor] / [{proj_header}]", file=sys.stderr)
    sys.exit(1)

path.parent.mkdir(parents=True, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix=".codex_config.", suffix=".tmp", dir=str(path.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(new_text)
    if path.exists():
        try:
            os.chmod(tmp, path.stat().st_mode & 0o777)
        except OSError:
            pass
    os.replace(tmp, path)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
}

if ! update_gemini_mcp; then
  ERRORS=$((ERRORS + 1))
fi

CODEX_CFGS=()
if ((CODEX_SAME_PROFILE == 0)); then
  CODEX_CFGS+=("$CODEX_DIR/config.toml")
fi
CODEX_CFGS+=("$CODEX_SPB_DIR/config.toml")

for cfg in "${CODEX_CFGS[@]}"; do
  if ! update_codex_toml "$cfg"; then
    ERRORS=$((ERRORS + 1))
  fi
done

# 4b. Workspace ARCHITECTURE.md symlink & Antigravity projects SSOT (center role)
if [[ "$ROLE" == "center" && -f "$OVERLAY_REAL/ARCHITECTURE.md" ]]; then
  sync_symlink "$OVERLAY_REAL/ARCHITECTURE.md" "$WORKSPACE_DIR/ARCHITECTURE.md"
fi

sync_antigravity_projects() {
  if [[ "$ROLE" != "center" || -z "$MANIFEST_FILE" || ! -f "$MANIFEST_FILE" ]]; then
    return 0
  fi
  python3 - "$MANIFEST_FILE" "$WORKSPACE_DIR" "$HOME/.gemini/config/projects" "$HOME/.gemini/config/projects.bak-sync" "$MODE" <<'PY'
import json, os, pathlib, shutil, sys, tempfile, time, uuid

manifest_path = pathlib.Path(sys.argv[1])
ws_dir = pathlib.Path(sys.argv[2]).expanduser()
proj_dir = pathlib.Path(sys.argv[3])
bak_dir = pathlib.Path(sys.argv[4])
mode = sys.argv[5]

PREFIX_MAP = {
    "domains": "[Domain]",
    "factories": "[Factory]",
    "platform": "[Platform]",
    "projects": "[Project]",
    "personal": "[Personal]",
}

ACRONYMS = {
    "crm": "CRM",
    "kb": "KB",
    "kp": "KP",
    "kps": "KPs",
    "ha": "HA",
    "cdek": "CDEK",
    "mir": "MIR",
    "godecor": "GoDecor",
}

def format_title(slug, spec):
    if spec.get("title"):
        return str(spec["title"]).strip()
    parts = [ACRONYMS.get(tok.lower(), tok.capitalize()) for tok in slug.split("-") if tok]
    return " ".join(parts) if parts else slug

def make_entry(key, display_name, abs_path, explicit_id=None):
    uid = str(explicit_id).strip() if explicit_id else str(uuid.uuid5(uuid.NAMESPACE_URL, f"empire-agy-project:{key}"))
    return uid, {
        "id": uid,
        "name": display_name,
        "projectResources": {
            "resources": [
                {
                    "folderUri": f"file://{abs_path}"
                }
            ]
        },
        "permissionGrants": {
            "v2Migrated": True
        },
        "settings": {},
        "isWorkspaceOnly": False,
    }

def extract_uris(obj):
    uris = set()
    res = ((obj or {}).get("projectResources") or {}).get("resources") or []
    for r in res:
        if not isinstance(r, dict):
            continue
        u = r.get("folderUri") or (r.get("gitFolder") or {}).get("folderUri")
        if u:
            uris.add(str(u).rstrip("/"))
    return uris

mdata = json.loads(manifest_path.read_text(encoding="utf-8"))
expected = {}

for grp, items in (mdata.get("groups") or {}).items():
    if not isinstance(items, dict):
        continue
    prefix = PREFIX_MAP.get(grp, f"[{grp.capitalize()}]")
    for slug, spec in items.items():
        if not isinstance(spec, dict):
            continue
        rel = spec.get("path") or f"{grp}/{slug}"
        p = pathlib.Path(os.path.expandvars(os.path.expanduser(rel)))
        if not p.is_absolute():
            p = ws_dir / p
        title = format_title(slug, spec)
        uid, obj = make_entry(slug, f"{prefix} {title}", str(p), spec.get("agy_project_id"))
        expected[f"{uid}.json"] = obj

preserve = {"default-cli-project.json"}
errors = []

if mode == "sync":
    proj_dir.mkdir(parents=True, exist_ok=True)

for fname, obj in expected.items():
    target = proj_dir / fname
    exp_uri = next(iter(extract_uris(obj)), "").rstrip("/")
    cur_obj = None
    in_sync = False
    if target.is_file():
        try:
            cur_obj = json.loads(target.read_text(encoding="utf-8"))
        except Exception:
            cur_obj = None
        if isinstance(cur_obj, dict):
            cur_uris = extract_uris(cur_obj)
            if cur_obj.get("id") == obj["id"] and cur_obj.get("name") == obj["name"] and exp_uri in cur_uris:
                in_sync = True
    if mode == "check":
        if not target.is_file():
            errors.append(f"Missing Antigravity project JSON: {target} ({obj['name']})")
        elif not in_sync:
            errors.append(f"Out-of-sync Antigravity project JSON: {target} ({obj['name']})")
    else:
        if in_sync:
            continue
        merged = dict(cur_obj) if isinstance(cur_obj, dict) else {}
        merged["id"] = obj["id"]
        merged["name"] = obj["name"]
        if exp_uri not in extract_uris(merged):
            merged["projectResources"] = obj["projectResources"]
        merged.setdefault("permissionGrants", obj["permissionGrants"])
        merged.setdefault("settings", obj["settings"])
        merged.setdefault("isWorkspaceOnly", obj["isWorkspaceOnly"])
        desired = json.dumps(merged, ensure_ascii=False, indent=2) + "\n"
        fd, tmp = tempfile.mkstemp(prefix=".agy_proj.", suffix=".tmp", dir=str(proj_dir))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(desired)
            os.replace(tmp, target)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise

if proj_dir.is_dir():
    for entry in sorted(proj_dir.glob("*.json")):
        if entry.name in preserve or entry.name in expected:
            continue
        if mode == "check":
            errors.append(f"Orphan Antigravity project JSON outside manifest: {entry}")
        else:
            bak_dir.mkdir(parents=True, exist_ok=True)
            dst = bak_dir / entry.name
            if dst.exists():
                dst = bak_dir / f"{entry.stem}.{int(time.time())}{entry.suffix}"
            shutil.move(str(entry), str(dst))

if errors:
    for e in errors:
        print(f"ERROR: {e}", file=sys.stderr)
    sys.exit(1)
PY
}

if ! sync_antigravity_projects; then
  ERRORS=$((ERRORS + 1))
fi

# 4c. Optional AGY overlay sync (policy, hooks merge, plugins; config.json untouched)
sync_agy_overlay() {
  local agy_src="$OVERLAY_REAL/agy"
  if [[ ! -d "$agy_src" ]]; then
    return 0
  fi

  local agy_src_real
  agy_src_real="$(realpath_safe "$agy_src")"
  if [[ "$OVERLAY_REAL" != "$EMPIRE_CFG_REAL" ]]; then
    sync_symlink "$agy_src_real" "$EMPIRE_CFG/agy"
  fi

  local policy_file="$agy_src_real/policy.json"
  local hooks_src="$agy_src_real/hooks.json"
  local hooks_dst="$HOME/.gemini/config/hooks.json"
  local plugins_src="$agy_src_real/plugins"
  local plugins_dst="$HOME/.gemini/config/plugins"

  if ! python3 - "$policy_file" "$hooks_src" "$hooks_dst" "$ROLE" "$MODE" <<'PY'
import json, os, pathlib, sys, tempfile

policy_path = pathlib.Path(sys.argv[1])
hooks_src = pathlib.Path(sys.argv[2])
hooks_dst = pathlib.Path(sys.argv[3])
role = sys.argv[4]
mode = sys.argv[5]

def load_policy(path):
    if not path.is_file():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:
        print(f"ERROR: invalid JSON in AGY policy {path}: {exc}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(data, dict):
        print(f"ERROR: AGY policy must be a JSON object: {path}", file=sys.stderr)
        sys.exit(1)
    for key in ("hookRoles", "pluginRoles"):
        val = data.get(key)
        if val is None:
            continue
        if not isinstance(val, dict):
            print(f"ERROR: AGY policy '{key}' must be an object in {path}", file=sys.stderr)
            sys.exit(1)
        for name, roles in val.items():
            if not isinstance(roles, list) or not all(isinstance(r, str) for r in roles):
                print(f"ERROR: AGY policy '{key}.{name}' must be a list of strings in {path}", file=sys.stderr)
                sys.exit(1)
    return data

policy = load_policy(policy_path)
hook_roles = policy.get("hookRoles") or {}

if not hooks_src.is_file():
    sys.exit(0)

try:
    overlay_hooks = json.loads(hooks_src.read_text(encoding="utf-8"))
except Exception as exc:
    print(f"ERROR: invalid JSON in overlay hooks file {hooks_src}: {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(overlay_hooks, dict):
    print(f"ERROR: overlay hooks file must be a JSON object: {hooks_src}", file=sys.stderr)
    sys.exit(1)

active = {}
for k, v in overlay_hooks.items():
    allowed = hook_roles.get(k)
    if allowed is not None and role not in allowed:
        continue
    active[k] = v

if not active:
    sys.exit(0)

existing_mode = 0o600
if hooks_dst.exists():
    try:
        existing_mode = hooks_dst.stat().st_mode & 0o777
    except OSError:
        existing_mode = 0o600
    try:
        cur_raw = hooks_dst.read_text(encoding="utf-8")
        cur_data = json.loads(cur_raw)
    except Exception as exc:
        print(f"ERROR: refusing to overwrite corrupted hooks file {hooks_dst}: {exc}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(cur_data, dict):
        print(f"ERROR: refusing to overwrite non-object hooks file {hooks_dst}", file=sys.stderr)
        sys.exit(1)
else:
    if mode == "check":
        print(f"ERROR: missing AGY hooks file: {hooks_dst} (active keys: {', '.join(sorted(active))})", file=sys.stderr)
        sys.exit(1)
    cur_data = {}

drifted = [k for k, v in sorted(active.items()) if k not in cur_data or cur_data[k] != v]
if not drifted:
    sys.exit(0)

if mode == "check":
    print(f"ERROR: AGY hooks out of sync in {hooks_dst}: {', '.join(drifted)}", file=sys.stderr)
    sys.exit(1)

merged = dict(cur_data)
for k, v in active.items():
    merged[k] = v

hooks_dst.parent.mkdir(parents=True, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix=".hooks.", suffix=".tmp", dir=str(hooks_dst.parent))
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(merged, fh, ensure_ascii=False, indent=2)
        fh.write("\n")
    os.chmod(tmp, existing_mode)
    os.replace(tmp, hooks_dst)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
  then
    ERRORS=$((ERRORS + 1))
  fi

  if [[ -d "$plugins_src" ]]; then
    local plugins_src_real
    plugins_src_real="$(realpath_safe "$plugins_src")"
    shopt -s nullglob
    local pdir
    for pdir in "$plugins_src_real"/*; do
      [[ -d "$pdir" && -f "$pdir/plugin.json" ]] || continue
      local pname role_state
      pname="${pdir##*/}"
      role_state="$(python3 - "$policy_file" "$pname" "$ROLE" <<'PY'
import json, pathlib, sys
policy_path, name, role = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
if not policy_path.is_file():
    print("allow")
    sys.exit(0)
try:
    data = json.loads(policy_path.read_text(encoding="utf-8"))
except Exception:
    print("invalid")
    sys.exit(0)
if not isinstance(data, dict):
    print("invalid")
    sys.exit(0)
pr = data.get("pluginRoles")
if pr is None:
    print("allow")
    sys.exit(0)
if not isinstance(pr, dict):
    print("invalid")
    sys.exit(0)
allowed = pr.get(name)
if allowed is None:
    print("allow")
elif isinstance(allowed, list) and all(isinstance(r, str) for r in allowed):
    print("allow" if role in allowed else "deny")
else:
    print("invalid")
PY
)"
      if [[ "$role_state" == "invalid" ]]; then
        continue
      fi

      local dst="$plugins_dst/$pname"
      local pdir_real
      pdir_real="$(realpath_safe "$pdir")"
      local owned_link=0
      if [[ -L "$dst" ]]; then
        local cur cur_real
        cur="$(readlink "$dst")"
        cur_real="$(realpath_safe "$cur")"
        if [[ "$cur" == "$plugins_src_real/"* || "$cur_real" == "$plugins_src_real/"* || "$cur" == "$EMPIRE_CFG/agy/plugins/"* ]]; then
          owned_link=1
        fi
      fi

      if [[ "$role_state" == "deny" ]]; then
        if ((owned_link == 1)); then
          if [[ "$MODE" == "check" ]]; then
            err "Overlay plugin '$pname' symlink present for disallowed role '$ROLE': $dst"
          else
            rm -f -- "$dst"
            echo "INFO: removed role-excluded overlay plugin symlink: $dst (role=$ROLE)"
          fi
        else
          echo "INFO: skipping overlay plugin '$pname' for role '$ROLE'"
        fi
        continue
      fi

      if [[ -L "$dst" && "$owned_link" -eq 0 ]]; then
        err "Refusing to overwrite foreign plugin symlink: $dst -> $(readlink "$dst") (expected overlay -> $pdir_real)"
        continue
      fi
      sync_symlink "$pdir_real" "$dst"
    done
    shopt -u nullglob
  fi
}

sync_agy_overlay
# end 4c AGY overlay sync

# 5. Install/check portable CLI symlinks in ~/.local/bin/
LOCAL_BIN="$HOME/.local/bin"
if [[ "$MODE" == "sync" ]]; then
  mkdir -p -- "$LOCAL_BIN"
fi

link_cli() {
  local src="$1" name="$2"
  if [[ -f "$src" ]]; then
    sync_symlink "$src" "$LOCAL_BIN/$name"
  fi
}

link_cli "$BIN_DIR/fed" "fed"
link_cli "$BIN_DIR/sync-federation.sh" "sync-federation"
link_cli "$BIN_DIR/doctor.sh" "empire-doctor"
link_cli "$BIN_DIR/empire-quota" "empire-quota"

PROD_PLAT=""
if [[ -d "$WORKSPACE_DIR/factories/production-platform/_scripts" ]]; then
  PROD_PLAT="$WORKSPACE_DIR/factories/production-platform"
elif [[ -d "$WORKSPACE_DIR/GoDecor/production/_scripts" ]]; then
  PROD_PLAT="$WORKSPACE_DIR/GoDecor/production"
fi

if [[ -n "$PROD_PLAT" ]]; then
  link_cli "$PROD_PLAT/_scripts/new-production-project.py" "new-production-project"
  link_cli "$PROD_PLAT/_scripts/project-context-sync.py" "project-context-sync"
  link_cli "$PROD_PLAT/_workbench/publish_workbench.py" "publish-workbench"
fi

if ((ERRORS > 0)); then
  echo "FAILED: $ERRORS error(s) detected (role=$ROLE, overlay=$OVERLAY_REAL, workspace=$WORKSPACE_DIR)" >&2
  exit 1
fi

if [[ "$MODE" == "check" ]]; then
  echo "OK: federation in sync (role=$ROLE, skills=$SKILL_COUNT, mcp=$MCP_URL, overlay=$OVERLAY_REAL, workspace=$WORKSPACE_DIR)"
else
  echo "Synced federation (role=$ROLE, skills=$SKILL_COUNT, mcp=$MCP_URL, overlay=$OVERLAY_REAL, workspace=$WORKSPACE_DIR)"
fi
