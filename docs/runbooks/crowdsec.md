# CrowdSec — Edge Intrusion Prevention

CrowdSec gives the homelab a *blocking* layer on top of the *detecting*
Wazuh + Security Onion stack. A central LAPI runs on the Monitoring-Server
(10.10.40.35); every VM ships an agent that streams alerts to it; Caddy
on the Provisioner runs the bouncer plugin that enforces decisions at the
reverse proxy.

## Architecture

```
[Per-VM crowdsec agent] ──alerts──▶ [LAPI: Monitoring-Server :8081]
                                              │
              [cscli bouncers add caddy] ─────┤
                                              │ decisions
[Caddy bouncer plugin] ◀──────────────────────┘
```

- **LAPI** runs as a Docker Compose service alongside Wazuh /
  Prometheus / Loki on the Monitoring-Server (see
  `ansible/roles/monitoring_server/tasks/crowdsec.yml`).
- **Agents** run as the native `crowdsec` apt package on every VM,
  configured by `ansible/roles/crowdsec_agent/`.
- **Caddy bouncer** is built into the Caddy binary at xcaddy time
  (`ansible/roles/caddy/templates/Dockerfile.j2`) and enabled via a
  Caddyfile global block when `crowdsec_caddy_bouncer_key` is set.

## OPNsense firewall — cross-VLAN access

VMs outside VLAN40 (e.g. UniFi on VLAN10) must reach the
LAPI on `10.10.40.35:8081` to register, validate, and stream alerts.
This is a sibling rule to the existing Wazuh (1514) cross-VLAN allow:

| Field | Value |
|-------|-------|
| Interface | Any non-VLAN40 VLAN running an agent |
| Direction | in |
| Action | Pass |
| Protocol | TCP |
| Source | <VLAN net> |
| Destination | 10.10.40.35 |
| Destination port | 8081 |
| Description | CrowdSec LAPI from <VLAN> |

Verify after applying:

```bash
ssh debian@10.10.10.20 'nc -zv 10.10.40.35 8081'  # UniFi (VLAN10)
# Both should report `open`.
```

Without this rule, the agent's `cscli lapi register` step fails with
`i/o timeout` against `10.10.40.35:8081`. VLAN40-resident VMs reach
the LAPI without crossing the firewall and need no rule.

## Debian 13 (trixie) note

CrowdSec's packagecloud apt repo only ships `bullseye` and `bookworm`
suites — no `trixie` yet. The agent role auto-maps trixie → bookworm
in `ansible/roles/crowdsec_agent/tasks/main.yml` (the binary is
statically-linked Go and runs identically on either). Remove the
mapping when upstream adds trixie; until then it's transparent.

## First deploy

```bash
# 1. Deploy / re-deploy the Monitoring-Server — brings up the LAPI,
#    auto-creates per-stack machine credentials, AND installs the agent
#    on the Monitoring-Server itself (the crowdsec_agent role's tag
#    block fires here too because the playbook includes the role).
make ansible STACK=monitoring TAGS=crowdsec

# 2. Capture the bouncer API key (one-shot — do not re-run this step):
ssh debian@10.10.40.35 'sudo cat /opt/monitoring/config/crowdsec/caddy-bouncer.key'

# 3. Save the key in secrets.env:
echo "CROWDSEC_CADDY_BOUNCER_KEY=<paste here>" >> secrets.env

# 4. Re-deploy the Provisioner — Caddy rebuilds the image with the
#    bouncer plugin and starts enforcing decisions.
make ansible STACK=provisioner TAGS=caddy

# 5. Roll the agent out to every other VM. The `crowdsec` tag is bound to a
#    block in roles/crowdsec_agent/, so every other role (common,
#    devstack, …) is skipped — narrow blast radius, one pass per stack.
#
#    STACK=all only covers the deployable set (keycloak/dev/gitlab/
#    nextcloud/unifi/vaultwarden). The explicit-only stacks (provisioner,
#    backup, vault) are excluded from `all` by design — they need their
#    own pass. Monitoring is already covered by step 1.
make ansible STACK=all          TAGS=crowdsec
make ansible STACK=provisioner  TAGS=crowdsec
make ansible STACK=backup       TAGS=crowdsec
make ansible STACK=vault        TAGS=crowdsec
#    security_onion is a manually-provisioned ISO appliance (not Debian);
#    it has no crowdsec_agent in its playbook. Install out of band if needed.
```

