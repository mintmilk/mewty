#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SETTINGS_FILE="${HOME}/.claude/settings.json"
HOOK_BIN=""
DRY_RUN=0
UNINSTALL=0

usage() {
  cat <<'EOF'
Usage: scripts/install-hooks.sh [options]

Idempotently installs (or removes) Mewty hook entries in Claude Code's settings.json
so Claude Code pushes real-time running / waiting_input / idle / subagent events
to Mewty's local Unix socket ($MEWTY_SOCKET).

Options:
  --hook-bin <path>   Path to the mewty-hook executable (auto-detected if omitted)
  --settings <path>   Claude settings.json path (default: ~/.claude/settings.json)
  --dry-run           Print the resulting hooks config without modifying files
  --uninstall         Remove Mewty hook entries from settings.json
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hook-bin)
      HOOK_BIN="${2:?missing value for --hook-bin}"
      shift 2
      ;;
    --settings)
      SETTINGS_FILE="${2:?missing value for --settings}"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --uninstall)
      UNINSTALL=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$UNINSTALL" -eq 0 && -z "$HOOK_BIN" ]]; then
  for candidate in \
    "$ROOT_DIR/build/Mewty.app/Contents/Helpers/mewty-hook" \
    "$ROOT_DIR/.build/release/mewty-hook" \
    "$ROOT_DIR/.build/debug/mewty-hook" \
    "/Applications/Mewty.app/Contents/Helpers/mewty-hook" \
    "$(command -v mewty-hook 2>/dev/null || true)"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      HOOK_BIN="$candidate"
      break
    fi
  done

  if [[ -z "$HOOK_BIN" ]]; then
    echo "error: could not locate mewty-hook binary. Build first with ./scripts/bundle-app.sh or pass --hook-bin." >&2
    exit 1
  fi
fi

python3 - "$SETTINGS_FILE" "$HOOK_BIN" "$DRY_RUN" "$UNINSTALL" <<'PY'
import json
import os
import shlex
import sys
import tempfile

settings_path, hook_bin, dry_run_raw, uninstall_raw = sys.argv[1:5]
dry_run = dry_run_raw == "1"
uninstall = uninstall_raw == "1"

claude_events = [
    "SessionStart",
    "UserPromptSubmit",
    "PreToolUse",
    "PostToolUse",
    "PostToolUseFailure",
    "PermissionRequest",
    "Elicitation",
    "Notification",
    "Stop",
    "SubagentStart",
    "SubagentStop",
    "SessionEnd",
]

if os.path.exists(settings_path):
    with open(settings_path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise SystemExit(f"error: {settings_path} does not contain a JSON object")
else:
    data = {}

hooks = data.get("hooks")
if hooks is None:
    hooks = {}
if not isinstance(hooks, dict):
    raise SystemExit(f"error: 'hooks' in {settings_path} is not a JSON object")

def is_mewty_command(cmd) -> bool:
    if not isinstance(cmd, str) or not cmd.strip():
        return False
    try:
        tokens = shlex.split(cmd)
    except ValueError:
        tokens = cmd.strip().split()
    return any(os.path.basename(tok) == "mewty-hook" for tok in tokens)

def prune_mewty_entries(entries):
    cleaned = []
    for entry in entries:
        if not isinstance(entry, dict):
            cleaned.append(entry)
            continue
        subhooks = entry.get("hooks")
        if not isinstance(subhooks, list):
            cleaned.append(entry)
            continue
        kept = [h for h in subhooks if not (isinstance(h, dict) and is_mewty_command(h.get("command", "")))]
        if kept:
            new_entry = dict(entry)
            new_entry["hooks"] = kept
            cleaned.append(new_entry)
    return cleaned

def quote_hook_binary(path: str) -> str:
    safe_chars = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-+@")
    if path and all(ch in safe_chars for ch in path):
        return path
    escaped = (
        path.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("$", "\\$")
        .replace("`", "\\`")
    )
    return f'"{escaped}"'

if uninstall:
    for event_name in list(hooks.keys()):
        existing = hooks.get(event_name)
        if not isinstance(existing, list):
            continue
        updated = prune_mewty_entries(existing)
        if updated:
            hooks[event_name] = updated
        else:
            del hooks[event_name]
else:
    quoted_bin = quote_hook_binary(hook_bin)
    hook_command = f"{quoted_bin} --agent claude"
    for event_name in claude_events:
        existing = hooks.get(event_name, [])
        if not isinstance(existing, list):
            existing = []
        updated = prune_mewty_entries(existing)
        updated.append({
            "hooks": [
                {
                    "type": "command",
                    "command": hook_command,
                }
            ]
        })
        hooks[event_name] = updated

if hooks:
    data["hooks"] = hooks
elif "hooks" in data:
    del data["hooks"]

rendered = json.dumps(data, indent=2, sort_keys=True, ensure_ascii=False) + "\n"
if dry_run:
    sys.stdout.write(rendered)
else:
    parent_dir = os.path.dirname(os.path.abspath(settings_path))
    os.makedirs(parent_dir, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".settings.", suffix=".tmp", dir=parent_dir)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(rendered)
        os.replace(tmp_path, settings_path)
    except Exception:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
        raise
    action = "Removed Mewty hooks from" if uninstall else f"Installed Mewty hooks ({hook_bin}) into"
    print(f"==> {action} {settings_path}")
PY
