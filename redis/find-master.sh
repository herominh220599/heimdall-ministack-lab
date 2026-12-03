# Sourced helper: print the current master according to the Sentinels, or nothing.
find_master() {
  for s in sentinel-1 sentinel-2 sentinel-3; do
    m=$(timeout 2 redis-cli -h "$s" -p 26379 sentinel get-master-addr-by-name hdcache 2>/dev/null | head -n1)
    case "$m" in redis-[123]) echo "$m"; return 0 ;; esac
  done
}
