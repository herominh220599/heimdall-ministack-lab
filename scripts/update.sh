#!/usr/bin/env bash
# Redeploy the lab after a code / image / config change.
# Run this ON THE SERVER from anywhere; it cd's to the repo root itself.
# Idempotent and safe to re-run. Does NOT run terraform (infra) - see the note at the end.
set -euo pipefail
cd "$(dirname "$0")/.."

export AWS_ENDPOINT_URL=${AWS_ENDPOINT_URL:-http://localhost:4566}
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=ap-southeast-1
ASG=${ASG_NAME:-hd-proxy-asg}

# Seed git-ignored runtime files from their tracked templates on a fresh checkout.
# (On a real deploy you then paste the VDB keys into config/heimdall-proxy.conf.)
[ -f config/heimdall-proxy.conf ] || cp config/heimdall-proxy.conf.example config/heimdall-proxy.conf
[ -f nlb/haproxy.cfg ]            || cp nlb/haproxy.cfg.example nlb/haproxy.cfg

echo "==> 1/4 Heimdall base image"
if ! docker image inspect heimdall:current >/dev/null 2>&1; then
  if [ -f images/heimdall-base.Dockerfile ]; then
    docker build -t heimdall:current -f images/heimdall-base.Dockerfile images/
  else
    echo "heimdall:current is missing and images/heimdall-base.Dockerfile was not found." >&2
    echo "Fetch it once: wget https://s3.amazonaws.com/s3.heimdalldata.com/Dockerfile -O images/heimdall-base.Dockerfile" >&2
    exit 1
  fi
else
  echo "    heimdall:current present - skipping (delete it to force a rebuild)"
fi

# Persisted Manager config: on first use, copy it out of the existing container (keeps
# what you set up in the UI) or, on a fresh install, out of the base image.
if [ ! -f manager-data/config/heimdall.conf ]; then
  echo "    seeding manager-data/config"
  mkdir -p manager-data
  seed=$(mktemp -d manager-data/seed.XXXXXX)
  if docker container inspect heimdall-manager >/dev/null 2>&1; then
    docker cp heimdall-manager:/opt/heimdall/config "$seed/config"
  else
    cid=$(docker create heimdall:current)
    docker cp "$cid:/opt/heimdall/config" "$seed/config"
    docker rm "$cid" >/dev/null
  fi
  [ ! -d manager-data/config ] || rmdir manager-data/config   # refuses to remove a non-empty folder
  mv "$seed/config" manager-data/config
  rmdir "$seed"
fi

echo "==> 2/4 Compose services (ministack, heimdall-manager, nlb, asg-controller)"
docker compose up -d --build
# A changed config/heimdall-manager.conf is a mounted file; compose won't notice it.
# To make the Manager re-read it: docker compose up -d --force-recreate heimdall-manager
# MiniStack needs a few seconds before its API answers; the AMI step depends on it.
for _ in $(seq 30); do
  aws --endpoint-url "$AWS_ENDPOINT_URL" ec2 describe-images --owners self >/dev/null 2>&1 && break
  sleep 2
done

echo "==> 3/4 Proxy image + AMI"
ami=$(./scripts/register-ami.sh)        # rebuilds heimdall-proxy:ministack; AMI registration is idempotent
echo "    AMI: $ami"

echo "==> 4/4 Recycle running proxies onto the new image/config"
running=$(aws --endpoint-url "$AWS_ENDPOINT_URL" --output text ec2 describe-instances \
  --filters "Name=tag:hd:asg,Values=$ASG" Name=instance-state-name,Values=running \
  --query 'length(Reservations[].Instances[])' 2>/dev/null || echo 0)
if [ "${running:-0}" -gt 0 ]; then
  ./scripts/rolling-recycle.sh "$ASG"
else
  echo "    no running proxies (desired=0?) - nothing to recycle"
fi

echo
echo "Done. Infra (terraform/) is NOT applied by this script."
echo "If you changed anything under terraform/, run:  cd terraform && terraform apply"
