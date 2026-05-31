# Monitoring Server Runbook

**Stack:** `monitoring` — Monitoring-Server @ 10.10.40.35
**Grafana:** https://grafana.int.example.com (via Caddy on provisioner)
**Prometheus:** https://prometheus.int.example.com (via Caddy on provisioner)
**Wazuh:** https://wazuh.int.example.com (via Caddy on provisioner)
**Alertmanager:** https://alertmanager.int.example.com (via Caddy on provisioner)
**Last updated:** 2026-04-06

---

## Overview

The monitoring stack provides centralized SIEM, metrics collection, alerting, and dashboards for all infrastructure VMs:

```
All stack VMs                           Monitoring-Server (10.10.40.35)
──────────────                          ─────────────────────────────────────────
Node Exporter (:9100) ──────────────►   Prometheus (:9090) ──► Grafana (:3000)
                                                │
cAdvisor (:8080, Docker hosts) ─────►          │──► Alertmanager (:9093)
                                                │         │
Blackbox Exporter (on monitoring) ──►          │         ▼
  probes HTTP/TCP endpoints                     │     Discord/Slack webhook
                                                │
Wazuh Agent ──────────────────────►   Wazuh Manager (:1514)
  logs, FIM, vulnerability data           │
                                          ▼
                                    Wazuh Indexer (:9200)
                                          │
                                          ▼
                                    Wazuh Dashboard (:5601) ──► Grafana
```

### Components

| Component | Version | Port(s) | Purpose |
|-----------|---------|---------|---------|
| **Wazuh Manager** | 4.9.2 | 1514, 1515, 55000, 514/udp | SIEM: agent comms, enrollment, API, syslog |
| **Wazuh Indexer** | 4.9.2 | 9200 | Security event storage (OpenSearch) |
| **Wazuh Dashboard** | 4.9.2 | 5601 (HTTPS) | Security analytics UI |
| **Prometheus** | 2.54.1 | 9090 | Metrics collection and alerting |
| **Grafana** | 11.4.0 | 3000 | Dashboards and visualization |
| **Alertmanager** | 0.27.0 | 9093 | Alert routing to webhooks |
| **Blackbox Exporter** | 0.25.0 | 9115 | HTTP/TCP endpoint probing |

### VM sizing

The monitoring VM is sized to comfortably host the full Wazuh + Prometheus +
Grafana stack including a healthy JVM heap for the Wazuh Indexer.

| Resource | Value |
|----------|-------|
| CPU | 6 vCPU |
| RAM | 16 GB |
| Disk | 100 GB |
| IP | 10.10.40.35 |

Rough per-component RAM budget:

| Component | Typical RAM |
|-----------|-------------|
| Wazuh Indexer (JVM heap `wazuh_indexer_heap`, default 4g) + overhead | ~5 GB |
| Wazuh Manager | ~1 GB |
| Wazuh Dashboard | ~1 GB |
| Prometheus (30d retention, ~10 targets) | 1–2 GB |
| Grafana | ~256 MB |
| Alertmanager + Blackbox + cAdvisor + Node Exporter | ~500 MB |
| OS + Docker + headroom | 1–2 GB |

To tune the indexer heap, edit `wazuh_indexer_heap` in
`ansible/roles/monitoring_server/defaults/main.yml` and re-run with
`TAGS=wazuh`. Follow the ~25% of VM RAM / never above 31g rule.

### Client agents (installed on ALL VMs)

| Component | Version | Port | Purpose |
|-----------|---------|------|---------|
| **Node Exporter** | 1.8.2 | 9100 | System metrics (CPU, RAM, disk, network) |
| **cAdvisor** | 0.49.1 | 8080 | Docker container metrics (Docker hosts only) |
| **Wazuh Agent** | 4.9.2 | — | Log collection, FIM, vulnerability scanning |

### What is monitored

