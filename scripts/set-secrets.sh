#!/usr/bin/env bash
# Store the Heimdall credentials in MiniStack's Secrets Manager. Run ON THE SERVER.
#
#   ./scripts/set-secrets.sh manager   # Central Manager username + password
#   ./scripts/set-secrets.sh vdb       # VDB access + secret key, and the proxy config
#   ./scripts/set-secrets.sh all       # both
#
# Safe to re-run: press Enter at both prompts to keep a value that is already stored.
#
# MiniStack keeps secrets in memory here, so re-run this after MiniStack restarts.
set -euo pipefail
cd "$(dirname "$0")/.."
target=${1:-}
case "$target" in
  manager|vdb|all) ;;
  *) echo "usage: $0 manager|vdb|all" >&2; exit 2 ;;
esac
export AWS_ENDPOINT_URL=${AWS_ENDPOINT_URL:-http://localhost:4566}
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=ap-southeast-1
umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sm() { aws --endpoint-url "$AWS_ENDPOINT_URL" secretsmanager "$@"; }

store() { # <secret-id> <field1> <label1> <field2> <label2>
  local id=$1 exists=0 v1 v2
  sm describe-secret --secret-id "$id" >/dev/null 2>&1 && exists=1
  echo "== $id"
  read -r  -p "$3: " v1
  read -rs -p "$5 (hidden): " v2; echo
  if [ -z "$v1$v2" ] && [ "$exists" = 1 ]; then echo "   unchanged"; return; fi
  if [ -z "$v1" ] || [ -z "$v2" ]; then echo "enter both values (or neither, to keep a stored secret)" >&2; exit 1; fi
  # Passed through a private file so the values never show up in the process list.
  F1=$2 V1=$v1 F2=$4 V2=$v2 python3 -I -c \
    'import json,os; e=os.environ; print(json.dumps({e["F1"]:e["V1"], e["F2"]:e["V2"]}))' >"$tmp/s.json"
  if [ "$exists" = 1 ]; then
    sm put-secret-value --secret-id "$id" --secret-string "file://$tmp/s.json" >/dev/null
  else
    sm create-secret --name "$id" --secret-string "file://$tmp/s.json" >/dev/null
  fi
  echo "   stored"
}

set_manager() {
  store heimdall/manager username "Manager username" password "Manager password"
}

set_vdb() {
  store heimdall/vdb accessKey "VDB access key" secretKey "VDB secret key"
  install_proxy_conf
}

# Replace a proxy config that still holds literal keys, keeping its VDB name.
install_proxy_conf() {
  local conf=config/heimdall-proxy.conf vdb
  vdb=$(sed -n 's/^vdbName=//p' "$conf" 2>/dev/null | tail -n1 || true)
  cp config/heimdall-proxy.conf.example "$tmp/proxy.conf"
  if [ -n "$vdb" ]; then
    VDB=$vdb awk '/^vdbName=/{print "vdbName=" ENVIRON["VDB"]; next} {print}' "$tmp/proxy.conf" >"$tmp/proxy.new"
    mv "$tmp/proxy.new" "$tmp/proxy.conf"
  fi
  cat "$tmp/proxy.conf" >"$conf"
  chmod 644 "$conf"
  echo "installed $conf (vdbName=$(sed -n 's/^vdbName=//p' "$conf"))"
}

case "$target" in
  manager) set_manager ;;
  vdb)     set_vdb ;;
  all)     set_manager; set_vdb ;;
esac
