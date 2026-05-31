# SSO Rollout Runbook

How to turn on Keycloak-backed OIDC login for each consumer in the stack,
starting from the already-running estate (brownfield) or a fresh build
(greenfield). Also covers the fail-back if something breaks.

> See also:
> [keycloak-server.md](keycloak-server.md) — the identity provider itself.
> [gitlab-server.md](gitlab-server.md) — GitLab-specific URL gotchas.

---

## Design principles

1. **OIDC is flag-gated per consumer.** Each role ships with
   `<service>_oidc_enabled: false` as the default. Re-running the role on
   a running consumer never flips auth by accident.
2. **Local admin login always stays working.** We never disable the local
   login form. If Keycloak is down, every admin has a break-glass path:

   | Consumer | Break-glass |
   |---|---|
   | GitLab | `root` + `GITLAB_ROOT_PASSWORD` (or `gitlab-rake gitlab:password:reset[root]` on the VM) |
   | Nextcloud | `admin` + `NEXTCLOUD_ADMIN_PASSWORD`. If the SSO-only button is the only thing on the login screen, append `?direct=1` to the URL |
   | Grafana | `admin` + `GRAFANA_ADMIN_PASSWORD`. Local login form is never disabled by this rollout |
   | MinIO | Console's OIDC button is additive. Root creds still log in via the form |
3. **Per-consumer rollout is a single `make enable-sso` call.** It sets the
   flag and runs only OIDC-tagged Ansible tasks — no Terraform, no
   restart of unrelated services.
4. **Every consumer change is reversible with `make disable-sso`.**
5. **Pre-conditions are explicit, not implicit.** Each step below names
   what has to exist before it; if the pre-condition isn't satisfied the
   `make` target fails fast rather than silently skipping.

---

## Brownfield rollout (infrastructure is already running)

This is the expected path since the stack is live.

### Step 0 — Pre-flight

```bash
# Confirm infra.env has KEYCLOAK_SERVER_IP
grep KEYCLOAK_SERVER_IP infra.env

# Confirm secrets are set
grep -E 'KEYCLOAK_(ADMIN|DB|CLIENT)' secrets.env | awk -F= '$2==""{print "MISSING: "$1; n++} END{exit n>0}'
```

If any client secret is blank, generate:

```bash
openssl rand -base64 32      # paste into the matching KEYCLOAK_CLIENT_SECRET_*
```

### Step 1 — OPNsense DNS + Caddy route

Add a DNS override on OPNsense:

```
sso.int.example.com → 10.10.40.5   (A record, Unbound Host Overrides)
```

Push the Caddy route (already defined in
[stack_provisioner/main.yml](../../ansible/inventory/group_vars/stack_provisioner/main.yml)):

```bash
export CLOUDFLARE_API_TOKEN=...       # wildcard cert renewal
make ansible STACK=provisioner TAGS=caddy
```

Verify:
```bash
curl -sIk https://sso.int.example.com    # expect HTTP/2 502 (Caddy up, KC down)
```

### Step 2 — Deploy Keycloak

```bash
make deploy STACK=keycloak
```

Sanity check: log in at <https://sso.int.example.com> with `admin` + the
password from `secrets.env`, switch to the `homelab` realm, confirm
clients `gitlab`, `nextcloud`, `grafana`, `minio` exist and their
Credentials tab secrets match what's in `secrets.env`.

### Step 3 — Create at least one real user

> **Gotcha.** The bootstrap admin (`KC_BOOTSTRAP_ADMIN_USERNAME/PASSWORD`)
> exists only in Keycloak's own `master` realm. It can log into
> `/admin/` but **cannot** log into any consumer. Consumers authenticate
> against the `homelab` realm, which ships empty. If you try the
> master admin creds on a Nextcloud/GitLab/Grafana login screen you
> will get "Invalid username or password" — that is expected; that user
> simply doesn't exist in `homelab`.

Create the first human user in the `homelab` realm:

1. <https://sso.int.example.com/admin/> → log in as the master `admin`.
2. Top-left realm dropdown → switch from **master** to **homelab**.
3. **Users** → **Add user**. Fill in:
   - Username — this becomes the consumer-side username via
     `preferred_username` (Nextcloud) / `nickname` (Grafana).
   - Email — required for GitLab auto-linking to existing local accounts
     by verified email.
   - First name / Last name — populates Nextcloud display name,
     GitLab full name, Grafana display name.
   - **Email verified = On** — without this some consumers refuse the login.
4. New user → **Credentials** tab → **Set password** →
   **Temporary = Off**. (Leaving Temporary on forces a password reset on
   first login, which `user_oidc` and the Grafana generic OAuth flow
   handle awkwardly — you end up bounced back to the consumer with no
   session. Always set non-temporary for the first test user.)
