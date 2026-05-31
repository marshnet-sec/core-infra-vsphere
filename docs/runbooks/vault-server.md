# Vault Server Runbook

HashiCorp Vault — single-node, integrated Raft storage, Docker-deployed.
Acts as the secrets backbone for Ansible / Terraform / CI runners and (when
SSO is enabled) the human entry point for break-glass secret access.

| Item              | Value                                              |
|-------------------|----------------------------------------------------|
| VM                | `Vault-Server` @ `10.10.40.65` (VLAN40-SERVERS)    |
| Sizing            | 2 vCPU / 4 GB RAM / 30 GB disk                     |
| External URL      | `https://vault.int.example.com` (Caddy)            |
| Internal listener | `http://10.10.40.65:8200` (HTTP, no TLS)           |
| Storage           | Raft (`/opt/vault/data` on the VM)                 |
| Init.json         | `/etc/vault.d/init.json` (root:vault, 0640)        |
| Unseal keys file  | `/etc/vault.d/unseal.keys` (root:vault, 0640)      |
| Backup bucket     | MinIO `stack-vault` (Restic) + TrueNAS NFS mirror  |
| Wazuh group       | `default,vault` (FIM watches `/etc/vault.d`)       |

---

## Greenfield deploy order

The dependency chain is:

```
provisioner   (Caddy + DNS terminator)
   ↓
backup        (MinIO — needed for state backup + Restic destination)
   ↓
VAULT         ← THIS RUNBOOK
   ↓
monitoring    (Wazuh agents register against the Monitoring-Server)
   ↓
keycloak      (Keycloak's homelab realm includes the `vault` OIDC client)
   ↓
apps          (dev, gitlab, nextcloud, unifi, vaultwarden)
```

If you are bringing the homelab up from zero, run:

```bash
make deploy-provisioner
make deploy-backup
make deploy-vault            # ← this runbook starts here
make vault-init              # one-time init (prints root token + unseal keys)
make vault-bootstrap         # apply policies + approle (idempotent)
make vault-migrate           # populate Vault from secrets.env
make deploy-monitoring
make deploy STACK=keycloak
make sync-keycloak-clients   # ensure the `vault` client lands in the realm
make enable-sso STACK=vault  # optional: federate Vault UI to Keycloak
make deploy STACK=all        # remaining app stacks
```

## Brownfield deploy (existing homelab)

The stack is designed to be safe to drop into an already-running estate:

- **No other stack changes behaviour.** Existing roles continue to read
  `secrets.env` via `lookup('env', ...)`. Until you migrate, Vault is just
  a passive new VM.