## Validation

Trigger a brute-force on `auth.int.example.com` (Keycloak), then:

```bash
# On Monitoring-Server: confirm a decision was issued
ssh debian@10.10.40.35 'docker exec crowdsec cscli decisions list'

# On any client VM: confirm the agent is registered and streaming
ssh debian@<vm> 'sudo cscli lapi status'

# On Provisioner: confirm Caddy is pulling decisions
ssh debian@10.10.40.5 'sudo docker logs caddy 2>&1 | grep -i crowdsec'
```

Then make a request from the offending IP — Caddy returns `403` before
the upstream sees the connection.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---------|--------------|-----|
| `cscli lapi register` times out against `10.10.40.35:8081` | OPNsense rule missing for the agent's VLAN | Add the cross-VLAN rule above |
| `apt update` fails with `does not have a Release file` for `trixie` | CrowdSec repo only ships bookworm/bullseye | Already handled — agent role maps trixie → bookworm automatically |
| `apt update` fails with an unrelated TLS / Release error from a different repo (e.g. k8s) | Pre-existing broken third-party apt source on that host | The agent role scopes its `apt-get update` to the CrowdSec sources file only — but if the repo was configured outside our role, fix it on the host (refresh keyring, drop the stale list file) |
| Agent fails to start with `machine <name> not validated` | New enrolment that never made it through `cscli machines validate` | The role auto-validates via a delegated task; if it didn't run (e.g. `add_host` skipped), `ssh 10.10.40.35 'docker exec crowdsec cscli machines validate <name>'` |
| Agent service comes up but `cscli decisions list` is empty | Expected on a quiet network — try a deliberate brute-force or wait for the community blocklist sync (~10 min after first start) | n/a |
| Caddy unhealthy with `invalid configuration token "<x>"` after a bouncer-version bump | Bouncer plugin Caddyfile schema changed | Compare against the current README of `hslatman/caddy-crowdsec-bouncer`; update [Caddyfile.j2](../../ansible/roles/caddy/templates/Caddyfile.j2) global `crowdsec { … }` block accordingly |
| xcaddy build fails with `<x> undefined (type *bart.Table[T] has no method <y>)` | Bouncer plugin pin too old for current Go module versions | Bump `CROWDSEC_CADDY_BOUNCER_VERSION` in [versions.env](../../versions.env) to the latest tag |

## Operations

| Task | Command |
|------|---------|
| List active bans | `docker exec crowdsec cscli decisions list` |
| Ban an IP manually | `docker exec crowdsec cscli decisions add --ip 1.2.3.4 --duration 24h` |
| Pardon an IP | `docker exec crowdsec cscli decisions delete --ip 1.2.3.4` |
| Validate a new agent | `docker exec crowdsec cscli machines validate <hostname>` |
| Show enrolled agents | `docker exec crowdsec cscli machines list` |
| Refresh community blocklist | `docker exec crowdsec cscli hub upgrade` |
| Tail real-time alerts | `docker exec crowdsec cscli alerts list --since 5m` |

## Files

- `ansible/roles/monitoring_server/tasks/crowdsec.yml`
- `ansible/roles/monitoring_server/templates/docker-compose-monitoring.yml.j2`
  (the `crowdsec:` service block)
- `ansible/roles/crowdsec_agent/` (agent role)
- `ansible/roles/caddy/templates/Dockerfile.j2` (bouncer plugin build)
- `ansible/roles/caddy/templates/Caddyfile.j2` (bouncer enforcement)

## Versions

Pinned in [versions.env](../../versions.env): `CROWDSEC_VERSION` and
`CROWDSEC_CADDY_BOUNCER_VERSION`.
