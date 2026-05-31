# Vaultwarden — Human-Facing Password Manager

> Runbook for the Vaultwarden stack. Bitwarden-compatible password manager
> for the operator's everyday vault — browser autofill, mobile app, the
> place that holds the *root token + unseal keys* for HashiCorp Vault.

## Distinct from HashiCorp Vault

The repo has two services with "vault" in the name. Don't confuse them:

| | HashiCorp Vault | Vaultwarden |
|-|----------------|-------------|
| Stack | `vault` | `vaultwarden` |
| Hostname | `vault.int.example.com` | `vaultwarden.int.example.com` |
| Purpose | Service-to-service secrets backbone | Human password vault (browser/mobile) |
| What lives here | API tokens, DB passwords, OIDC client secrets | The operator's personal logins, the Vault unseal keys |
| Clients | Ansible, Terraform, GitLab CI | The operator's browser, phone |
| Backup criticality | Catastrophic — losing it nukes every service | High — losing it locks the operator out of personal accounts |

## Why a dedicated VM

The operator initially considered co-locating Vaultwarden on the
HashiCorp Vault VM. We pushed back and stood up a separate
`Vaultwarden-Server` (10.10.40.70). Reasons captured here so the decision
is durable:

- **Blast radius.** The Vault VM holds plaintext unseal material at
  `/etc/vault.d/unseal.keys` (root:vault, 0640) for the auto-unseal
  helper. Vaultwarden terminates HTTP, parses untrusted input, has had
  CVEs in its admin panel. A compromise of Vaultwarden on the same VM is
  one local-priv-esc away from the Vault root key material.
- **Vault hardening guidance.** Standard practice for Vault is "minimise
  co-tenants on the Vault host." The architecture review treats Vault
  as the trust root; co-locating a public-shaped HTTPS app contradicts
  that.
- **Operational coupling.** Vault has the strictest uptime requirement
  in the estate. Vaultwarden patching/restarts on the same host risks
  collateral.

The cost is one extra VM (2 vCPU / 1 GB / 20 GB). Vaultwarden is a single
Rust binary backed by SQLite — the workload barely registers.

## Architecture

```
[Browser/Mobile]
    │  HTTPS (Let's Encrypt cert)
    ▼
Caddy (Provisioner — 10.10.40.5)
    │  HTTP, internal VLAN
    ▼
Vaultwarden (10.10.40.70:8222)
    │  /data: SQLite + attachments + sends + icons
    ▼
Backup-Server (MinIO via restic, daily 01:10)
```

- TLS terminates at Caddy. Vaultwarden's HTTP listener (port 8222 — chosen
  to avoid 8080/8180/8200 conflicts) is on the internal VLAN only.
- SQLite, not Postgres. Single-binary deployment; no extra moving part.
- Native OIDC (Vaultwarden 1.35.0+) — federated to the Homelab Keycloak
  realm, no oauth2-proxy in front.
- Backup pre-hook takes a `.backup` snapshot of the live SQLite DB before
  restic walks the data dir, avoiding a torn-page risk.

## Prerequisites

- Provisioner VM up (Caddy)
- Backup-Server up (restic target)
- Optional: Keycloak up (for SSO; can be added later via `make
  enable-sso STACK=vaultwarden`)

## Deploy

### Greenfield

```bash
# 1. (Optional) Set SMTP variables in secrets.env so password-reset and
#    SSO-invitation mails work.

# 2. Stand up the VM and configure.
make deploy STACK=vaultwarden
```

The deploy succeeds without `VAULTWARDEN_ADMIN_TOKEN` set — /admin is
disabled in that case, which is the safer steady-state under SSO anyway
(no admin attack surface). The role logs an informational `debug`
message explaining how to enable break-glass admin later.

To enable /admin after the fact:

