#!/usr/bin/env bash
# Build the proxy image and register it in MiniStack as an AMI.
# Instances launched from this AMI boot as real containers of the image.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${AWS_ENDPOINT_URL:=http://localhost:4566}"
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=ap-southeast-1
IMAGE=${IMAGE:-heimdall-proxy:ministack}
AMI_NAME=${AMI_NAME:-heimdall-proxy}

docker image inspect heimdall:current >/dev/null 2>&1 || {
  echo "heimdall:current not found - build it from Heimdall's Dockerfile first (see README step 1)" >&2; exit 1; }
docker build -q -t "$IMAGE" images/heimdall-proxy >/dev/null

ami=$(aws --endpoint-url "$AWS_ENDPOINT_URL" ec2 describe-images --owners self \
        --filters "Name=name,Values=$AMI_NAME" --query 'Images[0].ImageId' --output text 2>/dev/null || true)
if [ -z "$ami" ] || [ "$ami" = "None" ]; then
  ami=$(aws --endpoint-url "$AWS_ENDPOINT_URL" ec2 register-image --name "$AMI_NAME" \
          --image-location "$IMAGE" --query ImageId --output text)
fi
echo "$ami"
