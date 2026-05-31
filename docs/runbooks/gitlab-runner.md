# GitLab Runner Runbook

Self-hosted GitLab Runner with the Docker executor, co-located on the
Provisioner VM (`10.10.40.5`). Used to drive auditable, reviewed CI/CD on
top of the existing `make` workflow — `terraform plan` on every MR,
nightly drift detection, manual `terraform apply` gates on `main`.

| Item              | Value                                                  |
|-------------------|--------------------------------------------------------|
| Host VM           | Provisioner (`10.10.40.5`, VLAN40-SERVERS)             |
| Install method    | apt package `gitlab-runner` (native systemd unit)      |
| Executor          | `docker` (jobs run in containers; runner runs native)  |
| Coordinator URL   | `https://gitlab.int.example.com`                       |
| Runner tags       | `self-hosted`, `infra`, `vsphere`                      |
| Concurrency       | 2 (default; bump in `gitlab_runner_concurrent`)        |
| Vault auth model  | JWT (`id_tokens:` block; `aud=https://vault…`)         |
| Config file       | `/etc/gitlab-runner/config.toml`                       |
| Runner role       | [ansible/roles/gitlab_runner](../../ansible/roles/gitlab_runner/) |
| Pipeline file     | [.gitlab-ci.yml](../../.gitlab-ci.yml)                 |

> Stack files: [.gitlab-ci.yml](../../.gitlab-ci.yml),
> [ansible/roles/gitlab_runner](../../ansible/roles/gitlab_runner/),
> [ansible/inventory/group_vars/stack_provisioner/main.yml](../../ansible/inventory/group_vars/stack_provisioner/main.yml),
> [ansible/playbooks/provisioner.yml](../../ansible/playbooks/provisioner.yml),
> [ansible/roles/vault/tasks/gitlab_jwt.yml](../../ansible/roles/vault/tasks/gitlab_jwt.yml).

---

## Architecture

```
Operator commits → MR opens → GitLab pipeline starts
       │
       ▼
 GitLab-Server (10.10.40.40)
       │  jobs queued, dispatched to a runner matching tags=[self-hosted,infra]
       ▼
 Provisioner (10.10.40.5)              ┌─ JWT auth (per job, ≤1 h TTL)
   gitlab-runner.service ──► spins up ─►─ docker container ──► Vault (vault.int.example.com)
                              alpine /                        ▲
                              hashicorp/terraform             │
                                                              │  bound_claims:
                                                              │    project_path = core-prod-tf/core-infra-vsphere
                                                              │    ref_protected = true
                                                              │    ref / ref_type (admin role only)
```

**Why the Provisioner**
The Provisioner already carries the full toolchain (tfenv, ansible-core,
packer, govc, docker, ssh keys to every stack VM). Putting the runner here
means CI jobs use the SAME `terraform` binary, the SAME provider lockfile,
the SAME ssh keys an operator's `make plan` would. A dedicated runner VM
would have to mirror all of that and risk version drift.

**Why the Docker executor (not shell)**
The shell executor mutates the Provisioner's `$HOME` on every job (state,
plugin caches, `/tmp`). The Docker executor isolates each job in a fresh
container, mounts the host Docker socket so jobs can run further `docker`
commands, and tears down on exit. The runner *itself* is native (apt) so
it survives reboots independently of any container manager.

**Why JWT (not registration tokens, not CI variables)**
GitLab 16+ deprecated registration tokens — runners now use auth tokens
minted in the admin UI. CI jobs that need secrets use the `id_tokens:`
block to receive a per-job JWT signed by GitLab; Vault validates it
against GitLab's JWKS endpoint. **No long-lived tokens in GitLab CI
variables.** Tokens are scoped to project_path + ref + audience.

---

## Greenfield deploy order

The dependency chain is:

```
provisioner   (Caddy + Docker + DNS terminator + runner host)
   ↓
backup        (state backups for the GitLab + Provisioner stacks)
   ↓
vault         (secrets backbone — runner pipelines auth here)
   ↓
monitoring    (Wazuh, Prometheus, Grafana, Loki — runner reports here)
   ↓
keycloak      (only if you want Vault UI SSO; not required for CI itself)
   ↓
gitlab        (CI engine itself)
   ↓
GITLAB-RUNNER ← THIS RUNBOOK STARTS HERE
   ↓
vault JWT bootstrap (binds Vault to GitLab's JWKS — needs GitLab reachable)
```

End-to-end first-time bring-up:

