#!/bin/sh
# Start one Sentinel. It rewrites its own config, so the file is created only once.
set -eu
me=$1
conf=/data/sentinel.conf
if [ ! -f "$conf" ]; then
  . /scripts/find-master.sh
  master=$(find_master)
  cat > "$conf" <<CONF
port 26379
sentinel resolve-hostnames yes
sentinel announce-hostnames yes
sentinel announce-ip $me
sentinel monitor hdcache ${master:-redis-1} 6379 2
sentinel auth-pass hdcache $REDIS_PASSWORD
sentinel down-after-milliseconds hdcache 5000
sentinel failover-timeout hdcache 30000
sentinel parallel-syncs hdcache 1
CONF
fi
exec redis-sentinel "$conf"