| VM | IP | Node Exporter | cAdvisor | Wazuh Agent | Blackbox Probes |
|----|-----|:---:|:---:|:---:|---|
| Provisioner-Server | 10.10.40.5 | Y | Y | Y | — |
| Backup-Server | 10.10.40.30 | Y | Y | Y | MinIO health |
| Monitoring-Server | 10.10.40.35 | Y | Y | Y | Grafana health |
| Dev-Server | 10.10.40.50 | Y | Y | Y | — |
| GitLab-Server | 10.10.40.40 | Y | — | Y | GitLab readiness |
| Keycloak-Server | 10.10.40.60 | Y | Y | Y | Keycloak health |
| Nextcloud-Server | 10.10.40.45 | Y | Y | Y | Nextcloud status |
| Vault-Server | 10.10.40.65 | Y | — | Y | Vault health |
| Vaultwarden-Server | 10.10.40.70 | Y | Y | Y | Vaultwarden /alive |

### Wazuh SIEM coverage

- **SSH security:** Failed logins, brute force detection, successful logins
- **File integrity:** Monitor critical config dirs on all VMs
- **Vulnerability scanning:** CVE detection on installed packages
- **Rootkit detection:** Periodic system scans
- **Backup monitoring:** Restic/Rclone success and failure events
- **Docker monitoring:** Container crashes, restart loops
- **Firewall:** UFW blocked connections, port scan detection
- **System:** Disk full, OOM killer, NFS mount failures
- **Services:** MinIO errors, Caddy cert issues
- **Package management:** apt install/remove notifications
- **Privilege escalation:** Sudo command usage

### Grafana dashboards (6 pre-provisioned)

1. **Infrastructure Overview** — All VMs at a glance: status, CPU, RAM, disk
2. **Node Exporter / System Metrics** — Per-VM deep dive with variable selector
3. **Docker Container Overview** — Container CPU, memory, network by host
4. **Service Uptime** — Blackbox probe results: availability and response times
5. **Backup Status** — Last backup time, success/failure, snapshot counts
6. **Wazuh Security** — Security events, alerts by severity, failed logins, FIM

---

## Pre-deployment checklist

### 1. Configure secrets

Edit `secrets.env` (or create from `secrets.env.example`) and set:

```bash
WAZUH_API_PASSWORD=your-strong-password
WAZUH_INDEXER_PASSWORD=your-strong-password
GRAFANA_ADMIN_PASSWORD=your-strong-password
ALERTMANAGER_WEBHOOK_URL=https://discord.com/api/webhooks/...  # or Slack URL
```

### 2. Create DNS entries

In OPNsense (or your DNS server), add:

```
monitoring.int.example.com → 10.10.40.35  (direct to the VM)
grafana.int.example.com    → 10.10.40.5   (Caddy on provisioner)
prometheus.int.example.com → 10.10.40.5
alertmanager.int.example.com → 10.10.40.5
wazuh.int.example.com      → 10.10.40.5
```

### 3. Create Discord/Slack webhook

For **Discord**: Server Settings → Integrations → Webhooks → New Webhook → Copy URL
For **Slack**: Create an incoming webhook app → Copy webhook URL

Set the URL in `secrets.env` as `ALERTMANAGER_WEBHOOK_URL`.

---

## Deployment

```bash
# 1. Deploy the monitoring VM (Terraform + Ansible)
make deploy-monitoring

# 2. Apply monitoring_client to all existing VMs (safe — idempotent)
make ansible STACK=all

# 3. Apply monitoring_client to provisioner and backup (explicit stacks)
make ansible STACK=provisioner TAGS=monitoring
make ansible STACK=backup TAGS=monitoring

# 4. Update Caddy to expose monitoring dashboards
make ansible STACK=provisioner TAGS=caddy

# 5. Add monitoring bucket to MinIO
make ansible STACK=backup

# 6. Upload Terraform states
make backup-states-remote

# 7. Verify
curl -s http://10.10.40.35:9090/-/healthy       # Prometheus
curl -s http://10.10.40.35:3000/api/health       # Grafana
curl -sk https://10.10.40.35:5601                # Wazuh Dashboard
curl -s http://10.10.40.35:9093/-/healthy        # Alertmanager
```

---

## Day-to-day operations

### Access dashboards

| Service | Direct URL | Caddy URL | Default credentials |
|---------|-----------|-----------|-------------------|
| Grafana | http://10.10.40.35:3000 | https://grafana.int.example.com | admin / (secrets.env) |
| Prometheus | http://10.10.40.35:9090 | https://prometheus.int.example.com | — (no auth) |
| Alertmanager | http://10.10.40.35:9093 | https://alertmanager.int.example.com | — (no auth) |
| Wazuh Dashboard | https://10.10.40.35:5601 | https://wazuh.int.example.com | admin / (secrets.env) |