- The new `vault` Keycloak client is added to
  [ansible/roles/keycloak/defaults/main.yml](../../ansible/roles/keycloak/defaults/main.yml)
  but only takes effect after `make sync-keycloak-clients` (or a Keycloak
  redeploy with `--import-realm`, which doesn't run on existing realms).
- The Caddy route `vault.int.example.com` is added to
  [stack_provisioner/main.yml](../../ansible/inventory/group_vars/stack_provisioner/main.yml)
  and lands on the next `make ansible STACK=provisioner` (run that first
  if you want the public URL working before init).

Run:

```bash
make deploy-vault
make ansible STACK=provisioner   # picks up the new vault.int.example.com route
make vault-init
make vault-bootstrap
make sync-keycloak-clients       # ensures the vault Keycloak client exists
make vault-migrate               # secrets.env → Vault (idempotent, non-destructive)
```

After migration, see [secrets-migration.md](./secrets-migration.md) for the
playbook for moving consumers off `secrets.env`.

---

## First-boot init

On first deploy, Vault comes up sealed and uninitialised. The role's
healthcheck flags this clearly in the playbook output. To proceed:

```bash
make vault-init
```

This script:

1. SSHes to the Vault VM as `debian`.
2. Calls `vault operator init -key-shares=5 -key-threshold=3 -format=json`.
3. Writes the JSON output to `/etc/vault.d/init.json` (root:vault, 0640).
4. Splits the first 3 unseal keys into `/etc/vault.d/unseal.keys` (matches
   the threshold — see "Auto-unseal trade-off" below).
5. Triggers `vault-unseal.service` to unseal Vault automatically.
6. Prints the **root token** and **all five unseal keys** to stdout —
   exactly once. Save them in your password manager **immediately**.

### Auto-unseal trade-off

The role ships an optional systemd oneshot (`vault-unseal.service`) that
reads `/etc/vault.d/unseal.keys` and unseals Vault on boot. This is the
default because manual unseal after every VM reboot is a foot-gun in a
homelab.

Trade-off: an attacker with root on the Vault VM can read the keys file
and unseal a stolen Raft directory elsewhere. For stricter sealed-at-rest:

```bash
ssh debian@10.10.40.65 "sudo rm /etc/vault.d/unseal.keys"
```

After that, every reboot needs:

```bash
ssh debian@10.10.40.65 "sudo /usr/local/sbin/vault-unseal" \
  # or: 3 × `vault operator unseal` interactively
```

The full 5 keys remain in `init.json` and your password manager. Never
store all 5 on disk — you would be giving up the rekey/rotate guarantee.

---

## Bootstrap (kv-v2 + policies + approle)

`make vault-bootstrap` runs the role with `TAGS=bootstrap`. It is
idempotent — every operation checks current state before mutating.
Specifically:

- Enables the **kv-v2** secrets engine at `secret/`.
- Writes two policies:
  - `infra-readonly` — read on `secret/infra/*` and `secret/stacks/*`.
  - `infra-admin` — full control over `secret/*` and policy/mount admin.
- Enables the **approle** auth method.
- Creates an `infra-readonly` AppRole (1 h TTL, 4 h max).

Run again whenever the policy files in
[ansible/roles/vault/tasks/bootstrap.yml](../../ansible/roles/vault/tasks/bootstrap.yml)
change.

---

## Secret path layout

Migrated by `scripts/vault-migrate-secrets.sh`:

| Path                      | Purpose                                       |
|---------------------------|-----------------------------------------------|
| `secret/infra/minio`      | MinIO root credentials                        |
| `secret/infra/restic`     | Restic repository password                    |
| `secret/infra/truenas`    | TrueNAS REST API key                          |
| `secret/infra/cloudflare` | Cloudflare DNS-01 token (Caddy wildcard)      |
| `secret/stacks/monitoring`| Wazuh / Grafana / Alertmanager                |
| `secret/stacks/gitlab`    | GitLab root password                          |
| `secret/stacks/nextcloud` | Nextcloud admin + db                          |
| `secret/stacks/keycloak`  | Keycloak admin + db + every OIDC client secret|
| `secret/stacks/vault`     | The `vault` OIDC client secret (chicken/egg)  |

To inspect:

```bash
vault kv list secret/stacks
vault kv get secret/stacks/keycloak
```

---

## Token lifecycle (and why AppRole isn't wired in yet)

The current flow uses **static service tokens** stored in `secrets.env` as
`VAULT_TOKEN`. They're minted by `make vault-token` (which uses the root
token over SSH to call `vault token create`). Default TTL is 32 days.

### Renew before expiry

```bash
make vault-renew
```

Calls `vault token renew` and prints the new TTL plus `expire_time`.
Idempotent — safe to run on a cron / systemd timer for unattended renewal:

```cron
# /etc/cron.d/vault-renew  (run every 7 days, well inside any 32 d TTL)
0 4 * * 0  debian  cd /home/debian/core-prod-tf/core-infra-vsphere && make vault-renew >>/var/log/vault-renew.log 2>&1
```

`vault token renew` only extends up to the token's `explicit_max_ttl`. Once
that's reached the call fails with "cannot renew: token has reached max
TTL" — at which point mint a fresh one and paste it back into
`secrets.env`:

```bash
make vault-token ROLE=infra-readonly       # new 32 d token printed
# edit secrets.env — set VAULT_TOKEN=hvs.<...>
```

### Why AppRole isn't being used

`bootstrap.yml` enables the AppRole auth method and creates the
`infra-readonly` role, but **no script logs in via AppRole today**. The
helper still uses static tokens because:

1. The blast-radius difference is small for a single-operator homelab —
   one `secrets.env` file either way.
2. AppRole's real advantage (rotating `secret_id`, no static credential
   on the consumer) needs unattended runners to amortize the complexity.
3. GitLab CI/CD runners (Future Work §4 in [DOCUMENTATION.md](../../DOCUMENTATION.md))
   are the natural first AppRole consumer — they'll do JWT auth via the
   GitLab OIDC integration, not even AppRole. AppRole becomes the
   fallback for non-GitLab consumers when those land.

In the meantime: renew weekly via cron, rotate (`vault-token`) when the
max TTL hits. The role is ready in Vault for when we want it.

---

## Phase 2 — SSO (optional)

After Keycloak is up and the `vault` client exists in the homelab realm:

1. Generate a 32-byte secret: `openssl rand -base64 32`.
2. Set in `secrets.env`: `KEYCLOAK_CLIENT_SECRET_VAULT=<value>`.
3. Sync into Keycloak: `make sync-keycloak-clients`.
4. Enable on Vault: `make enable-sso STACK=vault`.

