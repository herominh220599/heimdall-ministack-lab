# Heimdall proxies on MiniStack: ASG + NLB + Aurora PostgreSQL (3 nodes)

A local AWS-shaped lab. The Terraform here is the same code you would apply to real AWS.
MiniStack does not emulate two of the pieces, so a small controller fills them in.

```
psql / app ──► hd-nlb  (HAProxy = NLB data plane)        localhost:6432
                 │  only healthy targets of the target group
                 ▼
        EC2 instances = heimdall-proxy containers  ◄── hd-asg-controller keeps DesiredCapacity
                 │            │
                 │            └──► heimdall-manager (Central Manager)  localhost:8087
                 ▼
        Aurora PostgreSQL: hd-pg-1 (writer) ──WAL──► hd-pg-2, hd-pg-3 (hot standbys)
```

## What is real and what is emulated (MiniStack 1.5.46, read from its source)

| Piece | In MiniStack | In this lab |
|---|---|---|
| RDS `aurora-postgresql`, 3 instances | Real `postgres:16-alpine` containers. With `MINISTACK_RDS_PG_CLUSTER_REPLICATION=1` each reader is a `pg_basebackup` hot standby streaming from the writer | Used as-is |
| EC2 from a registered AMI | Real container of the Docker image the AMI points at, on the `hdlab` network | Heimdall proxy image = the "AMI" |
| `user_data` | Ignored | `/etc/heimdall.conf` mounted via `EC2_DOCKER_FLAGS` |
| Auto Scaling group | **Control plane only.** It lists made-up instance IDs and launches nothing | `hd-asg-controller` launches, health-checks, replaces and scales EC2 instances to `DesiredCapacity` |
| NLB / target group | **Control plane only.** No TCP forwarding, and every target reports `healthy` | Controller registers only instances that pass its health check and renders HAProxy from them |
| CPU target-tracking policy | Stored, never fires | Scale by hand with `set-desired-capacity` |
| Plain RDS PostgreSQL read replicas | `CreateDBInstanceReadReplica` is a stub | That's why the lab uses Aurora PostgreSQL |

## Prerequisites

- Docker Desktop with ≥ 8 GB RAM (3 PG nodes + Central Manager + 2–4 proxies at 2 GB each)
- Terraform ≥ 1.6, AWS CLI v2, `psql` (optional)
- Heimdall's Dockerfile (from Heimdall's S3 distribution)

## Run it

```bash
# 1. Base Heimdall image (Central Manager by default)
wget https://s3.amazonaws.com/s3.heimdalldata.com/Dockerfile -O images/heimdall-base.Dockerfile
docker build -t heimdall:current -f images/heimdall-base.Dockerfile images/

# 2. MiniStack, Central Manager, NLB stand-in, ASG controller
docker compose up -d --build        # run from this folder: ${PWD} is used for the proxy config mount

# 3. Proxy image -> AMI
./scripts/register-ami.sh           # prints ami-xxxx

# 4. Infrastructure (ASG starts at 0 - proxies need the VDB to exist first)
cd terraform
cp terraform.tfvars.example terraform.tfvars    # paste the AMI id, set pg_master_password
terraform init -backend-config=lab.backend.hcl && terraform apply    # state lives in /var/lib/heimdall-lab (see docs/ci.md)
terraform output                                 # writer / reader / per-node endpoints
cd ..

# 5. Check the cluster is 1 primary + 2 physical standbys
PGPASSWORD='ChangeMe-Lab-2026' ./scripts/verify-rds.sh
```

**6. Central Manager** at http://localhost:8087 (credentials come from Secrets Manager; set them with `./scripts/set-secrets.sh manager`, and re-run it after MiniStack restarts):

- Data source: `jdbc:postgresql://<pg_writer_endpoint>:5432/appdb`. For Read/Write Split, add the `hd-pg-2` and `hd-pg-3` endpoints from `pg_instance_endpoints` as read sources.
- VDB `hd-pg-vdb`, PostgreSQL, listen port 5432. Generate the VDB access key and secret key.
- Store those keys with `./scripts/set-secrets.sh vdb`. Each proxy reads them from Secrets Manager when it starts.
- Optional: set `healthCheckPort` to 5050 on the VDB, then `HEALTH_MODE=http docker compose up -d asg-controller` so the controller checks `/status` instead of plain TCP.