```bash
# Pre-conditions: provisioner, backup, vault, gitlab stacks are deployed,
# Vault is initialised + unsealed + bootstrapped (kv-v2 + approle).
# Verify:
make list                              # provisioner, backup, vault, gitlab show ✓
curl -sIk https://gitlab.int.example.com    # → HTTP/2 302 (login redirect)

# 1. Mint a runner auth token in GitLab.
#    Browser → https://gitlab.int.example.com → root login →
#      Admin → CI/CD → Runners → New instance runner →
#        tags: self-hosted, infra, vsphere
#        run_untagged:        false
#        locked:              false
#    Copy the `glrt-…` token shown on the next page (you will NOT see it again).

# 2. Paste into secrets.env.
#    GITLAB_RUNNER_AUTH_TOKEN=glrt-xxxxxxxxxxxxxxxxxxxxxxxx

# 3. Apply the gitlab_runner role.
make gitlab-runner-deploy
# (equivalent to: make ansible STACK=provisioner TAGS=gitlab_runner)

# 4. Verify the runner is online.
make gitlab-runner-status
#   Runtime platform                    arch=amd64 os=linux
#   Verifying runner... is alive            runner=GZ7…
#   Listing configured runners            ConfigFile=/etc/gitlab-runner/config.toml
#   provisioner-docker (Provisioner-Server)  Executor=docker  URL=https://gitlab.int.example.com

# 5. Bootstrap Vault JWT auth (binds Vault to GitLab's JWKS).
make vault-bootstrap-gitlab-jwt
# Idempotent — re-running re-applies the role + JWT method config without
# rotating any tokens. Skips automatically if Vault is sealed.

# 6. Push this repo to GitLab.
#    On the Provisioner:
#      cd ~/projects/core-infra-vsphere
#      git remote add gitlab https://gitlab.int.example.com/<group>/<repo>.git
#      git push -u gitlab main
#    The first pipeline kicks off on the push and runs lint + validate.

# 7. Open an MR to verify plan jobs run.
#    Pipeline view should show plan:dev … plan:unifi all green.
```

## Brownfield (existing homelab)

If GitLab is already up but no runner exists, you can drop the runner in
without touching any other stack:

```bash
# Edit secrets.env, paste GITLAB_RUNNER_AUTH_TOKEN
make gitlab-runner-deploy
make gitlab-runner-status
# Then, separately, when convenient:
make vault-bootstrap-gitlab-jwt
```

Nothing else changes — the runner role is gated by the auth-token kill
switch and the playbook no-ops without it. Re-running `make ansible
STACK=provisioner` on a Provisioner that pre-dates this change is safe
even if you do not paste a token: the new role is a no-op.

---

## Vault JWT auth — how it works

GitLab signs short-lived ID tokens for each job and exposes them via
`id_tokens:` in `.gitlab-ci.yml`. Vault verifies them against GitLab's
JWKS endpoint (`https://gitlab.int.example.com/oauth/discovery/keys`) and
checks the bound claims:

| Claim          | Where it comes from              | Bound to               |
|----------------|----------------------------------|------------------------|
| `iss`          | GitLab issuer URL                | `vault_gitlab_jwt_issuer` |
| `aud`          | `.gitlab-ci.yml` `id_tokens.aud` | `vault_external_url`   |
| `project_path` | GitLab project namespace/path    | `vault_gitlab_jwt_project_paths` (allow-list) |
| `ref_protected`| `true` on protected refs only    | `true` (always required) |
| `ref` + `ref_type` | branch/tag identity          | (admin role only: `main` + `branch`) |

Two roles ship by default:

| Role             | Token policy   | TTL  | Allowed refs           | Used by    |
|------------------|----------------|------|------------------------|------------|
| `infra-readonly` | infra-readonly | 20 m | any protected ref      | plan stage |
| `infra-admin`    | infra-admin    | 15 m | `main` (branch only)   | apply stage (manual) |

Adding a new pipeline-trusted repo:

```bash
# 1. Append the new path to vault_gitlab_jwt_project_paths in
#    ansible/roles/vault/defaults/main.yml (or override in stack_vault group_vars)
# 2. Re-bootstrap. Idempotent.
make vault-bootstrap-gitlab-jwt
```

Inside `.gitlab-ci.yml` the auth dance looks like:

