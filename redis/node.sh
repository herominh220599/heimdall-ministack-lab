#!/bin/sh
# Start one Redis data node. A node that comes back after a failover asks the
# Sentinels who the master is, so it rejoins as a replica. redis-1 is the first master.
set -eu
me=$1
. /scripts/find-master.sh
master=$(find_master)
# After a full restart the Sentinels remember the master; give them time to answer
# before falling back to redis-1. /data/initialized is absent only on first boot.
tries=0
while [ -z "$master" ] && [ -f /data/initialized ] && [ "$tries" -lt 10 ]; do
  sleep 2; tries=$((tries + 1)); master=$(find_master)
done
master=${master:-redis-1}
touch /data/initialized
set -- --requirepass "$REDIS_PASSWORD" --masterauth "$REDIS_PASSWORD" \
       --replica-announce-ip "$me" --maxmemory 256mb --maxmemory-policy allkeys-lru \
       --dir /data --appendonly yes --appendfsync everysec
[ "$master" = "$me" ] || set -- "$@" --replicaof "$master" 6379
exec redis-server "$@"
