#!/usr/bin/env bash
# Installs the OpenCode Chat plugin into Omarchy's user plugin folder and
# enables it.
#
#   ./install.sh          install + enable the plugin
#   ./install.sh --bind   also add the SUPER + ALT + O binding to
#                         ~/.config/hypr/bindings.lua and reload Hyprland
#
# This folder is the source of truth. The plugin runs from a copy in
# ~/.config/omarchy/plugins/dorian.opencode-chat; the running shell caches
# compiled QML, so after updating the copy run `omarchy-restart-shell` to load
# the new code.

set -euo pipefail

src=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
dest="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/plugins/dorian.opencode-chat"
bind="${1:-}"

omarchy plugin validate "$src"

mkdir -p "$dest/i18n" "$dest/scripts"
install -m 644 "$src/manifest.json" "$dest/manifest.json"
install -m 644 "$src/Panel.qml" "$dest/Panel.qml"
install -m 644 "$src/ChatApi.js" "$dest/ChatApi.js"
install -m 644 "$src/ActionButton.qml" "$dest/ActionButton.qml"
install -m 644 "$src/i18n/"*.json "$dest/i18n/"
install -m 755 "$src/scripts/"*.sh "$dest/scripts/"

if omarchy-shell shell listPlugins 2>/dev/null | jq -e '.[] | select(.id == "dorian.opencode-chat" and .enabled == true)' >/dev/null; then
  echo "Installed to $dest (already enabled)."
else
  omarchy plugin enable dorian.opencode-chat
  echo "Installed to $dest and enabled."
fi

if [[ $bind == "--bind" ]]; then
  bindings="${XDG_CONFIG_HOME:-$HOME/.config}/hypr/bindings.lua"
  if [[ -f $bindings ]] && grep -q 'panel = "dorian.opencode-chat"' "$bindings"; then
    echo "SUPER + ALT + O is already bound in $bindings."
  else
    mkdir -p "$(dirname "$bindings")"
    printf '\n-- OpenCode chat overlay.\no.bind("SUPER + ALT + O", "OpenCode chat", { panel = "dorian.opencode-chat" })\n' >> "$bindings"
    echo "Added SUPER + ALT + O to $bindings."
    hyprctl reload >/dev/null 2>&1 || true
  fi
fi

if ! grep -qs 'panel = "dorian.opencode-chat"' "${XDG_CONFIG_HOME:-$HOME/.config}/hypr/bindings.lua"; then
  cat <<'EOF'

One more step: add the hotkey to ~/.config/hypr/bindings.lua (or rerun this
script with --bind):

  o.bind("SUPER + ALT + O", "OpenCode chat", { panel = "dorian.opencode-chat" })

Then reload Hyprland (hyprctl reload) and press SUPER + ALT + O.
EOF
else
  echo "Hotkey ready: SUPER + ALT + O (bound in ~/.config/hypr/bindings.lua)."
fi