### Check Prometheus targets

```bash
# Open in browser
http://10.10.40.35:9090/targets

# Or via API
curl -s http://10.10.40.35:9090/api/v1/targets | python3 -m json.tool | grep -A2 '"health"'
```

### View active alerts

```bash
# In browser
http://10.10.40.35:9093/#/alerts

# Or via API
curl -s http://10.10.40.35:9093/api/v2/alerts | python3 -m json.tool
```

### Check Wazuh agent status on any VM

```bash
ssh debian@10.10.40.50   # dev server example
systemctl status wazuh-agent
/var/ossec/bin/wazuh-control status
```

### Check Node Exporter on any VM

```bash
ssh debian@10.10.40.15
systemctl status node-exporter
curl -s localhost:9100/metrics | head -20
```

### Check cAdvisor on Docker hosts

```bash
ssh debian@10.10.40.15
docker ps | grep cadvisor
curl -s localhost:8080/metrics | head -20
```

### Manually trigger a backup metrics refresh

```bash
ssh debian@10.10.40.15
systemctl start restic-metrics.service
cat /var/lib/node_exporter/textfile_collector/restic_backup.prom
```

---

## Adding monitoring to a new stack

When you create a new VM stack, follow these steps to add full monitoring:

### Step 1 — Add `monitoring_client` to the stack playbook

Edit `ansible/playbooks/<stackname>.yml`:
```yaml
- name: Configure <Name> Server
  hosts: stack_<stackname>
  become: true
  roles:
    - common
    - <main_role>
    - monitoring_client   # ← add this line
    - backup_client
```

### Step 2 — Configure monitoring vars in group_vars

Edit `ansible/inventory/group_vars/stack_<stackname>/main.yml` and add:
```yaml
# ── Monitoring client ──────────────────────────────────────────────────────────
monitoring_has_docker: true/false    # true if VM runs Docker
monitoring_wazuh_groups: "default,<stackname>"
monitoring_fim_extra_paths:
  - /path/to/important/config
monitoring_log_extra_files:
  - { format: "syslog", location: "/var/log/docker.log" }  # if Docker
```

### Step 3 — Update Prometheus scrape targets

Edit `ansible/roles/monitoring_server/defaults/main.yml`:

Add to `node_exporter_targets`:
```yaml
  - { address: "<IP>:9100", labels: { stack: "<stackname>", vm: "<VM-Name>" } }
```

If Docker host, add to `cadvisor_targets`:
```yaml
  - { address: "<IP>:8080", labels: { stack: "<stackname>" } }
```

Add any HTTP/TCP probes to `blackbox_http_targets` or `blackbox_tcp_targets`.

### Step 4 — Apply changes

```bash
# Deploy the new stack normally (includes monitoring_client)
make deploy STACK=<stackname>

# Update Prometheus with new scrape targets
make ansible STACK=monitoring TAGS=prometheus

# Verify the new target appears
curl -s http://10.10.40.35:9090/api/v1/targets | grep <stackname>
```

---

## Re-running monitoring on existing VMs

The monitoring_client role is fully idempotent — safe to rerun:

```bash
# Add/update monitoring on a single existing VM
make ansible STACK=dev TAGS=monitoring

# Update just Node Exporter on all VMs
make ansible STACK=all TAGS=node-exporter

# Update just Wazuh agent config on all VMs
make ansible STACK=all TAGS=wazuh-agent

# Update just cAdvisor on Docker hosts
make ansible STACK=nextcloud TAGS=cadvisor

# Update backup metrics collector
make ansible STACK=all TAGS=backup-metrics

# Update Prometheus configuration
make ansible STACK=monitoring TAGS=prometheus

# Update Grafana dashboards
make ansible STACK=monitoring TAGS=grafana

# Update Wazuh Manager rules
make ansible STACK=monitoring TAGS=wazuh

# Update alert rules and thresholds
make ansible STACK=monitoring TAGS=prometheus

# Full monitoring stack redeploy
make ansible STACK=monitoring
```

---

## Updating configurations

### Adding new Prometheus scrape targets