```bash
# 1. Generate the Argon2 hash. The `vaultwarden hash` binary reads from
#    /dev/tty for the password prompt — a plain `ssh debian@vm 'docker
#    run …'` panics with "No such device or address" because non-
#    interactive SSH has no TTY. Force one with `ssh -t` and `docker -it`:
ssh -t debian@10.10.40.70 \
  'docker run --rm -it vaultwarden/server /vaultwarden hash --preset bitwarden'
#    Type your chosen plaintext when prompted; copy the FULL `$argon2id$…`
#    string it prints. (Or just `ssh debian@10.10.40.70` first, then run
#    the docker command directly on the VM — same result.)

# 2. Add to secrets.env. CRITICAL: every `$` in the hash MUST be doubled
#    to `$$`. There are TWO layers of escaping, but you only need to handle
#    ONE (Make's layer) — the Ansible template handles the second automatically.
#
#    Layer 1 — Make `include` eats bare `$X` as variable references.
#    Layer 2 — Docker Compose v2 env_file also interpolates `$VAR`.
#    The env.j2 template re-escapes `$` → `$$` when writing the .env file,
#    so Compose sees `$$` and collapses it back to the correct single `$`.
#    You only need to double `$` once, here, for Make.
#
#    Drop surrounding quotes too — Make doesn't honor shell quoting.
#
#    What `vaultwarden hash` printed (single $):
#      ADMIN_TOKEN='$argon2id$v=19$m=65540,t=3,p=4$base64salt$base64hash'
#    What you write in secrets.env (every $ doubled, no quotes):
#      VAULTWARDEN_ADMIN_TOKEN=$$argon2id$$v=19$$m=65540,t=3,p=4$$base64salt$$base64hash

# 3. Re-run the role:
make ansible STACK=vaultwarden

# 4. Verify the container actually got the right hash:
ssh debian@10.10.40.70 'docker exec vaultwarden env | grep ADMIN_TOKEN'
#    Expected: ADMIN_TOKEN=$argon2id$v=19$m=...   (single $ everywhere)
#    If you see `rgon2id` or doubled `$$`, the escaping is off.

# 5. At https://vaultwarden.int.example.com/admin, enter the PLAINTEXT
#    password you typed during step 1 — NOT the Argon2 hash.
```

### Brownfield (existing estate)

Same as greenfield — `make deploy STACK=vaultwarden`. Won't disturb any
other stack. Vaultwarden is **not** in the default `STACK=all` sweep
(it is, but it's at the end of `DEPLOYABLE_STACKS`); a manual deploy is
faster and surfaces issues immediately.

## SSO (Phase 1 — native OIDC)

Vaultwarden 1.35.0 (Dec 2025, PR #3899) added first-class OIDC. We use it
directly — no oauth2-proxy gate. Earlier 1.3x tags accept the SSO_* env
vars syntactically but the backend ignores them, so a version bump is the
hard prerequisite for SSO to actually work.

```bash
# Requires: keycloak deployed, KEYCLOAK_CLIENT_SECRET_VAULTWARDEN set in secrets.env
make sync-keycloak-clients          # upsert the vaultwarden client into the homelab realm
make enable-sso STACK=vaultwarden   # flip vaultwarden_oidc_enabled=true and re-render
```

What this does:

- `sync-keycloak-clients` adds the `vaultwarden` client (defined in
  [ansible/roles/keycloak/defaults/main.yml](../../ansible/roles/keycloak/defaults/main.yml))
  with redirect URI `https://vaultwarden.int.example.com/identity/connect/oidc-signin`.
- `enable-sso` sets `vaultwarden_oidc_enabled=true`, re-renders
  `.env` with the SSO_* variables, force-recreates the container.
- First-time SSO login auto-provisions a Vaultwarden account via
  `SSO_SIGNUPS_MATCH_EMAIL=true` (matches by email; existing local
  accounts get federated cleanly).

### Break-glass

If Keycloak is offline:

```bash
make disable-sso STACK=vaultwarden    # falls back to local email/password login
```

