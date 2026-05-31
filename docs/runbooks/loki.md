# Loki — Centralised Logging

Loki + Promtail aggregate all VM logs (system + Docker containers + journald)
into a single Grafana-backed UI on the Monitoring-Server.

## Architecture

```
[Promtail on every VM] ──HTTP push──▶ [Loki on Monitoring-Server :3100]
                                                  │
                                  chunks / index  ▼
                              [TrueNAS NFS /mnt/POOL01/logging]
                                  (UID/GID 1008, owner: logging)

[Grafana datasource] ◀────query────── [Loki :3100]
```

- **Loki** runs as a Docker Compose service on the Monitoring-Server.
  Single-binary mode, filesystem-backed storage. Chunks + index live on
  the TrueNAS NFS share `/mnt/POOL01/logging` so a Monitoring-Server
  rebuild does not lose log history.
- **Promtail** runs as a native systemd service on every VM (mirrors
  the node-exporter pattern). Tails journald, `/var/log/*`, and Docker
  container logs.
- **Grafana** auto-provisions the Loki datasource and a default
  "Loki — Logs Overview" dashboard.

## NFS prerequisite

The TrueNAS share `/mnt/POOL01/logging` must exist with:

- **Owner**: user `logging` (UID 1008, GID 1008)
- **Permissions**: 0755
- **NFS export**: read/write to 10.10.40.35 (Monitoring-Server)
- **Mapall**: optional — Loki writes as UID 1008 already

## OPNsense firewall — cross-VLAN access

Promtail on VMs outside VLAN40 pushes log batches to Loki at
`10.10.40.35:3100`. Equivalent cross-VLAN rules already exist for Wazuh
(1514) and CrowdSec LAPI (8081); add a sibling rule for Loki:

| Field | Value |
|-------|-------|
| Interface | Any non-VLAN40 VLAN running an agent |
| Direction | in |
| Action | Pass |
| Protocol | TCP |
| Source | <VLAN net> |
| Destination | 10.10.40.35 |
| Destination port | 3100 |
| Description | Loki ingest from <VLAN> |

Verify after applying:

```bash
ssh debian@10.10.10.20 'nc -zv 10.10.40.35 3100'  # UniFi (VLAN10)
# Should report `open`.
```

VLAN40-resident VMs (provisioner, dev, backup, gitlab, keycloak,
nextcloud, vault, monitoring) reach Loki without a firewall
hop and need no rule.

## Deploy

The server and clients are tagged separately, so each side can be
rolled out independently with no full reprovision.

### 1. Server side — Loki container on the Monitoring-Server

```bash
# Loki container + Grafana datasource + UFW rule, all in one pass.
make ansible STACK=monitoring TAGS=loki,grafana,firewall
# Or just do a full monitoring run (idempotent, ~3 min):
# make ansible STACK=monitoring
```

What this does:

- Re-renders `/opt/monitoring/docker-compose.yml` with the `loki` service
  block (the compose template is tagged broadly so `loki` triggers it).
- Mounts `10.10.40.11:/mnt/POOL01/logging` at `/mnt/loki` and creates the
  chunk/index/wal sub-dirs as UID/GID 1008.
- Templates the Loki config and brings the container up.
- Re-provisions the Grafana datasource + the `Loki — Logs Overview`
  dashboard (the `grafana` tag covers both).
- Opens UFW port 3100 on the Monitoring-Server (the `firewall` tag).

Validate before moving on:

```bash
ssh debian@10.10.40.35 'curl -sf http://localhost:3100/ready && echo OK'
```

### 2. Client side — Promtail on every VM

`STACK=all` only covers the deployable set; explicit-only stacks need
their own pass (same caveat as the CrowdSec rollout). The `promtail`
tag scopes each run to the Promtail tasks only — every other role on
each host is skipped.

```bash
make ansible STACK=all          TAGS=promtail
make ansible STACK=provisioner  TAGS=promtail
make ansible STACK=backup       TAGS=promtail
make ansible STACK=vault        TAGS=promtail
make ansible STACK=monitoring   TAGS=promtail   # only if you skipped TAGS=loki,grafana above
```

`security_onion` is excluded — it's a manually-provisioned ISO appliance
and `monitoring_client` is not in its playbook.

## Validation

```bash
# On Monitoring-Server
curl -sf http://localhost:3100/ready

# Query from any host (logcli is bundled with Loki)
logcli --addr=http://10.10.40.35:3100 query '{job="systemd-journal"}'

# Or via Grafana → Explore → Loki datasource
```

A failed SSH login on any VM should appear in Loki within ~5s under
`{job="systemd-journal", unit="ssh.service"}`.

```bash
# From any host with `curl`/`logcli`:
curl -s 'http://10.10.40.35:3100/loki/api/v1/labels' | jq
# Should return:
#   {"status":"success","data":["host","stack","job","unit",...]}

# Spot a specific stack:
logcli --addr=http://10.10.40.35:3100 query '{stack="dev"}' --limit 5
```

## Troubleshooting

| Symptom | Likely cause | Fix |
|---------|--------------|-----|
| Loki container restarts with `permission denied` writing chunks | NFS share owner is not 1008:1008, or `/mnt/POOL01/logging` not exported R/W to the Monitoring-Server | Fix on TrueNAS: `chown -R 1008:1008 /mnt/POOL01/logging` and re-check the share's NFS authorised hosts |
| Loki container exits with `error mounting /mnt/loki` | NFS export missing or `nfs-common` not installed | Re-run `make ansible STACK=monitoring TAGS=loki` — the role installs `nfs-common` and adds the fstab entry |
| Promtail fails on VLAN80/VLAN10 with connection timeout to :3100 | OPNsense rule missing for that VLAN | Add the cross-VLAN rule above; verify with `nc -zv 10.10.40.35 3100` |
| Promtail starts but no logs appear in Loki | `external_labels.stack` rendered as `unknown` (host not in any `stack_*` group) | Check `group_names` on that host — it must include exactly one `stack_<name>` group; the dynamic inventory normally provides this |
| `curl /ready` returns `503` for >2 min after start | Loki is still replaying its WAL on first boot — wait | If still 503 after 5 min, check `docker logs loki` for schema errors |

## Retention

Default 30 days, set in
[ansible/roles/monitoring_server/defaults/main.yml](../../ansible/roles/monitoring_server/defaults/main.yml)
via `loki_retention_period: 720h`. The Loki compactor enforces this
against the filesystem chunks — old chunks are deleted, the NFS share
does not need a separate lifecycle rule.

## Files

- `ansible/roles/monitoring_server/tasks/loki.yml`
- `ansible/roles/monitoring_server/templates/loki/loki-config.yml.j2`
- `ansible/roles/monitoring_client/tasks/promtail.yml`
- `ansible/roles/monitoring_client/templates/promtail-config.yml.j2`

## Versions

Pinned in [versions.env](../../versions.env): `LOKI_VERSION` and
`PROMTAIL_VERSION`. They must match — Promtail uses Loki's push API
and breaking changes ship together.
