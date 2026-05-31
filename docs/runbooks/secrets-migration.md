# Secrets Migration: secrets.env → Vault

How to move an already-running homelab off the plaintext `secrets.env` file
and onto Vault as the source of truth — without breaking any existing
stack mid-flight.

## TL;DR

```bash
make deploy-vault                 # provision the VM
make vault-init                   # first-boot init (one-time)
make vault-bootstrap              # policies + approle (idempotent)
make vault-migrate                # push secrets.env → Vault (idempotent)
make vault-token ROLE=infra-readonly   # mint VAULT_TOKEN
# paste output into secrets.env as VAULT_TOKEN=...

# From now on, before any `make` that touches a stack:
eval $(make vault-export)
make ansible STACK=<name>
```

Once verified end-to-end, blank the migrated keys in `secrets.env` —
they're now strictly fallbacks for break-glass.

---

## Why a bridge instead of a refactor

Existing roles read every secret via:

```yaml
# group_vars/all/main.yml
keycloak_db_password: "{{ lookup('env', 'KEYCLOAK_DB_PASSWORD') | default('', true) }}"
```

The migration ships **two** scripts that work with that pattern:

- `scripts/vault-migrate-secrets.sh` — writes `secrets.env` keys into
  canonical Vault paths (one-time push).
- `scripts/vault-export-env.sh` — reads them back and prints
  `export FOO=bar` lines.

`eval $(make vault-export)` populates the current shell so existing
playbooks pick up the same env vars — no role refactor needed. After the
first cutover, individual roles can (optionally) be rewritten to use
`community.hashi_vault.vault_kv2_get` directly; the env-bridge keeps
working forever.

---

## Path layout

| Vault path                | Mapped env vars (subset)                                     |
|---------------------------|--------------------------------------------------------------|
| `secret/infra/minio`      | `MINIO_ROOT_USER`, `MINIO_ROOT_PASSWORD`                     |
| `secret/infra/restic`     | `RESTIC_PASSWORD`                                            |
| `secret/infra/truenas`    | `TRUENAS_API_KEY`                                            |
| `secret/infra/cloudflare` | `CLOUDFLARE_API_TOKEN`                                       |
| `secret/stacks/monitoring`| `WAZUH_*`, `GRAFANA_ADMIN_PASSWORD`, `ALERTMANAGER_WEBHOOK_URL` |
| `secret/stacks/gitlab`    | `GITLAB_ROOT_PASSWORD`                                       |
| `secret/stacks/nextcloud` | `NEXTCLOUD_ADMIN_USER/PASSWORD`, `NEXTCLOUD_DB_PASSWORD`     |
| `secret/stacks/keycloak`  | `KEYCLOAK_ADMIN_*`, `KEYCLOAK_DB_PASSWORD`, all `KEYCLOAK_CLIENT_SECRET_*` |
| `secret/stacks/vault`     | `KEYCLOAK_CLIENT_SECRET_VAULT`                               |

Keys not listed (e.g. one-off operator-only credentials) stay in
`secrets.env` until you decide they belong in Vault.

---

## Step-by-step migration

### 0. Pre-flight

- Vault is deployed (`make deploy-vault`) and unsealed (`make vault-init`
  for first-boot, otherwise `vault status` shows `Sealed: false`).
- Bootstrap has run (`make vault-bootstrap`).
- `vault` CLI is installed locally (the `vault` role installs it on
  every Docker host that becomes a Vault target; on your workstation,
  install from <https://developer.hashicorp.com/vault/install>).

### 1. Push secrets

```bash
# Use the root token for the initial push (only the root token has
# `infra-admin` capabilities until you mint an admin AppRole).
export VAULT_ADDR=https://vault.int.example.com
export VAULT_TOKEN=$(ssh debian@10.10.40.65 "sudo jq -r .root_token /etc/vault.d/init.json")

make vault-migrate
```

Verify a few values:

```bash
vault kv get secret/infra/minio
vault kv get secret/stacks/keycloak
```

The script never deletes from Vault; running it twice with identical
input yields identical results (kv-v2 versions tick up but values
unchanged).

### 2. Mint a long-lived token for daily use

```bash
make vault-token ROLE=infra-readonly
# copy output → secrets.env: VAULT_TOKEN=hvs.<...>
```

Re-mint as the 4 h TTL expires. For unattended runs (CI later), use
AppRole login instead of a static token.

### 3. Cut over a stack

Pick a low-risk stack first — `dev` is good because it has few secrets
and a short feedback loop.

```bash
# Blank-out the secrets you've migrated, in secrets.env, once confirmed in Vault.

# Pull from Vault into the current shell:
eval $(make vault-export)

# Confirm the env vars are populated:
echo "$GRAFANA_ADMIN_PASSWORD"   # should print the migrated value

# Re-run Ansible — it should succeed using Vault-sourced values.
make ansible STACK=dev
```

If the playbook fails, immediately restore the value in `secrets.env`
and re-run. The migration is non-destructive — Vault still has the value
either way.

### 4. Roll the rest

Repeat step 3 for every stack. Suggested order (low → high blast radius):

1. `dev`
2. `monitoring`
3. `unifi`
4. `gitlab`, `nextcloud`
5. `keycloak`  ← do last; it stores the OIDC client secrets all others depend on
8. `provisioner` (Caddy)

### 5. Lock down

After every stack runs cleanly off Vault for a week:

- Replace each migrated value in `secrets.env` with a clearly-fake
  placeholder (e.g. `KEYCLOAK_DB_PASSWORD=___MIGRATED_TO_VAULT___`) so a
  forgotten `unset VAULT_TOKEN` followed by `make ansible` fails loudly
  rather than silently using an old plaintext value.
- Commit `secrets.env.example` updates if the schema changed.
- Consider deleting `secrets.env` entirely and bootstrapping fresh
  shells with `eval $(make vault-export)`.

---

## Rolling back

If a stack misbehaves after migration:

```bash
# 1. Restore the plaintext value in secrets.env
# 2. Confirm shell does NOT have the Vault export overriding it:
unset VAULT_TOKEN
unset KEYCLOAK_DB_PASSWORD   # or whichever key
# 3. Re-run
make ansible STACK=keycloak
```

Vault keeps the migrated value (versioned in kv-v2). Once you fix the
playbook, switch back with `eval $(make vault-export)`.

---

## Native Ansible Vault lookups (optional, future)

The `community.hashi_vault` collection is in
[ansible/requirements.yml](../../ansible/requirements.yml). Roles that
want direct lookups (no env bridge) can use:

```yaml
- name: Read Keycloak DB password from Vault
  set_fact:
    keycloak_db_password: "{{ lookup('community.hashi_vault.vault_kv2_get',
                              path='stacks/keycloak',
                              engine_mount_point='secret').data.db_password }}"
  no_log: true
```

This requires `VAULT_ADDR` and `VAULT_TOKEN` in the Ansible runner's env,
same as the bridge. The advantage is fewer copies of the secret — it
never touches the operator's shell. The downside is one more Vault
round-trip per task.

Don't refactor everything in one PR. Migrate roles one at a time,
preserving the env fallback (`| default(lookup('env', '...'), true)`)
during transition.
