# Keycloak Server Runbook

Self-hosted Keycloak 26 (Quarkus) running on `Keycloak-Server`
(`10.10.40.60`, VLAN40-SERVERS, stack `keycloak`). Acts as the single OIDC
identity provider for GitLab, Nextcloud, Grafana and the MinIO console.

> Stack files: [terraform/stacks/keycloak](../../terraform/stacks/keycloak/),
> [ansible/roles/keycloak](../../ansible/roles/keycloak/),
> [ansible/inventory/group_vars/stack_keycloak/main.yml](../../ansible/inventory/group_vars/stack_keycloak/main.yml),
> [ansible/playbooks/keycloak.yml](../../ansible/playbooks/keycloak.yml).

---

## The `KC_HOSTNAME` / URL-at-install problem

Keycloak 26 validates `redirect_uri` on every OIDC request against
`KC_HOSTNAME`. Any mismatch — scheme (`http` vs `https`), host, or port —
and Keycloak rejects the request with `Invalid parameter: redirect_uri` and
**no useful log line** on the server side. So, like GitLab's `external_url`,
`KC_HOSTNAME` must be right before the first boot.

This role enforces the URL-before-install contract via **deploy order**.

### Required order for a fresh Keycloak deploy

1. **OPNsense DNS override** — create an `A` record
   `sso.int.example.com → 10.10.40.5` (Unbound Host Overrides, pointing at
   the Caddy server on the Provisioner — NOT the Keycloak VM). See
   [opnsense-dns-setup.md](opnsense-dns-setup.md).
2. **Provisioner stack** must already have the `keycloak` entry in
   `caddy_services` (shipped with this change). Verify:
   ```bash
   curl -sIk https://sso.int.example.com
   # Expect: HTTP/2 502  (Caddy is up, Keycloak backend is not — that's fine)
   ```
   If missing, run `make ansible STACK=provisioner TAGS=caddy` first.
3. **Fill in secrets**. Edit `secrets.env`:
   ```
   KEYCLOAK_ADMIN_USER=admin
   KEYCLOAK_ADMIN_PASSWORD=<at-least-12-chars-strong-password>
   KEYCLOAK_DB_PASSWORD=<random-32-chars>
   KEYCLOAK_CLIENT_SECRET_GITLAB=<openssl rand -base64 32>
   KEYCLOAK_CLIENT_SECRET_NEXTCLOUD=<openssl rand -base64 32>
   KEYCLOAK_CLIENT_SECRET_GRAFANA=<openssl rand -base64 32>
   KEYCLOAK_CLIENT_SECRET_MINIO=<openssl rand -base64 32>
   ```
   Each per-client secret is used twice: once in the realm bootstrap JSON
   (rendered into Keycloak on first boot) and once on the consumer side
   when `make enable-sso STACK=<name>` runs. Same value both places.
4. **Deploy the stack**:
   ```bash
   make deploy STACK=keycloak
   ```
   First install takes 2–3 minutes: Terraform creates the VM, Ansible
   installs Docker, Postgres + Keycloak come up, Keycloak imports
   `homelab-realm.json` and pre-creates the four OIDC clients.
5. **Sanity-check** the admin UI at <https://sso.int.example.com/>.
   Log in with `KEYCLOAK_ADMIN_USER` / `KEYCLOAK_ADMIN_PASSWORD`, switch
   to the `homelab` realm, confirm the four clients exist
   (gitlab / nextcloud / grafana / minio) with the secrets you set.

---

## Architecture

```
User ─HTTPS(443)─► Caddy (10.10.40.5) ─HTTP(8180)─► Keycloak (10.10.40.60)
                    │ wildcard *.int.example.com (LE via Cloudflare DNS-01)
                    │ KC_PROXY_HEADERS=xforwarded (Caddy passes X-Forwarded-*)
                    ▼
                  Keycloak ─TCP(5432)─► Postgres 16 (same VM, same compose)
```

- **TLS** — Caddy on the Provisioner (wildcard Cloudflare cert). Keycloak
  runs HTTP-only behind it. `KC_PROXY_HEADERS=xforwarded` + `KC_HOSTNAME`
  make Keycloak trust Caddy's `X-Forwarded-*` headers so token issuer URLs
  and redirect_uri checks use the public hostname.
- **Persistence** — Postgres 16 in the same compose. Bind-mounted at
  `/opt/keycloak/db` (excluded from Restic; logical dumps go to
  `/opt/keycloak/db-dump` via the backup pre-hook).
