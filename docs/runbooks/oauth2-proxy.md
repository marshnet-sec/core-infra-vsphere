# oauth2-proxy Runbook (Phase 2 SSO)

Phase 2 puts **oauth2-proxy** in front of every upstream that doesn't
speak OIDC natively, so human users can't reach Prometheus / Alertmanager /
the MinIO console without first authenticating against Keycloak. Phase 1
(native OIDC in GitLab / Nextcloud / Grafana / MinIO STS) continues to
work unchanged — Phase 2 is **additive**.

> Design context: [sso-rollout.md](sso-rollout.md) — the broader SSO
> rollout runbook, including Phase 1. Read that first.

---

## Design at a glance

```
Browser ─HTTPS(443)─► Caddy (Provisioner, 10.10.40.5)
                       │
                       │ If the host is in forward_auth_services:
                       │   reverse_proxy → http://oauth2-proxy-<svc>:4180
                       │ Otherwise:
                       │   reverse_proxy → the real upstream directly
                       ▼
                     oauth2-proxy-<svc>  (own container, own port, own cookie)
                       │ /oauth2/auth?…
                       │   401 → 302 to Keycloak
                       │   202 → proxy to upstream
                       ▼
                     Keycloak (10.10.40.60)
                       │ Authorisation Code + PKCE
                       │ JWT issued with `openid email profile`
                       ▼
                     back to oauth2-proxy ─► sets session cookie
                                             proxies to upstream
```

### Why per-service (not shared)

- **One Keycloak client per service.** `oauth2-proxy-prometheus`,
  `oauth2-proxy-alertmanager`, … each with a unique `client_id` and a
  unique `redirect_uri` pinned to the exact FQDN. No wildcard redirect
  URIs. A leaked client secret compromises **exactly one** service.
- **One oauth2-proxy container per service.** Ports 4189 / 4190 / …
  Unique `container_name`, unique `--cookie-name=_oauth2_proxy_<svc>`.
  A misconfiguration in one container cannot pass session cookies into
  another.
- **Cookie domain = exact FQDN.** Not `.int.example.com` wildcard. So
  `prometheus.int.example.com`'s session cookie is never sent to
  `alertmanager.int.example.com`.

### What's behind oauth2-proxy (Phase 2 scope)

| Service | Domain | Upstream | oauth2-proxy port | Keycloak client |
|---|---|---|---|---|
| prometheus | prometheus.int.example.com | 10.10.40.35:9090 | 4189 | oauth2-proxy-prometheus |
| alertmanager | alertmanager.int.example.com | 10.10.40.35:9093 | 4190 | oauth2-proxy-alertmanager |
| minio | minio.int.example.com | 10.10.40.30:9001 | 4191 | oauth2-proxy-minio |

### What's explicitly NOT covered

- **Grafana / GitLab / Nextcloud / MinIO STS** — these speak OIDC
  natively (Phase 1); they don't need oauth2-proxy in front.
- **Wazuh Dashboard** — planned for Phase 3 via OpenSearch Dashboards'
  SAML plugin.
- **UniFi OS Server** — no external auth support; out of scope.
- **Security Onion SOC** — has its own login and OIDC is Pro-licensed;
  see [security-onion-server.md](security-onion-server.md).

### API / scrape endpoints stay reachable

Prometheus exposes federation and health endpoints that the
Monitoring-Server must reach without a browser cookie. The role ships
`--skip-auth-regex=^/api/` on every oauth2-proxy, plus per-service
extras (`^/metrics$`, `^/-/` for Prometheus) so scraping and
self-monitoring keep working — see `oauth2_proxy_skip_auth_extra` in the
role defaults.

---

## Prerequisites

These must be in place before **any** `make enable-forward-auth`:

1. **Keycloak is deployed and the `homelab` realm is up.**
   Confirm: <https://sso.int.example.com/realms/homelab/.well-known/openid-configuration>
   returns HTTP 200.
