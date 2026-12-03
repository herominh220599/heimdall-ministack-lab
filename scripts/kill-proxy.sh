#!/usr/bin/env bash
# Chaos: kill one proxy's JVM (container) without telling AWS, like a proxy that
# crashes or wedges. The controller should fail its health check, terminate it,
# launch a replacement, and swap the NLB target.
set -euo pipefail
target=${1:-$(docker ps --filter "label=ministack=ec2" --format '{{.Names}}' | head -n1)}
[ -n "$target" ] || { echo "no proxy containers running" >&2; exit 1; }
echo "stopping $target - watch: docker logs -f hd-asg-controller"
docker stop -t 1 "$target" >/dev/null