1. Edit `ansible/roles/monitoring_server/defaults/main.yml`
2. Add target to the appropriate list (`node_exporter_targets`, `cadvisor_targets`, etc.)
3. Apply: `make ansible STACK=monitoring TAGS=prometheus`

### Adding new Grafana dashboards

1. Create a JSON dashboard file in `ansible/roles/monitoring_server/files/grafana-dashboards/`
2. Add the filename to the `loop` list in `ansible/roles/monitoring_server/tasks/grafana.yml`
3. Apply: `make ansible STACK=monitoring TAGS=grafana`

### Adding new Wazuh rules

1. Edit `ansible/roles/monitoring_server/templates/wazuh/local_rules.xml.j2`
2. Use rule IDs in the designated ranges (see comments in the file)
3. Apply: `make ansible STACK=monitoring TAGS=wazuh`

### Changing alert thresholds

1. Edit `ansible/roles/monitoring_server/defaults/main.yml` — adjust `alert_*` variables
2. Apply: `make ansible STACK=monitoring TAGS=prometheus`

### Changing webhook URL

1. Update `ALERTMANAGER_WEBHOOK_URL` in `secrets.env`
2. Apply: `make ansible STACK=monitoring TAGS=prometheus`

---

## Wazuh operations

### View security alerts

```bash
# Via Wazuh Dashboard (browser)
https://wazuh.int.example.com → Security Events

# Via API
curl -sk -u wazuh:$WAZUH_API_PASSWORD \
  https://10.10.40.35:55000/security/events?limit=10 | python3 -m json.tool
```

### View file integrity changes

```bash
# Via Wazuh Dashboard → Integrity Monitoring
# Or filter by rule.groups: syscheck
```

### View vulnerability scan results

```bash
# Via Wazuh Dashboard → Vulnerabilities
# Shows CVEs detected on each agent
```

### List connected agents

```bash
# Via API
curl -sk -u wazuh:$WAZUH_API_PASSWORD \
  https://10.10.40.35:55000/agents?status=active | python3 -m json.tool

# On the monitoring server
ssh debian@10.10.40.35
docker exec wazuh-manager /var/ossec/bin/agent_control -l
```

### Restart a Wazuh agent

```bash
# On the target VM
ssh debian@10.10.40.15
sudo systemctl restart wazuh-agent
```

### Remove a Wazuh agent

```bash
# On the monitoring server — get agent ID first
docker exec wazuh-manager /var/ossec/bin/agent_control -l

# Remove by ID
docker exec wazuh-manager /var/ossec/bin/manage_agents -r <AGENT_ID>
```

---

## Troubleshooting

### Wazuh agent won't connect

```bash
# On the target VM
ssh debian@10.10.40.15

# Check agent status
systemctl status wazuh-agent
journalctl -u wazuh-agent --since "10 minutes ago"

# Verify connectivity to manager
nc -z -w 5 10.10.40.35 1514 && echo "Reachable" || echo "Cannot reach"
nc -z -w 5 10.10.40.35 1515 && echo "Enrollment port reachable" || echo "Cannot reach"

# Check agent config
cat /var/ossec/etc/ossec.conf | grep -A5 '<server>'

# Try re-enrollment
sudo systemctl stop wazuh-agent
sudo rm -f /var/ossec/etc/client.keys
sudo systemctl start wazuh-agent
```

### Node Exporter not responding

```bash
ssh debian@10.10.40.15
systemctl status node-exporter
journalctl -u node-exporter --since "10 minutes ago"

# Check port is listening
ss -tlnp | grep 9100

# Test manually
curl -s localhost:9100/metrics | head
```

### Prometheus target shows as DOWN

```bash
# Check Prometheus targets page
http://10.10.40.35:9090/targets

# Common causes:
# 1. Firewall — check UFW on target VM
ssh debian@<target-ip>
sudo ufw status | grep 9100

# 2. Service not running
systemctl status node-exporter

# 3. Network — test from monitoring server
ssh debian@10.10.40.35
curl -s http://<target-ip>:9100/metrics | head
```

### Grafana datasource errors

```bash
ssh debian@10.10.40.35

# Check Prometheus is running
curl -s http://localhost:9090/-/healthy

# Check Wazuh Indexer for Elasticsearch datasource
curl -sk https://localhost:9200 -u admin:$WAZUH_INDEXER_PASSWORD

# Restart Grafana
docker restart grafana
```

