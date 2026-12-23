#!/usr/bin/env bash
# Streams Server-Sent Events from the running OpenCode service forever.
#
# Re-reads OpenCode's state file on every reconnect so a restarted service
# (new port or password) is picked up without touching the panel. Bridge lines
# tell the panel when the stream drops:
#
#   event: bridge
#   data: {"type":"bridge.disconnected"}
#
# The real stream starts with OpenCode's own {"type":"server.connected"}.

set -uo pipefail

state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/opencode"
service_file="$state_dir/service.json"

child=""
cleanup() {
  if [[ -n $child ]]; then
    kill "$child" 2>/dev/null
    wait "$child" 2>/dev/null
  fi
  exit 0
}
trap cleanup TERM INT

while :; do
  url=$(jq -r '.url // empty' "$service_file" 2>/dev/null)
  password=$(jq -r '.password // empty' "$service_file" 2>/dev/null)
  if [[ -n $url && -n $password ]]; then
    echo 'event: bridge'
    echo 'data: {"type":"bridge.connecting"}'
    echo
    curl -sN --connect-timeout 3 -u "opencode:$password" -H 'accept: text/event-stream' \
      "$url/api/event" 2>/dev/null &
    child=$!
    wait "$child"
    rc=$?
    child=""
    # A rejected password or an old service URL returns at once; do not spin.
    (( rc == 0 )) && sleep 0.5
  fi
  echo 'event: bridge'
  echo 'data: {"type":"bridge.disconnected"}'
  echo
  sleep 1
done
