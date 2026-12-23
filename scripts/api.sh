#!/usr/bin/env bash
# Calls the running OpenCode background service.
#
#   api.sh METHOD PATH < body.json
#
# The service URL and password are read fresh from OpenCode's state file on
# every call, so a restarted service (new port or password) just works. The
# password never appears in the process arguments. For methods that carry a
# body, the request body is read from stdin.
#
# Output is the response body followed by "\n__STATUS__<http code>"; when the
# service cannot be reached the status is 000.

set -uo pipefail

state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/opencode"
service_file="$state_dir/service.json"

unreachable() {
  printf '\n__STATUS__000'
  exit 0
}

[[ -r $service_file ]] || unreachable
url=$(jq -r '.url // empty' "$service_file" 2>/dev/null)
password=$(jq -r '.password // empty' "$service_file" 2>/dev/null)
[[ -n $url && -n $password ]] || unreachable

method=${1:-GET}
path=${2:-/api/info}

args=(-sS --max-time 120 -u "opencode:$password" -X "$method" -H 'accept: application/json')

case "$method" in
  POST|PUT|PATCH)
    args+=(-H 'content-type: application/json' --data-binary @-)
    ;;
esac

curl "${args[@]}" -w '\n__STATUS__%{http_code}' "$url$path" 2>/dev/null
status=$?
if (( status != 0 )); then
  printf '\n__STATUS__000'
fi