2. **Phase 2 Keycloak clients exist.** A fresh `make deploy STACK=keycloak`
   picks them up from `homelab-realm.json`. For an **already-running**
   Keycloak that predates Phase 2, you have two options:
   - **(Preferred) `make sync-keycloak-clients`** — runs `kcadm.sh`
     against the live Keycloak and upserts every entry in
     `keycloak_clients` into the `homelab` realm. Idempotent:
     already-existing clients get their secret + redirect URIs refreshed
     from `secrets.env`; new ones are created. Does NOT touch users,
     manually-added clients, or realm config. This is the brownfield
     path and the one you want.
   - (Manual alternative) Admin UI → `homelab` realm → Clients →
     Create client. Client ID: `oauth2-proxy-<svc>`. Type: OpenID
     Connect. Client authentication: **On**. Root URL:
     `https://<svc>.int.example.com`. Valid redirect URIs:
     `https://<svc>.int.example.com/oauth2/callback` (no wildcards).
     Web origins: `+`. Save → Credentials tab → copy into
     `KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_<SVC>` in `secrets.env`.
   - (Nuclear alternative) `make destroy STACK=keycloak && make
     deploy STACK=keycloak`. Realm JSON import picks everything up on
     fresh boot, but wipes every user you've created.
3. **Per-service Keycloak client secret is in `secrets.env`:**
   `KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_<SVC>` set to the same value
   you pasted into Keycloak's Credentials tab. Generate with:
   ```bash
   openssl rand -base64 32
   ```
4. **The Caddy `svc.int.example.com` entry already exists.** Phase 2
   re-routes that existing Caddy entry through oauth2-proxy — it does
   NOT create new Caddy routes. If a service isn't reachable via Caddy
   in the first place, Phase 2 can't gate it.

---

## Turning a service on

```bash
make enable-forward-auth SERVICE=prometheus
```

What this runs:

1. `scripts/forward-auth-toggle.py enable prometheus` appends `prometheus`
   to `forward_auth_services` in
   [ansible/inventory/group_vars/stack_provisioner/forward_auth.yml](../../ansible/inventory/group_vars/stack_provisioner/forward_auth.yml).
2. `scripts/deploy.sh --stack provisioner --ansible-only` re-runs
   Ansible on the Provisioner **with `TAGS=forward_auth`** — so only the
   tasks that actually need to change run (kill-switch check +
   Cloudflare token preflight + Caddyfile render + the oauth2_proxy
   orchestrator steps). The rest of the provisioner play (Docker
   install, monitoring_client, backup_client, etc.) is skipped. Three
   things change:
   - Caddy's Caddyfile is re-rendered with a `forward_auth`-style
     reverse_proxy sending `prometheus.int.example.com` traffic to the
     `oauth2-proxy-prometheus` container instead of directly to `:9090`.
   - `oauth2_proxy` role brings up a new `oauth2-proxy-prometheus`
     container on the `caddy-network` with the per-service config.
   - Cookie secret is generated at
     `/etc/oauth2-proxy/prometheus.cookie-secret` (0600, root-owned) if
     it didn't already exist.
3. Caddy is reloaded (handler).

### Verify

```bash
# From anywhere that can resolve the internal DNS:
curl -sI https://prometheus.int.example.com
# Expect: HTTP/2 302  (redirect to Keycloak) when you're not logged in.

# On the Provisioner:
docker ps --filter name=oauth2-proxy
docker exec oauth2-proxy-prometheus wget -qO- http://localhost:4189/ping
# Expect: <empty 200>
```

Open the service in a browser. You should be bounced to the Keycloak
login screen; after login, land on the service with a valid session.

### Turn on everything at once (after one has been validated)

```bash
make enable-forward-auth SERVICE=all
```

Enables every Phase 2 service in a single Ansible run. Fails fast if
any enabled service has a blank `KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_*`
in `secrets.env` — the role's pre-flight `assert` catches that before
Caddy is touched.

---

## Turning a service off

```bash
make disable-forward-auth SERVICE=prometheus
```

Removes `prometheus` from `forward_auth_services`, re-renders Caddy
(which goes back to talking directly to `10.10.40.35:9090`), and
`--remove-orphans` on `docker compose up -d` destroys the
`oauth2-proxy-prometheus` container. The cookie secret at
`/etc/oauth2-proxy/prometheus.cookie-secret` stays (deleting it would
invalidate any still-active session if you later re-enable).

