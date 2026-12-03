#!/usr/bin/env bash
# Replace every proxy in the ASG one at a time, waiting until the target group is
# back to full healthy strength before taking the next one.
#   MODE=ministack (default) - terminates the EC2 container; asg-controller replaces it
#   MODE=aws                 - real ASG: deregister + drain + replace via the ASG API
set -euo pipefail
ASG=${1:-hd-proxy-asg}
MODE=${MODE:-ministack}
TIMEOUT=${TIMEOUT:-600}
ep=()
if [ "$MODE" = ministack ]; then
  ep=(--endpoint-url "${AWS_ENDPOINT_URL:-http://localhost:4566}")
  export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=ap-southeast-1
fi
a() { aws "${ep[@]}" --output text "$@"; }

tg=$(a autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" --query 'AutoScalingGroups[0].TargetGroupARNs[0]')
desired=$(a autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" --query 'AutoScalingGroups[0].DesiredCapacity')

if [ "$MODE" = ministack ]; then
  ids=$(a ec2 describe-instances --filters "Name=tag:hd:asg,Values=$ASG" Name=instance-state-name,Values=running \
          --query 'Reservations[].Instances[].[LaunchTime,InstanceId]' | sort | awk '{print $2}')
else
  ids=$(a autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
          --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].InstanceId" | tr '\t' '\n')
fi

healthy_without() { # <instance-id>
  a elbv2 describe-target-health --target-group-arn "$tg" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy' && Target.Id!='$1'])"
}

for id in $ids; do
  echo "$(date +%T) recycling $id (desired=$desired)"
  if [ "$MODE" = ministack ]; then
    a ec2 terminate-instances --instance-ids "$id" >/dev/null
  else
    a autoscaling terminate-instance-in-auto-scaling-group --instance-id "$id" \
      --no-should-decrement-desired-capacity >/dev/null
  fi
  start=$(date +%s)
  until [ "$(healthy_without "$id")" -ge "$desired" ]; do
    (( $(date +%s) - start > TIMEOUT )) && { echo "timed out waiting for replacement of $id" >&2; exit 1; }
    sleep 10
  done
  echo "$(date +%T) $id replaced - $desired healthy"
done