- **Realm bootstrap** — `/opt/keycloak/import/homelab-realm.json` is
  imported on first boot via `start --import-realm`. **Subsequent edits to
  the template have no effect on a running Keycloak** — use the admin UI
  or `kcadm.sh` for ongoing changes. The JSON remains the canonical DR
  source (fresh VM, empty DB).

---

## Day-2 operations

### Add a new OIDC client

Two options.

**Option A — add to the Ansible bootstrap (canonical)**. Edit
`ansible/roles/keycloak/defaults/main.yml:keycloak_clients` and add a new
entry. Add the corresponding `KEYCLOAK_CLIENT_SECRET_<NAME>` to
`secrets.env` and `secrets.env.example`. This only takes effect on a
fresh Keycloak — it's essentially DR documentation for running instances.
Still do it, so a rebuild is one-shot.

**Option B — create it in the admin UI now**. Log in, switch to the
`homelab` realm, Clients → Create client. Protocol: OpenID Connect.
Confidential. Paste redirect URIs. Copy the generated secret into
`secrets.env` and whatever consumer role consumes it. **Then do Option A
too** so a rebuild doesn't forget it.

### Rotate a client secret

1. Admin UI → Clients → `<id>` → Credentials → Regenerate.
2. Copy the new value into `secrets.env`.
3. `make enable-sso STACK=<consumer>` to push the new secret to the
   consumer (it's the only change it will see and apply).
4. Update `keycloak_clients` in `defaults/main.yml` *only* if you regenerate
   the bootstrap; the secret there is the one imported on a fresh install.

### Restart Keycloak

```bash
ssh debian@10.10.40.60 'cd /opt/keycloak && sudo docker compose restart keycloak'
```

or re-run Ansible (also idempotent):

```bash
make ansible STACK=keycloak
```

### View logs

```bash
ssh debian@10.10.40.60 'sudo docker logs -f --tail 200 keycloak'
```

---

## Backup / Restore

See the pre-hook in [stack_keycloak/main.yml](../../ansible/inventory/group_vars/stack_keycloak/main.yml):

- **Consistent layer** — `pg_dump` runs as a Restic pre-hook, writing to
  `/opt/keycloak/db-dump/keycloak.sql`. This is the only safe way to back
  up a running Postgres — filesystem snapshots of `/opt/keycloak/db`
  while the cluster is live are not crash-consistent.
- **Filesystem layer** — Restic captures `/opt/keycloak/import` (realm
  JSON, re-renderable but nice to have) and `/opt/keycloak/data` (Keycloak
  runtime artefacts including any manually uploaded themes/SPI jars).
  `/opt/keycloak/db` is excluded.

**Restore**:

1. Provision a fresh Keycloak VM (`make deploy STACK=keycloak`).
2. Stop the stack: `docker compose -f /opt/keycloak/docker-compose.yml stop`.
3. Restore `/opt/keycloak/db-dump/keycloak.sql` from Restic.
4. Drop + recreate the `keycloak` database:
   ```bash
   docker compose up -d db
   docker exec -i keycloak-db psql -U keycloak -d postgres -c 'DROP DATABASE keycloak;'
   docker exec -i keycloak-db psql -U keycloak -d postgres -c 'CREATE DATABASE keycloak;'
   docker exec -i keycloak-db psql -U keycloak -d keycloak < /opt/keycloak/db-dump/keycloak.sql
   docker compose up -d keycloak
   ```
5. All client secrets, users, and realm config are restored.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Every OIDC login dies with `Invalid parameter: redirect_uri` and no Keycloak log | `KC_HOSTNAME` doesn't match what the client requested | Verify `sso.int.example.com` resolves; verify the Caddy route; verify Keycloak env: `docker exec keycloak env \| grep KC_HOSTNAME` |
| Admin console shows "Failed to load resources" | Keycloak not trusting Caddy as a proxy | `KC_PROXY_HEADERS=xforwarded` must be set |
| Login works in admin but `homelab` realm 404s | Realm import never ran — check `docker logs keycloak` for `import ignored`; usually means `--import-realm` was omitted or the file was unreadable to UID 1000 | Verify `/opt/keycloak/import/homelab-realm.json` ownership (`1000:1000`), re-run `make ansible STACK=keycloak` |
| `--import-realm` wiped a live realm | It does not — import is skipped when the realm already exists | Check Postgres is persistent (`/opt/keycloak/db` bind mount intact) |
| Consumer login returns to Keycloak login page in a loop | Cookie domain / trusted proxy mismatch at the consumer side | See [sso-rollout.md](sso-rollout.md) — each consumer has a different fix |
