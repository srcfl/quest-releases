#!/usr/bin/env bash
# Install the Nod <-> Claude Code integration for the current user:
#   - the `nod` skill            -> ~/.claude/skills/nod/
#   - Nod's MCP server in Claude -> `claude mcp add --scope user nod -- nod mcp`
#   - the bridge                 -> ~/.nod/claude-bridge/bin/ + LaunchAgent (127.0.0.1 only)
#   - periodic sync              -> LaunchAgent running `claude -p` every N minutes
#   - a copy of this installer   -> ~/.nod/claude-bridge/installer/ (to change options, uninstall)
#
# Without a checkout: everything comes from the public release repo, over HTTPS, with no
# token, and every file is checked against the published SHA256SUMS before it is used:
#   curl --proto '=https' --tlsv1.2 -fsSL \
#     https://raw.githubusercontent.com/srcfl/quest-releases/main/docs/integrations/claude/install.sh \
#     | bash -s -- [options]
# From a checkout or a full copy of this folder:
#   integrations/claude/install.sh [options]
# Later, from the copy the installer keeps:
#   ~/.nod/claude-bridge/installer/install.sh [options]
#   ~/.nod/claude-bridge/installer/install.sh --uninstall
#
# Options: [--interval MIN] [--port N] [--no-sync]
#          [--read-tools "mcp__mail__search ..."] [--write-tools "mcp__mail__send ..."]
#
# --read-tools: your own mail/calendar tools Claude may use on every run (read only).
# --write-tools: tools that change something outside Nod; used ONLY for approve and
#   mark_read/mark_unread requests. Find tool names with `claude mcp list` and `/mcp`.
# No secret is written anywhere: the bridge reads the webhook secret from the Keychain.
set -euo pipefail

# Where this file is published. Its sibling files and SHA256SUMS sit next to it.
INSTALL_URL="https://raw.githubusercontent.com/srcfl/quest-releases/main/docs/integrations/claude/install.sh"

# The files an install needs, relative to this folder (scripts/publish-docs.sh mirrors them
# and writes their checksums; crates/agentlink/tests/docs_examples.rs checks the list).
# install: files begin
NEEDED="install.sh
skill/nod/SKILL.md
bridge/nod_claude_bridge.py
launchd/dev.wachtelhund.nod.claude-bridge.plist
launchd/dev.wachtelhund.nod.claude-sync.plist"
# install: files end

labels="dev.wachtelhund.nod.claude-bridge dev.wachtelhund.nod.claude-sync"
src=""  # the folder the files are installed from
tmp=""  # download directory, removed on exit

die() {
  echo "install.sh: $*" >&2
  exit 1
}

usage() {
  cat <<'USAGE'
install.sh [--interval MIN] [--port N] [--no-sync]
           [--read-tools "mcp__mail__search ..."] [--write-tools "mcp__mail__send ..."]
install.sh --uninstall
USAGE
}

# One file from the publish location. HTTPS only, no redirects, no token.
get() { # proto, url, output
  curl --proto "$1" --tlsv1.2 --fail --silent --show-error --retry 2 \
    --connect-timeout 15 --max-time 120 --max-filesize 4000000 \
    -o "$3" "$2" </dev/null \
    || die "could not download $2 (nothing was installed or changed)"
}

