# Terraform CI with self-hosted GitLab

Changes to `terraform/` go through a merge request, are planned automatically, and are applied only when you press play.

```
  open / update a merge request                 merge to main
            |                                          |
   fmt check, init, validate                  same checks, plan saved on the server
            |                                          |
   terraform plan (read-only)                 WAIT: "apply" is a manual job
            |                                          |
   counts in the MR, full text in plan.txt    terraform apply <that exact saved plan>
```

GitLab is installed on the lab server as a package, at <http://192.168.85.32>. Its runner runs in Docker
([docker-compose.runner.yml](../docker-compose.runner.yml)). The pipeline is [.gitlab-ci.yml](../.gitlab-ci.yml).
GitHub stays as the second remote.

## One-time setup

### 1. Disk
If `df -h /` shows little free space while `vgs` shows free space in the volume group:

```bash
lvextend -r -l +100%FREE /dev/ubuntu-vg/ubuntu-lv
```

### 2. GitLab project and SSH keys
- Create a **blank** project `heimdall-ministack-lab` (no README).
- Your Mac: add its public key under *your avatar -> Preferences -> SSH Keys*.
- The server: add its public key under the project's *Settings -> Repository -> Deploy keys* (read-only).

### 3. Push from your Mac to both
```bash
git remote add gitlab git@192.168.85.32:root/heimdall-ministack-lab.git
git push gitlab main
git push origin main        # GitHub
```

### 4. Point the server clone at GitLab
```bash
cd /opt/heimdall-ministack-lab
git remote add gitlab git@192.168.85.32:root/heimdall-ministack-lab.git
git fetch gitlab
rm terraform/.terraform.lock.hcl      # untracked copy, would block the merge; git brings it back
git merge --ff-only gitlab/main
git branch -u gitlab/main main        # from now on "git pull" means GitLab
```

Go straight on to step 5: until it has run, do not run `terraform` by hand on the server.

### 5. Register the runner
In GitLab: *Admin -> CI/CD -> Runners -> Create instance runner*, tag `lab`. Then on the server:

```bash
RUNNER_TOKEN=glrt-... ./scripts/ci/setup-gitlab-runner.sh
```

The script also moves two things out of the clone, because every CI job uses a fresh checkout and passwords must
never be in git:

| Before | After |
|---|---|
| `terraform/terraform.tfstate` | `/var/lib/heimdall-lab/terraform.tfstate` (old file kept as `*.pre-ci-<time>`) |
| `terraform/terraform.tfvars` | `/etc/heimdall-lab/terraform.tfvars`, with a link left in the clone |

Running `terraform` by hand in `terraform/` then works again and uses the same state.

The first pipeline on `main` waits for the runner. Read `plan.txt` from its `plan` job before you press play on `apply`.

To force changes through merge requests: *Settings -> Repository -> Protected branches -> main*, set
**Allowed to push** to *No one*.

## Day to day

```bash
git switch -c my-change
# edit terraform/
git commit -am "Describe the change"
git push -u gitlab my-change        # then open a merge request in GitLab
```

1. Read the plan in the merge request (`plan.txt` in the job artifacts), then merge.
2. Open the pipeline on `main`, read its plan, press play on `apply`.
3. Bring GitHub and your local `main` up to date:
   ```bash
   git switch main && git pull gitlab main && git push origin main
   ```

On the server, `git pull` now fetches from GitLab.

Things that come up:
- **Press play only on the newest pipeline.** An older one holds an older plan.
- **`Saved plan is stale`:** the state changed after the plan was made (a manual apply, another merge, or a half-finished
  apply). Run a new pipeline: *Build -> Pipelines -> New pipeline* on `main`.
- **New AMI** (after `register-ami.sh`): the id lives in `/etc/heimdall-lab/terraform.tfvars`, not in git. Edit it on the
  server, then run a new pipeline.
- **Only outputs change:** after a failover MiniStack reports plain IPs for the cluster endpoints (`pg_reader_endpoint`
  already does). The plan shows an output change with 0 to create, update or delete. Applying it only refreshes the
  stored outputs.

## Things to know
- **Treat push access as admin access to the lab.** A merge request pipeline runs code from the branch with the state
  file and the passwords mounted, and with the server's network. The runner container also holds the Docker socket.
  Do not add users or projects you do not trust to this GitLab.
- **Plans are readable by project members.** `pg_master_password` and `vdb_secret_key` are marked sensitive, so they are
  masked. Mark any new secret variable `sensitive = true`.
- **Resources:** GitLab is by far the heaviest thing in the lab. Stop it when unused with `gitlab-ctl stop`.
- **Not covered:** the Docker side of the lab (`update.sh`, compose files, images, dashboards) and scheduled drift
  detection.

## Troubleshooting
| Symptom | Likely cause |
|---|---|
| Job stays "pending" or "stuck" | runner not registered, offline, or missing the `lab` tag: `docker logs heimdall-gitlab-runner` |
| Browser shows 502 | GitLab is still starting: check `gitlab-ctl status` |
| `terraform.tfvars is missing` | the setup script (step 5) was not run on this server |
| `Inconsistent dependency lock file` | `terraform/.terraform.lock.hcl` is out of date: run `terraform init -upgrade` on a branch and commit it |
| `Error acquiring the state lock` | another run is active, or one crashed: `terraform force-unlock <id>` once nothing is running |
| `saved plan not found` | already applied, or older than 7 days: run a new pipeline |
| No pipeline after a push | nothing under `terraform/` or `.gitlab-ci.yml` changed |
