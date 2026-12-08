#!/usr/bin/env bash
# One-time CI setup on the lab server, where GitLab is already installed. Run as root, from the clone:
#
#   RUNNER_TOKEN=glrt-... ./scripts/ci/setup-gitlab-runner.sh
#
# The token comes from GitLab: Admin -> CI/CD -> Runners -> "Create instance runner", tag: lab
# Safe to re-run; every step checks first.
set -euo pipefail

CLONE=${CLONE:-$(cd "$(dirname "$0")/../.." && pwd)}
TF_DIR=$CLONE/terraform
STATE_DIR=/var/lib/heimdall-lab
CONF_DIR=/etc/heimdall-lab
GITLAB_URL=${GITLAB_URL:-http://192.168.85.32}
compose() { docker compose -f "$CLONE/docker-compose.runner.yml" "$@"; }

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
command -v terraform >/dev/null || die "terraform is not installed"
command -v python3 >/dev/null || die "python3 is required"
grep -q 'backend "local"' "$TF_DIR/versions.tf" || die "git pull first: $TF_DIR/versions.tf has no backend block yet"

curl -sf -o /dev/null "$GITLAB_URL/users/sign_in" || die "GitLab does not answer at $GITLAB_URL (gitlab-ctl status)"

say "1. terraform.tfvars -> $CONF_DIR/terraform.tfvars"
install -d -m 700 "$STATE_DIR" "$STATE_DIR/plans" "$STATE_DIR/plugin-cache" "$CONF_DIR"
if [ ! -f "$CONF_DIR/terraform.tfvars" ]; then
  [ -f "$TF_DIR/terraform.tfvars" ] && [ ! -L "$TF_DIR/terraform.tfvars" ] || die "no $TF_DIR/terraform.tfvars to move"
  install -m 600 "$TF_DIR/terraform.tfvars" "$CONF_DIR/terraform.tfvars"
fi
if [ ! -L "$TF_DIR/terraform.tfvars" ]; then
  [ -f "$TF_DIR/terraform.tfvars" ] && mv "$TF_DIR/terraform.tfvars" "$TF_DIR/terraform.tfvars.pre-ci"
  ln -s "$CONF_DIR/terraform.tfvars" "$TF_DIR/terraform.tfvars"
  echo "manual runs keep working: the clone's terraform.tfvars is now a link to the shared copy"
fi

say "2. Terraform state -> $STATE_DIR/terraform.tfstate"
export TF_PLUGIN_CACHE_DIR=$STATE_DIR/plugin-cache
if [ ! -f "$STATE_DIR/terraform.tfstate" ] && [ -f "$TF_DIR/terraform.tfstate" ]; then
  cp -a "$TF_DIR/terraform.tfstate" "$STATE_DIR/terraform.tfstate"
  echo "copied the existing state (the original stays until the new one is verified)"
fi
(cd "$TF_DIR" && terraform init -reconfigure -input=false -backend-config=lab.backend.hcl >/dev/null)
old=0
[ -f "$TF_DIR/terraform.tfstate" ] && old=$(python3 -I -c "import json,sys; print(len(json.load(open(sys.argv[1])).get('resources', [])))" "$TF_DIR/terraform.tfstate")
new=$(cd "$TF_DIR" && terraform state list | wc -l)
echo "resources in the old state file: $old, visible through the new backend: $new"
[ "$old" -eq 0 ] || [ "$new" -gt 0 ] || die "the new state looks empty; nothing was removed, investigate before continuing"
if [ -f "$TF_DIR/terraform.tfstate" ]; then
  stamp=$(date +%Y%m%d-%H%M%S)
  mv "$TF_DIR/terraform.tfstate" "$TF_DIR/terraform.tfstate.pre-ci-$stamp"      # so nobody applies the stale copy
  [ -f "$TF_DIR/terraform.tfstate.backup" ] && mv "$TF_DIR/terraform.tfstate.backup" "$TF_DIR/terraform.tfstate.backup.pre-ci-$stamp"
fi

say "3. runner"
compose up -d runner
if docker exec heimdall-gitlab-runner grep -q '^\[\[runners\]\]' /etc/gitlab-runner/config.toml 2>/dev/null; then
  echo "runner already registered"
elif [ -n "${RUNNER_TOKEN:-}" ]; then
  docker exec heimdall-gitlab-runner gitlab-runner register --non-interactive \
    --url "$GITLAB_URL" --token "$RUNNER_TOKEN" --description lab-runner \
    --executor docker --docker-image hashicorp/terraform:1.17.3 --docker-network-mode host \
    --docker-pull-policy if-not-present \
    --docker-volumes "$STATE_DIR:$STATE_DIR" --docker-volumes "$CONF_DIR:$CONF_DIR:ro"
  echo "runner registered"
else
  echo "Not registered yet. Create an instance runner with tag 'lab' in GitLab, then: RUNNER_TOKEN=glrt-... $0"
fi
