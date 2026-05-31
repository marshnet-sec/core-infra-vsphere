# GitLab Server Runbook

Self-hosted GitLab Community Edition (Omnibus package) running on
`GitLab-Server` (`10.10.40.40`, VLAN40-SERVERS, stack `gitlab`).

> Stack files: [terraform/stacks/gitlab](../../terraform/stacks/gitlab/),
> [ansible/roles/gitlab](../../ansible/roles/gitlab/),
> [ansible/inventory/group_vars/stack_gitlab/main.yml](../../ansible/inventory/group_vars/stack_gitlab/main.yml),
> [ansible/playbooks/gitlab.yml](../../ansible/playbooks/gitlab.yml).

---

## The `external_url` / URL-at-install problem

GitLab Omnibus bakes `external_url` (from `/etc/gitlab/gitlab.rb`) into:

- every Git clone URL the web UI and API advertise,
- the Rails `Gitlab.config.gitlab.host` used in OAuth, OIDC, webhooks, CI
  runner registration, container registry endpoints, email links,
- the auto-generated secrets in `/etc/gitlab/gitlab-secrets.json`.

**It must be correct the first time `gitlab-ctl reconfigure` runs.** Changing
it later is supported but requires:

1. Editing `gitlab_external_url` in [ansible/roles/gitlab/defaults/main.yml](../../ansible/roles/gitlab/defaults/main.yml)
   (or the stack group_vars), re-running `make ansible STACK=gitlab`.
2. Every developer updating each `git remote set-url …`.
3. Re-registering every CI runner and every outgoing webhook.

So we enforce the URL-before-install contract via **deploy order**:

### Required order for a fresh GitLab deploy

1. **OPNsense DNS override** — create an `A` record
   `gitlab.int.example.com → 10.10.40.40` (Unbound Host Overrides). See
   [opnsense-dns-setup.md](opnsense-dns-setup.md).
2. **Provisioner stack** must already be deployed with the `gitlab` entry in
   `caddy_services` (it is, as of this change). Verify:
   ```bash
   curl -sIk https://gitlab.int.example.com
   # Expect: HTTP/2 502  (Caddy is up, GitLab backend is not — that's fine)
   ```
   If you forgot, run `make ansible STACK=provisioner` before proceeding —
   Caddy needs to already be serving the hostname so the wildcard cert is
   minted and your browser trusts it on first login.
3. **Optional — pre-seed the root password.** Add to `secrets.env`:
   ```
   GITLAB_ROOT_PASSWORD=<at-least-8-chars>
   ```
   Omitting this is fine; GitLab writes an auto-generated password to
   `/etc/gitlab/initial_root_password` on the server that survives for 24 h
   after first reconfigure.
4. **Deploy the stack**:
   ```bash
   make deploy STACK=gitlab
   ```
   First install takes 5–10 minutes (Omnibus unpacks Postgres, Redis, Puma,
   Sidekiq, nginx, Gitaly, Praefect and registers systemd/runit units, then
   runs `gitlab-ctl reconfigure`).
5. **Sanity-check** the UI at <https://gitlab.int.example.com/>.
   - If you did not pre-seed the password:
     ```bash
     ssh debian@10.10.40.40 sudo cat /etc/gitlab/initial_root_password
     ```

---

## Architecture

```
Developer ─HTTPS(443)─► Caddy (10.10.40.5) ─HTTP(80)─► GitLab nginx (10.10.40.40)
                          │ wildcard *.int.example.com (LE via Cloudflare DNS-01)
                          │
Developer ─SSH(22)─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─ ─► sshd on GitLab-Server
                                                  └─ AuthorizedKeysCommand → gitlab-shell
```

- **TLS** — Caddy on the Provisioner (wildcard Cloudflare cert). GitLab's
  bundled nginx is HTTP-only and sees `X-Forwarded-Proto: https` so it emits
  `https://` URLs and sets Secure cookies.
- **Git-SSH** — the host's own `sshd` on port 22 serves both admin logins
  (`debian@`) and Git pushes (`git@`). The Omnibus installer creates the
  `git` system user and drops an `AuthorizedKeysCommand` that routes to
  `gitlab-shell`. No per-user authorized_keys rewriting needed.