### Emergency — kill switch

If Keycloak is down and users can't log into any Phase 2 service, the
cleanest recovery is:

```bash
# Open ansible/inventory/group_vars/stack_provisioner/forward_auth.yml
# and set:
oauth2_proxy_enabled: false

# Then:
make ansible STACK=provisioner
```

This path is deliberately **not** a make target — it's a manual edit so
it can't be triggered accidentally. The `pre_tasks` block in
[provisioner.yml](../../ansible/playbooks/provisioner.yml) zeroes out
`forward_auth_services` before any role renders its templates, so:

- Every oauth2-proxy container is torn down (`docker compose down
  --remove-orphans`).
- Every forward_auth route in the Caddyfile vanishes on the next
  render.
- Upstream services are directly reachable again via Caddy (pre-Phase-2
  state).

Flip the switch back to `true` and re-run Ansible to restore.

---

## Rotate a client secret

Per-service, one at a time:

```bash
# 1. Keycloak admin UI → homelab realm → Clients → oauth2-proxy-prometheus
#    → Credentials → Regenerate. Copy the new value.
# 2. Update secrets.env:
KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_PROMETHEUS=<new value>
# 3. Apply:
make enable-forward-auth SERVICE=prometheus
```

`make enable-forward-auth` on an already-enabled service is a no-op at
the state-file layer (no change to `forward_auth_services`) but still
re-renders the compose, which picks up the new `OAUTH2_PROXY_CLIENT_SECRET`
env var and the handler re-creates the container. Every active user
session for that service is invalidated and users are re-prompted.

Other services are unaffected — the blast radius is exactly one
container.

## Rotate a cookie secret

Cookie secrets live on-device, one file per service. Rotating one
invalidates every session for that service (users are re-prompted to
log in) without affecting other services:

```bash
ssh debian@10.10.40.5 'sudo shred -u /etc/oauth2-proxy/prometheus.cookie-secret'
make ansible STACK=provisioner
```

The role sees the missing file and generates a fresh one, then the
handler re-creates the container.

---

## Identity pass-through

oauth2-proxy replaces *browser* authentication — the upstream receives
proxied HTTP requests after the Keycloak check passes. There is no
username relationship between Keycloak and the upstream: the only
requirement is a valid user in the Keycloak `homelab` realm.

The bearer token is forwarded upstream (`--pass-authorization-header`,
`--set-authorization-header`). Upstreams that understand
`Authorization: Bearer <jwt>` get identity info for free; ones that
ignore it are unaffected.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| No Keycloak SSO screen — goes straight to the service | oauth2-proxy container not running or Caddyfile not updated | Run `docker ps \| grep oauth2-proxy-<svc>` on the Provisioner. If missing, run `make enable-forward-auth SERVICE=<svc>` after setting the secret in secrets.env |
| `make enable-forward-auth` fails "secret not set" before Ansible runs | `KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_<SVC>` blank in secrets.env | `openssl rand -base64 32` → paste same value into secrets.env AND Keycloak Credentials tab |
| Browser redirects to Keycloak, Keycloak shows "Invalid parameter: redirect_uri" | oauth2-proxy's `--redirect-url` doesn't match Keycloak's Valid Redirect URIs list | Both sides must be `https://<svc>.int.example.com/oauth2/callback` exactly (no trailing slash, no wildcard, no port). Re-check in the Keycloak admin UI |
| Keycloak accepts login but oauth2-proxy shows "invalid_client" | `KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_<SVC>` doesn't match Keycloak's Credentials tab | Copy the Credentials tab value verbatim into `secrets.env`, `make enable-forward-auth SERVICE=<svc>` |
| Infinite redirect loop between oauth2-proxy and Keycloak | Cookie can't be stored (Secure flag + http) OR cookie-domain wrong | Confirm you're hitting `https://…` not `http://…`. Check `docker logs oauth2-proxy-<svc>` for a "cookie domain doesn't match request" warning |
| Prometheus self-scrape fails after enable | `/metrics` needs bypass | `oauth2_proxy_skip_auth_extra.prometheus` ships with `^/metrics$` and `^/-/`; confirm role defaults weren't edited |
| Service is in forward_auth_services but Caddy still talks directly | Caddy container didn't reload | Handler should have fired; confirm with `ssh debian@10.10.40.5 'sudo docker exec caddy caddy reload --config /etc/caddy/Caddyfile'` |
| oauth2-proxy container up, but Caddy says "no such host oauth2-proxy-<svc>" | oauth2-proxy container isn't on the `caddy-network` | Role always joins it; confirm `docker network inspect caddy-network` lists the container. If not, `make ansible STACK=provisioner` |

