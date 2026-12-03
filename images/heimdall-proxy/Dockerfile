# Heimdall proxy "AMI" for MiniStack.
#
# Build the base first from Heimdall's own Dockerfile (it runs the Central Manager by default):
#   wget https://s3.amazonaws.com/s3.heimdalldata.com/Dockerfile -O images/heimdall-base.Dockerfile
#   docker build -t heimdall:current -f images/heimdall-base.Dockerfile images/
#
# This image switches supervisord from the server program to the proxy program.
# The ENTRYPOINT matters: MiniStack replaces the command of any image WITHOUT an
# ENTRYPOINT with `sleep infinity`, so the base image (CMD only) would never start Heimdall.
ARG BASE=heimdall:current
FROM ${BASE}

RUN test -f /opt/heimdall/super/heimdallproxy.conf \
      || { echo "heimdallproxy.conf not found - check the base image layout"; exit 1; } \
 && rm -f /etc/supervisor/conf.d/heimdallserver.conf \
 && cp /opt/heimdall/super/heimdallproxy.conf /etc/supervisor/conf.d/heimdallproxy.conf

# /etc/heimdall.conf (hdHost, vdbName, VDB access/secret key) is bind-mounted by
# MiniStack at launch via EC2_DOCKER_FLAGS - see docker-compose.yml.
EXPOSE 5432 5050
ENTRYPOINT ["supervisord", "-c", "/etc/supervisor/supervisord.conf"]