```bash
# 7. Scale the proxies up
export AWS_ENDPOINT_URL=http://localhost:4566 AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=ap-southeast-1
aws autoscaling update-auto-scaling-group --auto-scaling-group-name hd-proxy-asg --min-size 2 --desired-capacity 2
docker logs -f hd-asg-controller        # launched -> healthy -> registered -> NLB config updated

# 8. Traffic through the "NLB"
PGPASSWORD='ChangeMe-Lab-2026' ./scripts/smoke-test.sh     # or: psql -h localhost -p 6432 -U hdadmin appdb
open http://localhost:8404                                 # HAProxy stats = live target view
```

## Exercises

| Scenario | Command | Expected |
|---|---|---|
| Scale out / in | `aws autoscaling set-desired-capacity --auto-scaling-group-name hd-proxy-asg --desired-capacity 4` | New proxies spread across AZ subnets. Scale-in removes the oldest first |
| Proxy crash (JVM dies or wedges) | `./scripts/kill-proxy.sh` | Pulled from the NLB at the first failed check, replaced after 3 failures |
| Replace every proxy, one at a time | `./scripts/rolling-recycle.sh` | Waits for full healthy strength before taking the next one. `MODE=aws` does the same against a real ASG (drains through the target group) |
| Writer failover | `aws rds failover-db-cluster --db-cluster-identifier hd-pg` | Watch how Heimdall's data source and lag detection react |

## Terraform CI

Merge requests get an automatic `terraform plan`, and merged changes are applied when you press play. GitLab and its
runner are self-hosted on the lab server. Setup and day-to-day use: [docs/ci.md](docs/ci.md).

## Sample workload

`app/` is an OLTP-style e-commerce app plus a load generator (about 1,000 SQL statements/s) that goes through
Heimdall, with its own Grafana dashboard. It is for watching read/write splitting, caching, cache invalidation and
read-after-write consistency. See [app/README.md](app/README.md); it runs from `docker-compose.app.yml`.

## Teardown

```bash
cd terraform && terraform destroy && cd ..    # controller terminates the proxy containers when the ASG disappears
docker compose down
docker rm -f $(docker ps -aq --filter label=ministack) 2>/dev/null || true   # leftover RDS/EC2 containers
```

## Moving the same Terraform to real AWS

- Leave `ministack_endpoint` empty and `proxy_ami_id` empty. The Marketplace AMI is then read from SSM (ARM Enterprise by default).
- Set `heimdall_manager_host` to your Central Manager. Use `vdb_access_key = "secret:<name>"` so the keys don't sit in user data.
- Set `asg_min_size` to 2 or more. Set `proxy_health_check_port = 5050` to switch the NLB to HTTP `/status` checks.
- `max_instance_lifetime` (≥ 86400) makes the ASG recycle proxies on a schedule.
- The controller and HAProxy are lab-only. The real ASG and NLB do that work.
- Not included: NAT or egress (proxies need the Central Manager, plus licence DNS or an offline licence), an existing-VPC option, Redis L2 cache. Add Redis (non-cluster) when you run more than one caching proxy, so cache invalidation reaches every proxy.

## Gotchas

- The proxy image **must** have an `ENTRYPOINT`. If it doesn't, MiniStack replaces its command with `sleep infinity`.
- `EC2_DOCKER_FLAGS` applies to every EC2 instance in this MiniStack, so the lab supports one VDB config at a time.
- Inside MiniStack, target-group health always reads `healthy`. The controller's registration is the real signal.
- Heimdall falls back to the cloud instance ID as its default password when it can reach IMDS. The lab sets credentials explicitly instead.
- The MiniStack image tag floats (`latest`). Pin it with `MINISTACK_TAG=1.5.46` if a newer release changes behaviour.