### Diagnose "SSO not appearing" — quick checks

```bash
# 1. What does the Makefile think is enabled?
make list-forward-auth

# 2. Is the oauth2-proxy container actually running?
docker ps --filter name=oauth2-proxy

# 3. Is Caddy routing to oauth2-proxy or directly to the backend?
docker exec caddy cat /etc/caddy/Caddyfile | grep -A6 prometheus
# Should show: reverse_proxy http://oauth2-proxy-prometheus:4189
# If it shows the backend IP directly: Ansible hasn't run yet or the Caddyfile is stale.
# Fix: make enable-forward-auth SERVICE=prometheus

# 4. Is oauth2-proxy healthy?
docker exec oauth2-proxy-prometheus wget -qO- http://localhost:4189/ping
# Expect: OK

# 5. Is Keycloak reachable from the oauth2-proxy container?
docker exec oauth2-proxy-prometheus wget -qO- http://sso.int.example.com/realms/homelab/.well-known/openid-configuration | head -1
# Expect: {"issuer":...}
```

---

## Adding a new service

Say you want to add `whatever.int.example.com` to Phase 2:

1. **Role catalog** — add an entry to `oauth2_proxy_catalog` in
   [defaults/main.yml](../../ansible/roles/oauth2_proxy/defaults/main.yml)
   with a unique port (next free after 4191), the upstream URL, the
   FQDN, and the matching `client_id`/`client_secret` variables.
2. **Keycloak client** — add an entry to `keycloak_clients` in
   [keycloak defaults](../../ansible/roles/keycloak/defaults/main.yml).
   This only matters for fresh deploys; for a running Keycloak, create
   the client in the admin UI too.
3. **Secret** — add `KEYCLOAK_CLIENT_SECRET_OAUTH2_PROXY_<NAME>` to
   `secrets.env`, `secrets.env.example`, and the env-lookup in
   `group_vars/all/main.yml`.
4. **Valid-service allowlist** — add the service name to
   `VALID_SERVICES` in [scripts/forward-auth-toggle.py](../../scripts/forward-auth-toggle.py)
   so the Makefile targets accept it.
5. **Help text** — extend the service list in `make help`.

Then `make enable-forward-auth SERVICE=<name>` as usual.

---

## Security notes

- **Cookie scope is FQDN-strict.** A cookie for `prometheus.int.example.com`
  is literally unusable against `alertmanager.int.example.com` — the
  browser won't even send it. No amount of session-fixation on one
  service grants access to another.
- **Client secrets are one-per-service, rotatable independently.** The
  Keycloak `events` log in the admin UI shows which `client_id`
  authenticated each login, so you can audit per-upstream.
- **The bearer token is forwarded upstream** (`--pass-authorization-header`,
  `--set-authorization-header`). Upstreams that understand
  `Authorization: Bearer <jwt>` get identity info for free; ones
  that ignore it are unaffected.
- **Scrape/health paths are explicitly un-gated** (`^/api/`, `^/metrics$`,
  `^/-/`) so the Monitoring-Server can scrape Prometheus and check its
  own health. This is a deliberate tradeoff — those paths are reachable
  only from the internal network in the first place.
- **Cookie secrets never leave the Provisioner.** They live in
  `/etc/oauth2-proxy/` with mode 0600 and aren't backed up by the
  backup_client role (they're cheap to regenerate — doing so just
  forces a re-login).
- **The oauth2-proxy listening port is bound to 127.0.0.1 on the host.**
  External traffic only reaches oauth2-proxy through Caddy. This
  removes an entire class of "what if someone hits oauth2-proxy
  directly" concerns.