# Fetch the needed files next to SHA256SUMS into a temp folder and check every one.
download() {
  local base="${INSTALL_URL%/*}" proto="=https" f want got
  if [ -n "${NOD_INSTALL_BASE_URL:-}" ]; then
    # For the installer's own test only: a stub on this Mac. Anything else is refused.
    if [[ "$NOD_INSTALL_BASE_URL" =~ ^http://127\.0\.0\.1:[0-9]+(/[A-Za-z0-9._/-]*)?$ ]]; then
      base="${NOD_INSTALL_BASE_URL%/}"
      proto="=http"
    else
      die "NOD_INSTALL_BASE_URL may only be http://127.0.0.1:<port>[/path] (used by tests)"
    fi
  fi
  command -v curl >/dev/null 2>&1 || die "curl not found"
  command -v shasum >/dev/null 2>&1 || die "shasum not found"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/nod-claude-install.XXXXXX")"
  trap 'rm -rf "$tmp"' EXIT
  echo "Downloading the integration files from $base"
  get "$proto" "$base/SHA256SUMS" "$tmp/SHA256SUMS"
  for f in $NEEDED; do
    mkdir -p "$tmp/$(dirname "$f")"
    get "$proto" "$base/$f" "$tmp/$f"
    want="$(awk -v p="$f" '$2 == p { print $1 }' "$tmp/SHA256SUMS")"
    got="$(shasum -a 256 "$tmp/$f" | awk '{ print $1 }')"
    [ -n "$want" ] || die "SHA256SUMS lists no checksum for $f (nothing was installed or changed)"
    [ "$want" = "$got" ] || die "checksum mismatch for $f: the published files may be changing right now; try again in a few minutes (nothing was installed or changed)"
  done
  src="$tmp"
}

# Use the files next to this script when they are all there; otherwise download them.
locate_source() {
  local self="${BASH_SOURCE[0]:-}" dir="" f
  if [ -n "$self" ] && [ -f "$self" ]; then
    dir="$(cd "$(dirname "$self")" && pwd)"
    for f in $NEEDED; do
      [ -f "$dir/$f" ] || { dir=""; break; }
    done
  fi
  if [ -n "$dir" ]; then
    src="$dir"
  else
    download
  fi
}

render() { # template, output
  "$python_bin" -I - "$1" "$2" <<'PY'
import os, re, sys
from xml.sax.saxutils import escape
src, dst = sys.argv[1], sys.argv[2]
text = open(src).read()
for k, v in os.environ.items():
    if k.startswith("NODI_"):
        text = text.replace("@%s@" % k[5:], escape(v))
left = re.findall(r"@[A-Z_]+@", text.split("-->", 1)[1])
assert not left, "unfilled placeholders: %s" % left
fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
os.write(fd, text.encode())
os.close(fd)
PY
}

main() {
  local interval_min=30 port=47110 sync=1 uninstall=0 render_only="" l f
  local read_tools="${NOD_BRIDGE_READ_TOOLS:-}" write_tools="${NOD_BRIDGE_WRITE_TOOLS:-}"
  while [ $# -gt 0 ]; do
    case "$1" in
      --interval) interval_min="${2:-}"; shift 2 ;;
      --port) port="${2:-}"; shift 2 ;;
      --no-sync) sync=0; shift ;;
      --read-tools) read_tools="${2:-}"; shift 2 ;;
      --write-tools) write_tools="${2:-}"; shift 2 ;;
      --uninstall) uninstall=1; shift ;;
      --render-only) render_only="${2:-}"; shift 2 ;;  # write the plists to a dir; change nothing
      -h|--help) usage; exit 0 ;;
      *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
  done

  [ -n "${HOME:-}" ] || die "HOME is not set"
  local agents="$HOME/Library/LaunchAgents"
  local state="$HOME/.nod/claude-bridge"
  local keep="$state/installer"
  local domain
  domain="gui/$(id -u)"
  local claude_bin="${CLAUDE_BIN:-$(command -v claude || true)}"

  if [ $uninstall -eq 1 ]; then
    for l in $labels; do launchctl bootout "$domain/$l" >/dev/null 2>&1 </dev/null || true; done
    for l in $labels; do rm -f "$agents/$l.plist"; done
    rm -f "$HOME/.claude/skills/nod/SKILL.md"
    rmdir "$HOME/.claude/skills/nod" 2>/dev/null || true
    # The MCP server is removed only when this installer added it.
    local mcp="left in place"
    if [ -f "$keep/.mcp-added" ] && [ -n "$claude_bin" ] \
      && "$claude_bin" mcp remove --scope user nod >/dev/null 2>&1 </dev/null; then
      mcp="removed"
    fi
    rm -rf "$state/bin" "$keep"
    echo "Removed the LaunchAgents, the nod skill, the bridge and the installer copy."
    if [ "$mcp" = "removed" ]; then
      echo "Removed the 'nod' MCP server from Claude Code."
    else
      echo "The 'nod' MCP server was left in place (claude mcp remove --scope user nod)."
    fi
    echo "Left in place: the request queue in ~/.nod/claude-bridge and the logs in"
    echo "~/Library/Logs/nod-claude-*.log."
    exit 0
  fi

  local nod_bin="${NOD_BIN:-$(command -v nod || true)}"
  for f in /Applications/Nod.app "$HOME/Applications/Nod.app"; do
    if [ -z "$nod_bin" ] && [ -x "$f/Contents/MacOS/nod" ]; then
      nod_bin="$f/Contents/MacOS/nod"
    fi
  done
  python_bin="$(command -v python3 || true)"
  [ -n "$claude_bin" ] || die "claude not found: install Claude Code first (or set CLAUDE_BIN)"
  [ -n "$nod_bin" ] || die "nod not found: install Quest! first and open it once (or set NOD_BIN)"
  [ -n "$python_bin" ] || die "python3 not found (xcode-select --install)"
  case "$interval_min" in '' | *[!0-9]*) echo "--interval takes minutes" >&2; exit 2 ;; esac
  [ "$interval_min" -ge 5 ] || { echo "--interval must be at least 5 minutes" >&2; exit 2; }
  case "$port" in '' | *[!0-9]*) echo "--port takes a port number" >&2; exit 2 ;; esac

  locate_source

  export NODI_PYTHON="$python_bin"
  export NODI_BRIDGE="$state/bin/nod_claude_bridge.py"
  export NODI_PATH="$(dirname "$claude_bin"):$(dirname "$nod_bin"):/usr/bin:/bin:/usr/sbin:/sbin"
  export NODI_CLAUDE_BIN="$claude_bin" NODI_NOD_BIN="$nod_bin" NODI_PORT="$port"
  export NODI_READ_TOOLS="$read_tools" NODI_WRITE_TOOLS="$write_tools"
  export NODI_LOG_DIR="$HOME/Library/Logs" NODI_INTERVAL="$((interval_min * 60))"

  if [ -n "$render_only" ]; then
    for l in $labels; do render "$src/launchd/$l.plist" "$render_only/$l.plist"; done
    exit 0
  fi

  for l in $labels; do launchctl bootout "$domain/$l" >/dev/null 2>&1 </dev/null || true; done

  # Skill, bridge and installer: stable copies outside the checkout or download folder.
  mkdir -p "$HOME/.claude/skills/nod"
  cp "$src/skill/nod/SKILL.md" "$HOME/.claude/skills/nod/SKILL.md"
  install -d -m 700 "$HOME/.nod" "$state" "$state/bin" "$keep"
  install -m 700 "$src/bridge/nod_claude_bridge.py" "$state/bin/"
  if ! [ "$src" -ef "$keep" ]; then
    for f in $NEEDED; do
      install -d -m 700 "$keep/$(dirname "$f")"
      install -m 600 "$src/$f" "$keep/$f"
    done
    chmod 700 "$keep/install.sh"
  fi
  mkdir -p "$HOME/Library/Logs" "$agents"

  # Nod's MCP server for Claude (typed ingest tools; no Bash needed).
  if ! "$claude_bin" mcp get nod >/dev/null 2>&1 </dev/null; then
    "$claude_bin" mcp add --scope user nod -- "$nod_bin" mcp </dev/null
    : >"$keep/.mcp-added"  # so --uninstall removes it again
  fi

  render "$src/launchd/dev.wachtelhund.nod.claude-bridge.plist" \
    "$agents/dev.wachtelhund.nod.claude-bridge.plist"
  launchctl bootstrap "$domain" "$agents/dev.wachtelhund.nod.claude-bridge.plist" </dev/null
  if [ $sync -eq 1 ]; then
    render "$src/launchd/dev.wachtelhund.nod.claude-sync.plist" \
      "$agents/dev.wachtelhund.nod.claude-sync.plist"
    launchctl bootstrap "$domain" "$agents/dev.wachtelhund.nod.claude-sync.plist" </dev/null
  else
    rm -f "$agents/dev.wachtelhund.nod.claude-sync.plist"
  fi

  echo "Installed. Bridge: http://127.0.0.1:$port/nod  Logs: ~/Library/Logs/nod-claude-*.log"
  echo "Next: pair with a connection link (nod agent pair --url http://127.0.0.1:$port/nod), or"
  echo "in Quest! open Settings > Agent: name 'Claude', the URL above, auth HMAC,"
  echo "'Generate HMAC secret', then Test connection."
  echo "Change options or uninstall later: ~/.nod/claude-bridge/installer/install.sh [--uninstall]"
}

# Everything above only defines; nothing runs until the whole script has been read.
main "$@"