- **Storage** — `/var/opt/gitlab` (Postgres, repos, uploads, artifacts, LFS)
  and `/etc/gitlab` (config + `gitlab-secrets.json`) are both Restic-backed
  via the `backup_client` role (bucket `stack-gitlab`).
- **Observability** — Wazuh agent (group `default,gitlab`, FIM watching
  `/etc/gitlab`). No Prometheus exporter is wired up yet — GitLab ships its
  own `/metrics` endpoint on the internal monitoring port 8082; add a scrape
  job in the `monitoring` stack if you want it.

---

## Day-2 operations

### Upgrade

GitLab enforces a stepwise upgrade path across major versions — you cannot
jump from `15.x` straight to `17.x`. Consult
<https://docs.gitlab.com/ee/update/upgrade_paths.html> for the required
intermediate stops.

```bash
# 1. Bump versions.env
#    GITLAB_VERSION=17.6.1-ce.0
# 2. Apply
make ansible STACK=gitlab
# 3. Watch the reconfigure
ssh debian@10.10.40.40 sudo tail -f /var/log/gitlab/reconfigure/*.log
```

The role holds the apt package (`dpkg_selections: hold`) so unattended-
upgrades cannot cross a major-version boundary behind your back.

### Backups — how they work

Two layers, both automated by the daily `restic-backup.timer` at 01:20 on
the GitLab VM:

| Layer | What it captures | Where it lives |
| --- | --- | --- |
| **1. Application-consistent tarball** (`gitlab-backup create CRON=1`, run as a Restic `ExecStartPre`) | `pg_dump` of Postgres, bundled repositories, uploads, artifacts, LFS, container registry, packages, CI secure files, Terraform state | `/var/opt/gitlab/backups/<ts>_<ver>_gitlab_backup.tar`, rotated after 24 h by `gitlab_rails['backup_keep_time']` |
| **2. Filesystem Restic snapshot** | `/etc/gitlab` (→ `gitlab.rb`, `gitlab-secrets.json`) **plus** `/var/opt/gitlab` (→ including the tarball from layer 1). **Excludes** `/var/opt/gitlab/postgresql/data` because FS-snapshotting a live cluster is not crash-consistent | MinIO bucket `stack-gitlab` on Backup-Server, retained 7 daily / 4 weekly / 3 monthly |

Why both: `gitlab-backup` is the only input `gitlab-backup restore` accepts
— but it deliberately omits `/etc/gitlab/gitlab-secrets.json` (the Rails
`secret_key_base`, DB encryption keys, OTP keys, CI secret token). Without
that file the restored DB cannot decrypt CI variables, 2FA tokens, runner
tokens, or webhook signing secrets. Layer 2 is what keeps the pair complete.

The pre-hook is wired as `ExecStartPre=-…` (note the dash): if
`gitlab-backup create` fails, Restic still runs so `/etc/gitlab` is still
snapshotted and the previous day's tarball (still on disk until 24 h after
its creation) is still in the Restic snapshot. The failure surfaces via
journald → Wazuh.

```bash
# Verify the timer/service on the VM
ssh debian@10.10.40.40 systemctl status restic-backup.timer
ssh debian@10.10.40.40 sudo journalctl -u restic-backup.service -n 100

# List Restic snapshots (from the provisioner or any host with MinIO creds)
restic -r s3:http://10.10.40.30:9000/stack-gitlab snapshots
```

### Restore (disaster recovery)

1. **Redeploy the VM** — `make deploy STACK=gitlab`. Use the **same
   `gitlab_external_url`** and **same GitLab major version** (or the next
   patch release) as the source. Omnibus refuses to restore across major
   versions.
2. **Bring the machine into a safe state:**
   ```bash
   sudo gitlab-ctl stop puma
   sudo gitlab-ctl stop sidekiq
   sudo gitlab-ctl status           # expect: postgresql, gitaly up; puma, sidekiq down
   ```
