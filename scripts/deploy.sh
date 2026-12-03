#!/usr/bin/env bash
# Sync this repo to the remote host and redeploy - replaces copying a zip by hand.
# Run from your LAPTOP, from anywhere in the repo:
#
#   REMOTE=user@your-server ./scripts/deploy.sh
#
# Needs ssh + rsync (both standard). Only changed files are sent.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${REMOTE:?set REMOTE=user@server}"
DEST=${DEST:-heimdall-ministack-lab}        # path on the server, relative to the login home

# --delete keeps the server tree identical to yours, EXCEPT the excludes below,
# which are server-side secrets/state that must never be overwritten or removed:
rsync -az --delete \
  --exclude '.git/' \
  --exclude 'terraform/.terraform/' \
  --exclude 'terraform/terraform.tfstate*' \
  --exclude 'terraform/terraform.tfvars' \
  --exclude 'config/heimdall-proxy.conf' \
  --exclude 'nlb/haproxy.cfg' \
  --exclude '.env' \
  --exclude 'manager-data/' \
  ./ "$REMOTE:$DEST/"

# Rebuild images, redeploy services, recycle proxies - all on the server.
ssh "$REMOTE" "cd $DEST && ./scripts/update.sh"
