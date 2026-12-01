#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-auto}"
CONFIG="$HOME/.config/btop/btop.conf"

if [[ "$MODE" == "auto" ]]; then
  if [[ "$(defaults read -g AppleInterfaceStyle 2>/dev/null || true)" == "Dark" ]]; then
    MODE="dark"
  else
    MODE="light"
  fi
fi

case "$MODE" in
  dark)  THEME="kanagawa-dragon" ;;
  light) THEME="kanagawa-lotus" ;;
  *)     exit 1 ;;
esac

if [[ -f "$CONFIG" ]]; then
  if grep -q '^color_theme = ' "$CONFIG"; then
    sed -i '' "s/^color_theme = .*/color_theme = \"$THEME\"/" "$CONFIG"
  else
    printf '\ncolor_theme = "%s"\n' "$THEME" >> "$CONFIG"
  fi
fi

pkill -USR2 -x btop 2>/dev/null || true