The /admin panel (gated by the Argon2 admin token) is unaffected by SSO
state — always reachable at `https://vaultwarden.int.example.com/admin`
as long as the container is up.

## Backups

Wired via the standard `backup_client` role. Daily at **01:10** to
MinIO bucket `stack-vaultwarden`.

Pre-hook (in [stack_vaultwarden/main.yml](../../ansible/inventory/group_vars/stack_vaultwarden/main.yml)):

```sh
sqlite3 /opt/vaultwarden/data/db.sqlite3 \
  ".backup /opt/vaultwarden/backups/db.sqlite3.bak"
```

The `.backup` pragma takes a consistent snapshot without locking writes
for more than a few ms. Without this, restic could capture a half-written
WAL page and produce an unrestorable backup.

Restore:
```bash
# 1. Restic restores /opt/vaultwarden/data → identical state at backup time
# 2. The container picks up the SQLite DB on next start
make ansible STACK=vaultwarden TAGS=compose
```

## Operations

| Task | Command |
|------|---------|
| Re-deploy after a config change | `make ansible STACK=vaultwarden` |
| Bump version | Edit `VAULTWARDEN_VERSION` in [versions.env](../../versions.env), then `make ansible STACK=vaultwarden` |
| Tail logs | `ssh debian@10.10.40.70 docker logs -f vaultwarden` |
| Open admin panel | `https://vaultwarden.int.example.com/admin` (token from `secrets.env`) |
| Force re-pull image | `ssh debian@10.10.40.70 'cd /opt/vaultwarden && docker compose pull && docker compose up -d'` |

## Troubleshooting

| Symptom | Likely cause | Action |
|---------|--------------|--------|
| /admin returns 404 | `VAULTWARDEN_ADMIN_TOKEN` not set in `secrets.env` (deliberate default) | Generate the hash via the `docker run` command above, add to `secrets.env` with `$` → `$$` escaping, re-run `make ansible STACK=vaultwarden` |
| /admin returns 401 with the right plaintext password | Hash got mangled by Make or Docker Compose interpolation | Run `docker exec vaultwarden env \| grep ADMIN_TOKEN`. Expected: `ADMIN_TOKEN=$argon2id$v=19$m=...` (full hash, single `$` everywhere). If truncated (e.g. `=19=65540`) the `$` in `secrets.env` were not doubled — every `$` must be `$$` in `secrets.env`. Re-run `make ansible STACK=vaultwarden`. |
| /admin login form rejects "the token" | You're entering the Argon2 hash | Enter the **plaintext password** you typed during `vaultwarden hash`, not the `$argon2id$…` string. The hash is server-side only. |
| SSO login lands on "no account found" | `vaultwarden_sso_signups_match_email=false` AND no pre-existing Vaultwarden account | Either pre-invite via /admin → Users → Invite, or set `vaultwarden_sso_signups_match_email=true` (default) |
| Mobile clients don't live-sync | `vaultwarden_push_enabled=false` (default) | Optional: register at https://bitwarden.com/host/ and set the two PUSH_INSTALLATION_* vars |
| Caddy 502 from `vaultwarden.int.example.com` | Container not up, or wrong port | `ssh 10.10.40.70 docker ps`; confirm `:8222` is published; check Caddy backend in [stack_provisioner/main.yml](../../ansible/inventory/group_vars/stack_provisioner/main.yml) |

## Related

- [vault-server.md](vault-server.md) — HashiCorp Vault (the *other* vault)
- [vault-pki.md](vault-pki.md) — Internal CA (no Vaultwarden integration today;
  if Caddy moves to Vault ACME for vaultwarden's hostname later, it gates
  on the `internal_ca` task having run on every browsing device)
- [keycloak-server.md](keycloak-server.md) — Identity provider for SSO
- [sso-rollout.md](sso-rollout.md) — Cross-stack SSO rollout sequence