3. **Restore `/etc/gitlab` from Restic first** (this is what contains
   `gitlab-secrets.json`):
   ```bash
   sudo restic -r s3:http://10.10.40.30:9000/stack-gitlab \
     restore latest --target / --include /etc/gitlab
   sudo chown -R root:root /etc/gitlab
   sudo chmod 600 /etc/gitlab/gitlab-secrets.json /etc/gitlab/gitlab.rb
   sudo gitlab-ctl reconfigure
   ```
4. **Pull the most recent application tarball** out of Restic:
   ```bash
   sudo restic -r s3:http://10.10.40.30:9000/stack-gitlab \
     restore latest --target / --include /var/opt/gitlab/backups
   sudo chown git:git /var/opt/gitlab/backups/*_gitlab_backup.tar
   ```
5. **Run the GitLab restore** (the tarball's own 14-digit timestamp prefix
   is what you pass as `BACKUP=`):
   ```bash
   ls /var/opt/gitlab/backups/
   # e.g. 1713456789_2026_04_19_18.10.3_gitlab_backup.tar
   sudo gitlab-backup restore BACKUP=1713456789_2026_04_19_18.10.3
   ```
6. **Finalise:**
   ```bash
   sudo gitlab-ctl reconfigure
   sudo gitlab-ctl restart
   sudo gitlab-rake gitlab:check SANITIZE=true
   sudo gitlab-rake gitlab:doctor:secrets   # verifies secrets match the DB
   ```

### Restore drill (do this once per quarter)

A backup you have not tested is not a backup. Every 3 months:

```bash
# Provision a throwaway VM (same template), copy the latest Restic snapshot
# to it and run the restore procedure above. Verify you can:
#  - log in as root
#  - clone a repo over SSH and HTTPS
#  - decrypt a CI variable (the secrets.json check)
# Then destroy the drill VM.
```

### Changing `external_url` after the fact

Don't, unless you have to. If you must:

```bash
# 1. Update gitlab_external_url in ansible/roles/gitlab/defaults/main.yml
# 2. Update the matching caddy_services entry in stack_provisioner/main.yml
# 3. Update the OPNsense DNS override
make ansible STACK=provisioner
make ansible STACK=gitlab
# 4. Tell every developer to: git remote set-url origin <new-url>
# 5. Re-register CI runners (gitlab-runner register …)
```

---

## CI runners

GitLab is the engine; the runner that executes jobs lives on the
Provisioner VM. See [gitlab-runner.md](gitlab-runner.md) for:

- Auth-token registration (GitLab 16+ replaced registration tokens with
  `glrt-…` auth tokens minted in the admin UI)
- Vault JWT bootstrap (no static secrets in CI variables)
- The shipped `.gitlab-ci.yml` pipeline (lint → validate → plan → apply)
- Day-2 operations (upgrade, rotate, drift detection)

Quick-start: after this server is up,
```bash
# In GitLab UI: Admin → CI/CD → Runners → New instance runner
# Copy the glrt- token into secrets.env as GITLAB_RUNNER_AUTH_TOKEN
make gitlab-runner-deploy
make gitlab-runner-status
make vault-bootstrap-gitlab-jwt
```

---

## Force-destroy

```bash
# VM + Wazuh agent + Caddy cert for gitlab.int.example.com + local state
make force-destroy STACK=gitlab
# …also nuke Restic repo on MinIO + NFS mirror:
make force-destroy STACK=gitlab WIPE_BACKUPS=1
```

---

## Troubleshooting

| Symptom | Check |
| --- | --- |
| `502 Bad Gateway` from Caddy | `systemctl status gitlab-runsvdir` on the VM; `sudo gitlab-ctl tail nginx` |
| Cert warning in browser | Provisioner Caddy route or DNS override missing — see [caddy-certificate-management.md](caddy-certificate-management.md) |
| `git push` rejects key | `sudo gitlab-rake gitlab:check SANITIZE=true` and check `/var/log/gitlab/gitlab-shell/gitlab-shell.log` |
| Clone URL shows `http://` | `external_url` in `/etc/gitlab/gitlab.rb` is wrong — run `make ansible STACK=gitlab` to re-render |
| Lost root password | `sudo gitlab-rake "gitlab:password:reset[root]"` |
