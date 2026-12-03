# Heimdall proxy "AMI" for MiniStack.
#
# Build the base first from Heimdall's own Dockerfile:
#   wget https://s3.amazonaws.com/s3.heimdalldata.com/Dockerfile -O images/heimdall-base.Dockerfile
#   docker build -t heimdall:current -f images/heimdall-base.Dockerfile images/
#
# The base starts /opt/heimdall/heimdall-entrypoint.sh, which sources
# /etc/heimdall.conf and runs a Central Manager or a proxy depending on hdRole.
# The ENTRYPOINT matters: MiniStack replaces the command of any image WITHOUT an
# ENTRYPOINT with `sleep infinity`, so the base image (CMD only) would never start Heimdall.
ARG BASE=heimdall:current
FROM ${BASE}

RUN test -x /opt/heimdall/heimdall-entrypoint.sh \
      || { echo "heimdall-entrypoint.sh not found - check the base image layout"; exit 1; }

# Proxy mode downloads its driver from the Central Manager with wget, which the
# Ubuntu base does not necessarily include.
RUN apt-get update \
 && apt-get install -y --no-install-recommends wget \
 && rm -rf /var/lib/apt/lists/*

# /etc/heimdall.conf (hdRole, hdHost, vdbName, VDB access/secret key) is
# bind-mounted by MiniStack at launch via EC2_DOCKER_FLAGS - see docker-compose.yml.
ENV hdRole=proxy
EXPOSE 5432 5050
ENTRYPOINT ["/opt/heimdall/heimdall-entrypoint.sh"]