5. Same user → **Role mapping** → **Assign role**. The bootstrap realm
   seeds three roles:

   | Role     | What it grants on the consumer side |
   |---       |---                                   |
   | `admin`  | Grafana Admin, GitLab admin flag, MinIO `consoleAdmin` |
   | `editor` | Grafana Editor; normal user elsewhere |
   | `viewer` | Grafana Viewer; default for new users with no role |

   The realm default role `viewer` is auto-assigned, so users without
   an explicit mapping still get a usable account — just read-only in
   Grafana.

### Ongoing user provisioning

There's no directory sync in Phase 1. The two supported workflows:

- **Fresh user, SSO-only from day one.** Create in Keycloak admin UI as
  above. User logs into each consumer; the consumer JIT-provisions a
  local account keyed to the OIDC subject on first login. No pre-work on
  the consumer side required.
- **Existing local user, migrating to SSO.** Set the Keycloak user's
  email (and for GitLab, username) to match the local account. On first
  OIDC login:
  - **GitLab** auto-links by verified email
    (`omniauth_auto_link_user=['openid_connect']`). No admin action.
  - **Nextcloud** does *not* auto-link — `user_oidc` creates a separate
    new account. If you need to preserve the old account's files,
    transfer them with `occ files:transfer-ownership <olduser> <newuser>`
    after the SSO user logs in once.
  - **Grafana** auto-links by email if
    `GF_AUTH_GENERIC_OAUTH_ALLOW_ASSIGN_GRAFANA_ADMIN` matches.
  - **MinIO** has no local-user concept that matters for the console —
    new SSO user, attach a policy (see Step 5).

Self-service password reset and account recovery are on — the realm has
`resetPasswordAllowed=true` and the user's email is the reset target.
SMTP for the `homelab` realm is not configured in Phase 1, so resets
go nowhere today; document your own admin-driven reset process until
the realm SMTP block is wired up.

### Step 4 — Enable SSO on one consumer at a time (recommended order)

The Makefile's `SSO_CONSUMERS` ordering puts the lowest-blast-radius
consumers first. Go one at a time; verify login in a private browser
tab between each; make sure local admin still works too.

```bash
# 1. MinIO — STS only (no browser button; see "MinIO console SSO" below).
#    Skipped by `make enable-sso STACK=all`; run explicitly if you want it.
# make enable-sso STACK=backup

# 2. Grafana — admin fallback still works via the form.
make enable-sso STACK=monitoring
# Test: open https://grafana.int.example.com, click "Homelab SSO"
#       then open another tab and log in as admin (form still present).

# 3. Nextcloud — users visible. user_oidc is additive: the login page
#    still shows the local form alongside the new OIDC button. If a bad
#    config were to hide the form, append ?direct=1 to force it.
make enable-sso STACK=nextcloud
# Test: https://nextcloud.int.example.com, "Login with Homelab SSO"
#       ?direct=1 if the OIDC button is the only option visible

# 4. GitLab — daily driver. Leave until last. root + password still works.
make enable-sso STACK=gitlab
# Test: https://gitlab.int.example.com, "Sign in with Homelab SSO"
#       then /users/sign_in for local root login fallback

# 5. Vaultwarden — human password manager (NOT HashiCorp Vault).
#    Native OIDC since Vaultwarden 1.32 — no oauth2-proxy gate.
#    First-time SSO login auto-provisions a Vaultwarden account by email
#    (sso_signups_match_email=true). Pre-existing local accounts get
#    federated cleanly. Break-glass: /admin panel (Argon2 admin token)
#    is unaffected by SSO state.
make enable-sso STACK=vaultwarden
# Test: https://vaultwarden.int.example.com, "Log in with SSO"
#       Admin panel: /admin (token from secrets.env) always available.

# 6. (Security Onion SOC is INTENTIONALLY not on this list.)
#    SO 2.4 OIDC is a Pro-licensed feature gated by SO's license server
#    (`'odc' in features`). Community edition silently no-ops on the
#    OIDC config. SOC stays on local email/password auth. See
#    docs/runbooks/security-onion-server.md §"Phase 4 — SSO" for the
#    full investigation and the fields to flip if a Pro license is ever
#    applied.
```

Or — once you've tested the flow on one consumer — do the rest in a single
call:

```bash
make enable-sso STACK=all      # iterates SSO_CONSUMERS in safe order
```

### Step 5 — User mapping

First-time OIDC login behaviour varies per consumer:

- **GitLab** — `omniauth_auto_link_user=['openid_connect']` in
  [gitlab.rb.j2](../../ansible/roles/gitlab/templates/gitlab.rb.j2)
  auto-links to an existing local account by verified email. New users
  are created but **blocked** until a GitLab admin approves them
  (`omniauth_block_auto_created_users=true`). Approve in
  Admin → Users → Pending.
