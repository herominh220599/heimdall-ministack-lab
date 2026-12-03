FROM alpine:3.22
RUN apk add --no-cache bash aws-cli docker-cli jq curl netcat-openbsd coreutils
COPY asg-controller.sh /usr/local/bin/asg-controller.sh
ENTRYPOINT ["bash", "/usr/local/bin/asg-controller.sh"]
