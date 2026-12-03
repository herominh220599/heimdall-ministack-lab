#!/usr/bin/env bash
# Connect through the NLB stand-in and show which proxy/DB node answered.
# With R/W split on, SELECTs should land on standbys (in_recovery = t).
set -euo pipefail
# Runs psql on the hdlab network against the NLB stand-in (from the Mac itself: psql -h localhost -p 6432).
HOST=${HOST:-hd-nlb} PORT=${PORT:-5432}
PGUSER=${PGUSER:-hdadmin} PGDATABASE=${PGDATABASE:-appdb}
: "${PGPASSWORD:?export PGPASSWORD=<pg_master_password>}"
N=${N:-10}
for i in $(seq 1 "$N"); do
  docker run --rm -e PGPASSWORD --network hdlab postgres:16-alpine \
    psql -h "$HOST" -p "$PORT" -U "$PGUSER" -d "$PGDATABASE" -X -A -t -F ' | ' \
    -c "select $i as n, inet_server_addr() as db_node, pg_is_in_recovery() as in_recovery" \
    2>&1 || true
done
