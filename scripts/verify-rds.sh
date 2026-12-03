#!/usr/bin/env bash
# Prove the 3 Aurora nodes are 1 primary + 2 physical hot standbys (valid R/W-split targets,
# unlike logical-decoding clients that also show up in pg_stat_replication).
set -euo pipefail
: "${AWS_ENDPOINT_URL:=http://localhost:4566}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=ap-southeast-1
CLUSTER=${CLUSTER:-hd-pg}
PGUSER=${PGUSER:-hdadmin}
PGDATABASE=${PGDATABASE:-appdb}
: "${PGPASSWORD:?export PGPASSWORD=<pg_master_password>}"

psql_net() { docker run --rm -i --network hdlab -e PGPASSWORD postgres:16-alpine \
               psql -h "$1" -U "$PGUSER" -d "$PGDATABASE" -X -A -t -c "$2"; }

echo "== instances =="
aws --endpoint-url "$AWS_ENDPOINT_URL" rds describe-db-instances \
  --query "DBInstances[?DBClusterIdentifier=='$CLUSTER'].[DBInstanceIdentifier,Endpoint.Address,Endpoint.Port,DBInstanceStatus]" \
  --output text | while read -r id host port status; do
    role=$(psql_net "$host" "select case when pg_is_in_recovery() then 'standby' else 'primary' end" </dev/null)
    printf '%-10s %-55s %s %-10s %s\n' "$id" "$host" "$port" "$status" "$role"
  done

writer=$(aws --endpoint-url "$AWS_ENDPOINT_URL" rds describe-db-clusters --db-cluster-identifier "$CLUSTER" \
           --query 'DBClusters[0].Endpoint' --output text)
echo "== pg_stat_replication on writer ($writer) =="
psql_net "$writer" "select application_name, client_addr, state, sync_state, replay_lag from pg_stat_replication"
