#!/bin/sh
# Start one Redis data node. A node that comes back after a failover asks the
# Sentinels who the master is, so it rejoins as a replica. redis-1 is the first master.
set -eu
me=$1
. /scripts/find-master.sh
master=$(find_master)
master=${master:-redis-1}
set -- --requirepass "$REDIS_PASSWORD" --masterauth "$REDIS_PASSWORD" \
       --replica-announce-ip "$me" --maxmemory 256mb --maxmemory-policy allkeys-lru \
       --save "" --appendonly no
[ "$master" = "$me" ] || set -- "$@" --replicaof "$master" 6379
exec redis-server "$@"