```yaml
plan:
  id_tokens:
    VAULT_JWT:
      aud: "https://vault.int.example.com"
  variables:
    VAULT_ROLE: "infra-readonly"
  script:
    - VAULT_TOKEN=$(curl -fsSL --request POST \
        --data "{\"jwt\":\"${VAULT_JWT}\",\"role\":\"${VAULT_ROLE}\"}" \
        ${VAULT_ADDR}/v1/auth/jwt/login | jq -r .auth.client_token)
    - export VAULT_TOKEN
    - vault kv get -field=password secret/infra/vsphere
```

The shipped pipeline already does this in the `.vault_login` anchor.

---

## Day-2 operations

### Upgrade the runner

Runner version compatibility: `runner_major ∈ [gitlab_major-1, gitlab_major+1]`
(<https://docs.gitlab.com/runner/#gitlab-runner-versions>). Bump
`GITLAB_RUNNER_VERSION` in `versions.env`, then:

```bash
make gitlab-runner-deploy
make gitlab-runner-status
```

The role holds the apt package (`dpkg_selections: hold`) so unattended-
upgrades cannot move the version under you.

### Rotate the auth token

```bash
# 1. In GitLab UI: Admin → CI/CD → Runners → <runner> → Reset token
#    (This invalidates the OLD token immediately — pipelines mid-flight fail.)
# 2. Paste the new token into secrets.env (overwrite GITLAB_RUNNER_AUTH_TOKEN).
# 3. Re-apply.
make gitlab-runner-deploy
```

The role detects that the token in `config.toml` no longer matches and
re-registers cleanly (deletes the stale config first to avoid two
`[[runners]]` blocks).

### Add a second runner

The default `concurrent=2` lets the existing runner take two jobs in
parallel. If you genuinely need a second runner machine:

1. Create another VM (or use Dev-Server) with the `provisioner` role's
   docker task, OR run the runner on a non-Provisioner VM (then the
   `gitlab_runner` role needs to be added to that stack's playbook).
2. Mint a second auth token in GitLab UI with the same tags.
3. Set `GITLAB_RUNNER_AUTH_TOKEN` for that VM via stack-specific
   group_vars (NOT secrets.env, since secrets.env is global).
4. Apply the role on the new VM.

### Manual apply gate

Apply jobs are `when: manual` and only render on `main`. Workflow:

1. Push a change to a feature branch → MR opens → pipeline runs `lint`,
   `validate`, `plan` automatically. Reviewer reads the plan output as
   an MR artifact.
2. Merge the MR. The `main` pipeline runs the same plan again with the
   merged tree, then exposes a manual "Run" button on each `apply:<stack>`
   job. Click only the stacks you intend to apply.
3. Apply jobs reuse the matching plan artifact (`needs: [plan:<stack>]`).
   This guarantees the apply runs the plan a human just reviewed — no
   "stale plan" surprises.

### Drift detection (nightly)

Add a pipeline schedule in GitLab UI:

```
Pipelines → Schedules → New schedule
  Description:  Nightly drift detection
  Interval:     0 2 * * *   (02:00 every day)
  Target branch: main
  Variables:    PIPELINE_TYPE=drift   (informational)
```

The `plan:<stack>` jobs include schedules in their `rules:` block, so a
scheduled pipeline runs every plan. Non-zero diffs surface as the plan
artifact's content; couple with Alertmanager via the GitLab webhook if
you want paging on drift.

---

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `gitlab-runner verify` shows `is removed` | Token was reset in GitLab UI; rotate via the section above. |
| Job hangs at "Preparing the docker executor" | Host docker daemon is down: `systemctl status docker`. Inspect `journalctl -u gitlab-runner` for the error. |
| Job fails with `permission denied … docker.sock` | gitlab-runner user is not in the `docker` group (the role adds it; rerun `make gitlab-runner-deploy`). |
| Plan job dies on Vault login (`null` token) | `make vault-bootstrap-gitlab-jwt` was skipped; or Vault is sealed; or the project path is not in `vault_gitlab_jwt_project_paths`. |
| Apply job missing on `main` | Check the job is `when: manual` — it renders as a play button, not a queued job. Visible only after `plan:<stack>` succeeds. |
| `plan:` jobs run but `apply:` shows `bound_claims` mismatch | Branch is not `main`, OR the ref is not protected. Set the branch protected in GitLab → Settings → Repository → Protected branches. |
| Container can't resolve `vault.int.example.com` | `gitlab_runner_extra_hosts` injects the hosts file entry. Re-render with `make gitlab-runner-deploy`. |
| All pipelines stuck "no runner online" | Tag mismatch: pipeline `tags:` must overlap with the runner's `gitlab_runner_tag_list`. The shipped pipeline uses `[self-hosted, infra]`. |