This wires `oidc` auth method on Vault federated to
`https://sso.int.example.com/realms/homelab`. Browse to
`https://vault.int.example.com/ui/vault/auth?with=oidc` and log in with
your Keycloak credentials. The default role `infra-readonly` is bound on
login.

For CLI: `vault login -method=oidc role=infra-readonly` opens a browser,
captures the auth code on `localhost:8250`, and writes
`~/.vault-token`.

Disable / fall back: `make disable-sso STACK=vault` — the OIDC method
remains configured but the role default reverts to token auth at the UI.

---

## Backups

The `backup_client` role runs nightly at **01:55** (just after Keycloak's
01:50 window). The pre-hook calls
`vault operator raft snapshot save` to produce a consistent
`/opt/vault/snapshots/vault-<ts>.snap`, keeps the last 7, and Restic ships
the snapshot directory + `/opt/vault/config` + `/etc/vault.d` to the
`stack-vault` MinIO bucket.

**Live Raft files are excluded** (`/opt/vault/data`) — copying them mid-
write yields a corrupt restore. Always restore from snapshots.

### Restore

On a fresh VM (post `make deploy-vault`):

```bash
make restore-states-remote STACK=vault   # state only
ssh debian@10.10.40.65
sudo systemctl stop docker
# pull the latest snapshot from MinIO via mc or restic
sudo cp <restored>/init.json   /etc/vault.d/init.json
sudo cp <restored>/unseal.keys /etc/vault.d/unseal.keys   # optional
sudo systemctl start docker
# After Vault is up + unsealed:
VAULT_TOKEN=$(sudo jq -r .root_token /etc/vault.d/init.json) \
  vault operator raft snapshot restore <snapshot>.snap
```

---

## Force-destroy

`make force-destroy STACK=vault` runs the standard destroy + chases:
Wazuh agent, Caddy cert, local TF state, dynamic inventory, known_hosts.

**Opt-in flags** (only if you mean it):

- `WIPE_BACKUPS=1` — purges the `stack-vault` MinIO bucket AND the
  TrueNAS NFS mirror. **Destroys every Raft snapshot** — without those
  there is no recovery.
- `WIPE_REMOTE_STATE=1` — deletes the Terraform state copy from MinIO.

Always re-export your password manager copies of the unseal keys + root
token before running `WIPE_BACKUPS=1`.

---

## Audit + monitoring

- Wazuh FIM watches `/etc/vault.d` and `/opt/vault/config`. Any change to
  `init.json` / `unseal.keys` / `vault.hcl` triggers a Wazuh alert.
- Vault audit log is **not** enabled by default. To enable:
  ```bash
  vault audit enable file file_path=/vault/logs/audit.log
  ```
  The log dir (`/opt/vault/logs`) is bind-mounted and included in the
  Restic backup. Promtail (when Loki is added — see the parent plan) can
  tail it.

---

## Common operations cheatsheet

```bash
# Read seal status
vault status

# Manual unseal (3 keys)
vault operator unseal

# Take an ad-hoc snapshot
vault operator raft snapshot save /opt/vault/snapshots/manual-$(date +%s).snap

# List all approles
vault list auth/approle/role

# Mint an infra-admin token (4 h)
make vault-token ROLE=infra-admin

# Rotate a single secret
vault kv patch secret/stacks/keycloak db_password=<new>
```

---

## Troubleshooting

**Vault container exits immediately** — check `docker logs vault`. The
most common cause on a first boot is `/opt/vault/data` not being writable
by container UID 100; the role's `directories.yml` chowns it but if you
manually deleted the dir, recreate with `sudo install -d -o 100 -g 1000 -m 0750 /opt/vault/data`.

**`vault status` returns "context deadline exceeded"** — the listener
isn't accepting yet, or UFW is blocking. Confirm with
`ssh debian@10.10.40.65 "sudo ufw status | grep 8200"`.

**Auto-unseal not running on boot** — `journalctl -u vault-unseal.service`.
If `ConditionPathExists=/etc/vault.d/unseal.keys` failed, the keys file is
missing. Either run `make vault-init` (first boot only — destructive on
an initialised Vault) or repopulate the keys file from your password
manager.

**Keycloak login redirects to the root token page** — the OIDC redirect
URI doesn't match. Confirm the `vault` Keycloak client has both
`https://vault.int.example.com/ui/vault/auth/oidc/oidc/callback` and
`http://localhost:8250/oidc/callback` listed.