### Alertmanager not sending webhooks

```bash
ssh debian@10.10.40.35

# Check Alertmanager config
docker exec alertmanager cat /etc/alertmanager/alertmanager.yml

# Test webhook manually
curl -X POST "$ALERTMANAGER_WEBHOOK_URL" \
  -H "Content-Type: application/json" \
  -d '{"text": "Test alert from monitoring server"}'

# Check Alertmanager logs
docker logs alertmanager --tail 50
```

### High disk usage on monitoring VM

```bash
ssh debian@10.10.40.35
df -h

# Check Prometheus data size
du -sh /opt/monitoring/prometheus-data

# Check Wazuh Indexer data
du -sh /opt/wazuh/data/wazuh_indexer

# Reduce Prometheus retention
# Edit ansible/roles/monitoring_server/defaults/main.yml:
#   prometheus_retention: "15d"
#   prometheus_retention_size: "15GB"
# Then: make ansible STACK=monitoring TAGS=prometheus
```

### Wazuh Indexer memory issues

```bash
ssh debian@10.10.40.35

# Check container memory
docker stats wazuh-indexer --no-stream

# Restart if OOM
docker restart wazuh-indexer

# If persistent, increase JVM heap via the wazuh_indexer_heap variable in
# ansible/roles/monitoring_server/defaults/main.yml (default: 4g).
# Rule of thumb: ~25% of VM RAM, never above 31g (compressed OOPs).
# Then: make ansible STACK=monitoring TAGS=wazuh
```

### Wazuh containers won't start

```bash
ssh debian@10.10.40.35

# Check status
cd /opt/wazuh && docker compose ps

# Check logs
docker logs wazuh-indexer --tail 50
docker logs wazuh-manager --tail 50
docker logs wazuh-dashboard --tail 50

# Common fix: vm.max_map_count too low
sysctl vm.max_map_count
# Should be 262144; if not:
sudo sysctl -w vm.max_map_count=262144
```

---

## Credential reference

| Secret | Location | Used by |
|--------|----------|---------|
| `WAZUH_API_PASSWORD` | `secrets.env` | Wazuh Manager API, Dashboard |
| `WAZUH_INDEXER_PASSWORD` | `secrets.env` | Wazuh Indexer, Dashboard, Grafana datasource |
| `GRAFANA_ADMIN_PASSWORD` | `secrets.env` | Grafana web UI |
| `ALERTMANAGER_WEBHOOK_URL` | `secrets.env` | Alertmanager → Discord/Slack |

### Changing passwords

1. Update the value in `secrets.env`
2. Apply to monitoring server: `make ansible STACK=monitoring`
3. For Wazuh passwords: also restart Wazuh containers manually:
   ```bash
   ssh debian@10.10.40.35
   cd /opt/wazuh && docker compose down && docker compose up -d
   ```

---

## Port reference

### Monitoring Server (10.10.40.35)

| Port | Protocol | Service | Description |
|------|----------|---------|-------------|
| 1514 | TCP | Wazuh Manager | Agent communication |
| 1515 | TCP | Wazuh Manager | Agent enrollment |
| 514 | UDP | Wazuh Manager | Syslog collection |
| 55000 | TCP | Wazuh Manager | REST API |
| 9200 | TCP | Wazuh Indexer | OpenSearch API |
| 5601 | TCP | Wazuh Dashboard | Web UI (HTTPS) |
| 9090 | TCP | Prometheus | Web UI and API |
| 3000 | TCP | Grafana | Web UI |
| 9093 | TCP | Alertmanager | Web UI and API |
| 9115 | TCP | Blackbox Exporter | Probe endpoint |

### Client VMs (all stacks)

| Port | Protocol | Service | Description |
|------|----------|---------|-------------|
| 9100 | TCP | Node Exporter | System metrics (Prometheus scrape) |
| 8080 | TCP | cAdvisor | Container metrics (Docker hosts only) |

---

## Timer offsets

| Minute | Stack | Purpose |
|--------|-------|---------|
| 00 | provisioner | Restic backup |
| 10 | dev | Restic backup |
| 30 | backup | Restic backup |
| **35** | **monitoring** | **Restic backup** |
| **40+** | *available* | — |

