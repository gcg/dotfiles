#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MODE="${1:-auto}"
RELOAD_TMUX=false
RELOAD_REX=false

case "${2:-}" in
  --reload-tmux) RELOAD_TMUX=true ;;
  --reload-rex)  RELOAD_REX=true ;;
esac

# Hammerspoon runs us with a bare PATH
export PATH="/opt/homebrew/bin:$PATH"
REX="$(command -v rex || echo "$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex")"

if [[ "$MODE" == "auto" ]]; then
  if [[ "$(defaults read -g AppleInterfaceStyle 2>/dev/null || true)" == "Dark" ]]; then
    MODE="dark"
  else
    MODE="light"
  fi
fi

TARGET="$SCRIPT_DIR/theme-${MODE}.yml"
if [[ ! -f "$TARGET" ]]; then
  exit 1
fi

mkdir -p "$HOME/.cache"
ln -sfn "$TARGET" "$HOME/.cache/gh-dash-theme.yml"

pane_has_gh_dash() {
  local pid="$1"
  local children c
  children="$(pgrep -P "$pid" 2>/dev/null)" || return 1
  for c in $children; do
    if ps -p "$c" -o args= 2>/dev/null | grep -q 'gh-dash'; then
      return 0
    fi
    if pgrep -P "$c" -f 'gh-dash' >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

if [[ "$RELOAD_TMUX" == true ]] && command -v tmux >/dev/null 2>&1; then
  while read -r pane_id pane_pid; do
    [[ -z "$pane_id" || -z "$pane_pid" ]] && continue
    if pane_has_gh_dash "$pane_pid"; then
      tmux send-keys -t "$pane_id" C-c
      (
        sleep 0.4
        tmux send-keys -t "$pane_id" 'gh dash' Enter
      ) &
    fi
  done < <(tmux list-panes -a -F '#{pane_id} #{pane_pid}' 2>/dev/null || true)
fi

if [[ "$RELOAD_REX" == true && -x "$REX" ]]; then
  rex() { "$REX" --autostart=false "$@"; }
  while read -r block; do
    [[ -z "$block" ]] && continue
    pid="$(rex block call -s "$block" -b "$block" process 2>/dev/null | jq -r '.foreground.pid // empty')" || continue
    [[ -z "$pid" ]] && continue
    # foreground is `gh dash` itself, or the gh-dash binary under it
    if ps -p "$pid" -o args= 2>/dev/null | grep -qE 'gh[ -]dash' || pgrep -P "$pid" -f 'gh-dash' >/dev/null 2>&1; then
      rex send-key -s "$block" -b "$block" ctrl+c
      (
        sleep 0.4
        rex send -s "$block" -b "$block" 'gh dash' && rex send-key -s "$block" -b "$block" enter
      ) &
    fi
  done < <(rex block ls -A -q --short=false 2>/dev/null || true)
fi