- **Nextcloud** — `user_oidc` creates a new local Nextcloud user on first
  login. To migrate existing accounts: use the same username in Keycloak
  that the user has locally. `--unique-uid=1` in the provider config keys
  on a hash of the IdP subject, so usernames don't collide across IdPs
  later.
- **Grafana** — `GF_AUTH_GENERIC_OAUTH_ALLOW_SIGN_UP=true` auto-provisions
  new users. Role is derived from `role_attribute_path`: realm role
  `admin` → Grafana Admin; `editor` → Editor; else Viewer.
- **MinIO** — new SSO users land with **no IAM policy attached** and will
  see zero buckets. Attach a policy before handing out access:
  ```bash
  docker exec -it minio mc alias set local http://localhost:9000 minioadmin <root-password>
  docker exec -it minio mc admin policy attach local readwrite --user=<sub-claim-or-preferred-username>
  ```

---

## MinIO console SSO — what works and what doesn't

Open-source MinIO `RELEASE.2025-xx` and later **removed the "Login with
&lt;provider&gt;" button from the web console login page**. The
`/api/v1/login` endpoint now hard-codes `loginStrategy:"form"` with
`redirectRules:null` regardless of OIDC configuration — the interactive
console SSO UI moved to the paid Enterprise Object Store product.

What `make enable-sso STACK=backup` actually does today:

- ✓ Registers Keycloak as a named OIDC provider (`keycloak`) via
  `mc idp openid add`. MinIO accepts Keycloak-issued JWTs via the STS
  `AssumeRoleWithWebIdentity` API.
- ✓ Programmatic users (SDKs, `mc --sts-endpoint`, OIDC-aware Restic
  wrappers) can auth with SSO against that endpoint.
- ✗ **No clickable SSO button appears on <https://minio.int.example.com>.**
  Interactive console login stays on `MINIO_ROOT_USER` /
  `MINIO_ROOT_PASSWORD` (or on a local user created via
  `mc admin user add`).

Because the web experience doesn't change, `backup` is intentionally
excluded from `SSO_CONSUMERS` — `make enable-sso STACK=all` skips it.
Run it explicitly if you want the STS integration:

```bash
make enable-sso STACK=backup
```

**Phase 2 answer**: `make enable-forward-auth SERVICE=minio` puts
oauth2-proxy in front of the MinIO console via Caddy, giving you the
browser SSO experience the OSS console dropped. See
[oauth2-proxy.md](oauth2-proxy.md) for the full Phase 2 runbook.

---

## What this does NOT cover (yet — Phase 3+)

Phase 2 (oauth2-proxy + Caddy forward_auth) landed alongside Phase 1
and covers Prometheus, Alertmanager, and the MinIO browser-SSO gap.
See [oauth2-proxy.md](oauth2-proxy.md) for the per-service enable/disable
flow, the list of covered services, and the kill-switch for when Keycloak
itself is down.

Still open:
- **Wazuh Dashboard** OIDC via the OpenSearch Dashboards SAML plugin.
- **UniFi OS Server** does not support external OIDC and is out of scope.

---

## Greenfield rollout (no stacks deployed yet)

The `DEPLOYABLE_STACKS` order in
[scripts/lib/common.sh](../../scripts/lib/common.sh) already puts Keycloak
first so `make deploy STACK=all` brings it up before the consumers. But
consumer OIDC flags default to `false`, so those stacks finish deploying
with *local-auth only* just like today. Turn OIDC on after the deploy:

```bash
# 1. Bootstrap
make deploy-provisioner
make deploy-backup
make deploy-monitoring

# 2. DNS + Caddy (sso.int.example.com on OPNsense, CLOUDFLARE_API_TOKEN set)
make ansible STACK=provisioner TAGS=caddy

# 3. All app stacks — keycloak first, then the rest
make deploy STACK=all

# 4. Same SSO rollout as brownfield (Step 3 onwards above)
make enable-sso STACK=all
```

---

## Fail-back

If a consumer breaks after `enable-sso`:

```bash
make disable-sso STACK=<name>
```

This flips the flag to `false` and re-runs the same `oidc`-tagged tasks:
the OIDC env vars / gitlab.rb omniauth block are removed on the next
render, the container (or `gitlab-ctl reconfigure`) picks it up, and the
consumer goes back to local-auth only. Keycloak itself is untouched — the
`homelab` realm, clients, and users all survive.

If Keycloak itself is broken and you can't even log into it to fix a
misconfigured client:

```bash
# Per-consumer break-glass first (see table at top) so users aren't locked out.
make disable-sso STACK=all

# Then recover Keycloak (see keycloak-server.md restore procedure).
```