---

## File reference

### New files added

```
terraform/stacks/monitoring/
├── main.tf                                         Terraform: vSphere VM provisioning
├── environments/production.tfvars                  VM sizing (6CPU/16GB/100GB, 10.10.40.35)
└── versions.tf / providers.tf / variables.tf / outputs.tf  (symlinks to _shared/)

ansible/roles/monitoring_server/
├── defaults/main.yml                               Versions, ports, scrape targets, alert thresholds
├── tasks/main.yml                                  Task orchestration
├── tasks/docker.yml                                Docker CE installation
├── tasks/wazuh.yml                                 Wazuh Manager + Indexer + Dashboard (Docker)
├── tasks/prometheus.yml                            Prometheus + Alertmanager (Docker)
├── tasks/grafana.yml                               Grafana with provisioned dashboards
├── tasks/blackbox.yml                              Blackbox Exporter (Docker)
├── tasks/firewall.yml                              UFW rules for all monitoring ports
├── tasks/healthcheck.yml                           Post-deploy verification
├── handlers/main.yml                               Restart handlers
├── templates/docker-compose-wazuh.yml.j2           Wazuh Docker Compose
├── templates/docker-compose-monitoring.yml.j2      Prometheus/Grafana/Alertmanager Compose
├── templates/prometheus.yml.j2                     Prometheus scrape config
├── templates/alert-rules.yml.j2                    Prometheus alert rules
├── templates/alertmanager.yml.j2                   Alertmanager routing (webhook)
├── templates/blackbox.yml.j2                       Blackbox Exporter modules
├── templates/monitoring-server.service.j2          Systemd service wrapper
├── templates/grafana/datasources.yml.j2            Grafana datasource provisioning
├── templates/grafana/dashboards.yml.j2             Grafana dashboard provisioning
├── templates/wazuh/ossec.conf.j2                   Wazuh Manager configuration
├── templates/wazuh/local_rules.xml.j2              Custom Wazuh rules
└── files/grafana-dashboards/                       6 pre-built Grafana dashboards
    ├── infrastructure-overview.json
    ├── node-exporter.json
    ├── docker-overview.json
    ├── service-uptime.json
    ├── backup-status.json
    └── wazuh-security.json

ansible/roles/monitoring_client/
├── defaults/main.yml                               Versions, ports, FIM/log defaults
├── tasks/main.yml                                  Task orchestration
├── tasks/node_exporter.yml                         Node Exporter binary + systemd
├── tasks/cadvisor.yml                              cAdvisor Docker container
├── tasks/wazuh_agent.yml                           Wazuh Agent install + registration
├── tasks/backup_metrics.yml                        Restic metrics for textfile collector
├── tasks/firewall.yml                              UFW rules for exporter ports
├── handlers/main.yml                               Restart handlers
├── templates/node-exporter.service.j2              Node Exporter systemd unit
├── templates/wazuh-agent-ossec.conf.j2             Wazuh Agent configuration
├── templates/restic-metrics.sh.j2                  Restic metrics export script
├── templates/restic-metrics.service.j2             Metrics exporter systemd service
└── templates/restic-metrics.timer.j2               Metrics exporter systemd timer

ansible/playbooks/monitoring.yml                     Monitoring stack playbook
ansible/inventory/group_vars/stack_monitoring/main.yml  Monitoring server variables
docs/runbooks/monitoring-server.md                   This runbook
```

### Modified files

```
infra.env                                            Add MONITORING_SERVER_IP
versions.env                                         Add monitoring tool versions
secrets.env.example                                  Add monitoring secrets template
Makefile                                             deploy-monitoring, destroy-monitoring targets
scripts/lib/common.sh                                monitoring added to VALID_STACKS
ansible/inventory/group_vars/all/main.yml            monitoring_server_ip, versions, credentials
ansible/inventory/group_vars/stack_provisioner/main.yml  Caddy entries + monitoring_client vars
ansible/inventory/group_vars/stack_backup/main.yml   stack-monitoring bucket + monitoring vars
ansible/inventory/group_vars/stack_dev/main.yml      monitoring_client vars
ansible/playbooks/{provisioner,backup,dev}.yml  monitoring_client role added
```
