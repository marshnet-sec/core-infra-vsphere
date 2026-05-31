# Security Onion Server Runbook

**Stack:** `security_onion` — Security-Onion @ `{{ security_onion_ip }}` (default `10.10.40.55`)
**Distribution:** Security Onion 2.4 (Oracle Linux 9 base)
**Method:** Manual ISO install (no Terraform — the SO ISO is the OS and is not cloud-init-compatible). Post-install hardening + integration via Ansible.
**SOC UI:** https://securityonion.int.example.com (via Caddy on the Provisioner)
**Companion doc:** [security-onion-network-setup.md](security-onion-network-setup.md) — OPNsense/ESXi/Cisco plumbing for the sensor feed
**Last updated:** 2026-04-24

---

## Why this runbook exists

Security Onion ships as a fixed Oracle Linux 9 appliance ISO with its own `so-setup` installer. It cannot be layered onto the Debian 13 `ubuntu-24.04`-style Packer template the other stacks clone, so there is no `terraform/stacks/security_onion/` — this stack follows the same **"ISO install + post-config playbook"** shape as the `truenas` stack (manual install, then a post-config playbook).

---

## What Security Onion gives you, and how it fits

| Role | Who does it today | What SO adds |
|---|---|---|
| SIEM (host logs, FIM, auth, vulnerability) | Wazuh on Monitoring-Server | unchanged — Wazuh remains the host SIEM |
| Metrics / dashboards | Prometheus + Grafana | unchanged |
| Reverse proxy + TLS | Caddy on Provisioner | adds `securityonion.int.example.com` route |
| IDS on the WAN edge | Suricata on OPNsense | unchanged — OPNsense keeps WAN-edge IDS |
| **Network IDS on inter-VLAN traffic** | — (new) | Suricata + Zeek + Stenographer looking at *all* vSwitch traffic |
| **PCAP retention + protocol logs** | — (new) | Stenographer + Zeek logs in SO's OpenSearch |
| **Security analytics / hunting UI** | — (new) | SOC, Kibana (Dashboards), Hunt, Cases, Playbook |
| SSO | Keycloak (Phase 1) | **Not for SOC** — SO 2.4 OIDC is Pro-licensed. SOC stays on local auth. See Phase 4 for the full investigation. |

**Key intent:** SO is the *network* analyst pane of glass; Wazuh remains the *host* security pane of glass. The two do not conflict and are intentionally kept separate. SO's own host (this VM) is monitored by Wazuh like every other host.

---

## Architecture

```
                       VLAN 40 (SERVERS)                                VM-NETWORK-MONITOR
                       10.10.40.0/24                                    (promisc, VLAN 4095)
 ┌────────────────────────────────────────────────────┐          ┌──────────────────────────┐
 │  Monitoring-Server (10.10.40.35)                   │          │  All inter-VLAN traffic  │
 │  - Wazuh Manager :1514  ◄── agent on SO host       │          │  mirrored into SO        │
 │  - Prometheus :9090                                │          │  sensor NIC (no IP)      │
 │  - Grafana :3000                                   │          └────────────┬─────────────┘
 └───────────────────┬────────────────────────────────┘                       │
                     │                                                        │
                     │ Wazuh agent, Node Exporter (:9100)                     │
                     ▼                                                        ▼
 ┌─────────────────────────────────────────────────────────────────────────────────────┐
 │  Security-Onion (10.10.40.55)                                                        │
 │  ┌────────────────────────────────────────────┐   ┌─────────────────────────────┐   │
 │  │  MGMT NIC (ens192) — VLAN 40 access         │   │  SENSOR NIC (ens224) —     │   │
 │  │  - SOC UI :443                              │   │  VM-NETWORK-MONITOR        │   │
 │  │  - OpenSearch :9200 (local)                 │   │  (promiscuous, VGT 4095)   │   │
 │  │  - Salt minion/master (internal)            │   │  - Suricata (IDS alerts)    │   │
 │  │  - Elastic Agent / Fleet                    │   │  - Zeek (protocol logs)     │   │
 │  │  - Wazuh agent → 10.10.40.35:1514           │   │  - Stenographer (full PCAP) │   │
 │  │  - node_exporter :9100                      │   │  NO IP ADDRESS              │   │
 │  └────────────────────────────────────────────┘   └─────────────────────────────┘   │
 └─────────────────────────────────────────────────────────────────────────────────────┘
                     ▲
                     │ Caddy reverse proxy (TLS via Cloudflare wildcard)
                     │
 ┌───────────────────┴────────────────────────────────┐
 │  Provisioner (Caddy) — securityonion.int.example.com │
 └──────────────────────────────────────────────────────┘
```

See [security-onion-network-setup.md](security-onion-network-setup.md) for how the sensor NIC is wired.

---

## VM sizing

SO 2.4 standalone is RAM-hungry — OpenSearch, Elasticsearch, Suricata, Zeek, Logstash, Redis, Salt master, Curator, Elastic Agent, Fleet server, SOC/Kibana/Cases. Minimums from the SO docs are a liveness threshold, not a working configuration.

| Resource | Minimum (docs) | This build | Why |
|---|---|---|---|
| vCPU | 4 | **8** | Suricata eats cores on high-PPS mirror ports; OpenSearch JVM wants dedicated threads |
| RAM | 16 GB | **32 GB** | OpenSearch heap alone is ~8 GB; Elastic Agent + Logstash + Zeek + buffers easily fill 16 |
| Boot disk | 200 GB | **500 GB thin-prov** | Indices + PCAP retention. Start at 500 GB; you can grow the VMDK live if it fills |
| NICs | 1 | **2** (MGMT + SENSOR) | SENSOR must be on the promiscuous monitor port group |
| Firmware | BIOS | **EFI** | Matches other stacks; SO installer supports both — EFI preferred |

If VLAN 40 is tight (Monitoring-Server is 16 GB and Backup is typically 8), confirm the Dell T430 has headroom before committing 32 GB.

---

## Placement

| Item | Value |
|---|---|
| IP (MGMT) | `10.10.40.55/24` (VLAN 40 — SERVERS) |
| Gateway | `10.10.40.1` |
| DNS | `10.10.40.1` |
| Hostname | `securityonion` (FQDN `securityonion.homelab.local`) |
| MGMT port group | `VLAN40-SERVERS` (existing) |
| SENSOR port group | `VM-NETWORK-MONITOR` (NEW — created in network setup doc) |
| SOC FQDN | `securityonion.int.example.com` (Caddy route) |
| Wazuh agent group | `default,security_onion` |

**Why VLAN 40 and not VLAN 70 (DMZ "SIEM/Logging" slot)?** Keeps Caddy/Wazuh/backup wiring identical to every other production service, reuses existing inter-VLAN firewall rules, avoids having to add per-rule exceptions for outbound rule-feed updates. The VLAN 70 SIEM slot is better reserved for CTF/sandbox SIEM experiments rather than the production pane of glass. See [security-onion-network-setup.md](security-onion-network-setup.md) §2 for the trade-off.

---

## ISO download

Official download page (always points at the current supported release):

- **https://securityonionsolutions.com/software** — official page with release notes + download button
- **https://github.com/Security-Onion-Solutions/securityonion/releases** — direct GitHub releases (the ISO link + SHA256 checksum live on the latest `2.4.*` release page)

Grab the `.iso` **and** the matching `.iso.sig` / SHA256 line from the release notes, then verify before uploading to the ESXi datastore:

```bash
sha256sum securityonion-2.4.*.iso
# Compare the output against the hash on the GitHub release page.
# If it doesn't match, DO NOT use the file — re-download.
```

Upload path on the datastore (consistent with other ISOs on this ESXi):

```
[DS-ISO]/securityonion/securityonion-2.4.<version>.iso
```

---

## Pre-flight checklist

Complete **before** starting the install:

- [ ] Network plumbing done: `VM-NETWORK-MONITOR` port group created on `vSwitch-VLAN` with VLAN 4095 + Promiscuous/MAC/Forged all = Accept. See [security-onion-network-setup.md](security-onion-network-setup.md).
- [ ] Firewall rules reviewed: VLAN 40 has outbound internet (for rule updates); Caddy (`10.10.40.x` on Provisioner) can reach `10.10.40.55:443`; Monitoring-Server (`10.10.40.35:1514`) is reachable from `10.10.40.55`.
- [ ] DNS: `securityonion.int.example.com` is a CNAME into the Cloudflare wildcard (same pattern as every other `*.int.example.com` host — no per-record change needed).
- [ ] ISO downloaded (see §ISO download below) onto the ESXi datastore (e.g. `[DS-ISO]/securityonion-2.4.iso`).
- [ ] `SECURITY_ONION_IP=10.10.40.55` added to `infra.env`.
- [ ] `KEYCLOAK_CLIENT_SECRET_SECURITY_ONION` generated (`openssl rand -base64 32`) and added to `secrets.env`.
<!-- No Keycloak client needed: SO 2.4 SSO is Pro-licensed. See Phase 4. -->

---

## Phase 1 — Create the VM (ESXi manual)

Do this in the ESXi host client.

1. **New VM → Create a new virtual machine.**
2. Guest OS family: **Linux**, Guest OS version: **Oracle Linux 9 (64-bit)** (or "Red Hat Enterprise Linux 9 (64-bit)" if OL9 is absent).
3. Storage: `DS-VMStorage` (or equivalent — consistent with other stacks).
4. Customize hardware:
   - **CPU:** 8 vCPU (1 socket, 8 cores), *Expose hardware-assisted virtualization* **checked** (Suricata benefits).
   - **Memory:** 32768 MB, *Reserve all guest memory* **checked** (OpenSearch hates ballooning).
   - **Hard disk 1:** 500 GB, **Thin Provision**, VMware Paravirtual controller.
   - **Network Adapter 1 (MGMT):** Port group `VLAN40-SERVERS`, Adapter type **VMXNET 3**, Connect at power on.
   - **Network Adapter 2 (SENSOR):** Port group `VM-NETWORK-MONITOR`, Adapter type **VMXNET 3**, Connect at power on. ⚠️ Do not assign an IP to this NIC in the OS — SO will claim it.
   - **CD/DVD:** Datastore ISO file → pick the SO ISO; **Connect at power on = checked**.
   - **Boot options:** Firmware **EFI**; Secure Boot **unchecked** (the SO installer does not sign its kernel modules for Secure Boot).
5. Finish. Do **not** power on yet — take a snapshot named `pre-install` after first power-on but before the installer starts (see step 2.1).

---

## Phase 2 — Install Security Onion

### 2.1 Boot the ISO

1. Power on. Press `Esc` / `F11` to get the EFI boot menu if needed; boot from `CD/DVD`.
2. At the Anaconda-style installer menu, choose **Install Security Onion 2.4**.
3. Wait ~5 minutes for the base OS install. The VM will reboot into the first-boot text setup.

### 2.2 First-boot account

1. Username: `somaint` (this is the local break-glass sudoer — **do not** call it `admin`; Keycloak will provide the human-facing accounts later).
2. Strong password (record in your password manager — this is your console-access fallback for the OS, separate from the SOC web admin you set in §2.3).
3. The box reboots into the `so-setup` TUI.

### 2.3 `so-setup` TUI walkthrough

`so-setup` is the installer wizard. Answers we use:

| Prompt | Answer | Notes |
|---|---|---|
| Installation type | **STANDALONE** | Single-VM deployment. `DISTRIBUTED` is overkill for home use; `EVAL` caps retention and disables distributed-only features we don't need. |
| Hostname | `securityonion` | No FQDN here — SO adds the domain later. |
| Management interface | `ens192` | The VMXNET3 vNIC on VLAN40-SERVERS. **Double-check the interface name via another TTY (`ip link`) — some VM hardware levels expose `eth0`/`ensXXX`.** |
| Management IP method | **static** | DHCP would work but we want a fixed IP for Caddy + Wazuh. |
| Management IP | `10.10.40.55/24` | |
| Gateway | `10.10.40.1` | |
| DNS servers | `10.10.40.1` | OPNsense Unbound. |
| Search domain | `homelab.local` | Matches other VMs. |
| **Monitor interface(s)** | `ens224` | The promiscuous sensor vNIC. SO does **not** bring it up with an IP — it binds Suricata/Zeek/Stenographer to it raw. |
| Bond monitor interfaces? | **No** | Only one sensor NIC. |
| Home networks | `10.10.0.0/16,172.16.10.0/24` | Covers every internal VLAN + WireGuard. Anything NOT in this list is treated as "external" by Zeek — which makes inter-VLAN flows show up as internal-to-internal in dashboards. |
| NTP servers | `10.10.40.1` | OPNsense. |
| Enable ntpd | **Yes** | |
| Registration email | your email | Used for local SOC notifications; not sent externally by default. |
| **Hostname for the SOC web interface** (or "URL Base" / "Web Interface URL" depending on installer wording) | `securityonion.int.example.com` | **Important — set this to the FQDN, not the IP.** SO uses this value as the canonical URL for nginx `server_name`, Kratos browser redirects, and absolute links in emails/alerts. Setting it to the IP at install time creates an SNI redirect loop the moment you front it with Caddy (every request bounces to `https://10.10.40.55/` and Caddy re-proxies with SNI=IP, infinite loop). If you missed this prompt, see the post-install fix in the failure-modes table below. |
| SOC admin email + password | your real admin email + a strong password | ⚠️ This is the **permanent** local SOC admin (Keycloak SSO is Pro-only — see Phase 4). Pick a real email so password resets work, a strong unique password, and put both in the password manager. Treat this like the GitLab `root` account — your only way in if something breaks. |
| Telemetry | **Yes** | Harmless, helps SO project. Flip off if preferred. |
| Mirror | closest to you | For RPM + rule updates. |
| Components | keep all defaults | Standalone installs Suricata + Zeek + Stenographer + OpenSearch + Logstash + Redis + Elastic Agent + Fleet + SOC. |

Installer takes **30–60 minutes**. When done, take an ESXi snapshot named `post-install-clean`.

### 2.4 First login sanity check

```bash
# From the provisioner (or any VLAN 40 host):
curl -kI https://10.10.40.55/
# Expect: HTTP/2 200 or a redirect to /login

# SSH works too — key was not pushed by Ansible yet, so use password:
ssh somaint@10.10.40.55 'sudo so-status'
# Expect every component GREEN.
```

---

## Phase 3 — Hook into the infra automation

Run these in order from the repo root.

### 3.1 Push the SSH key (one-time)

```bash
ssh-copy-id -i ansible/inventory/ssh_keys/vsphere_ansible_key.pub somaint@10.10.40.55
```

Then grant passwordless sudo — on the SO box:

```bash
# 1. Drop-in in /etc/sudoers.d (preferred when nothing fights it)
sudo bash -c 'echo "somaint ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-somaint-ansible && chmod 440 /etc/sudoers.d/90-somaint-ansible'

# 2. ALSO patch /etc/sudoers — the SO installer adds a line LIKE
#    `somaint   ALL=(ALL)       ALL` near the bottom, which sits AFTER
#    `#includedir /etc/sudoers.d` and therefore overrides the drop-in
#    (last-match-wins in sudoers). Add NOPASSWD to that line:
sudo sed -i 's|^somaint\s\+ALL=(ALL)\s\+ALL\s*$|somaint   ALL=(ALL)       NOPASSWD: ALL|' /etc/sudoers
sudo visudo -c   # MUST print "parsed OK" — abort if not
sudo -n true && echo "passwordless sudo works" || echo "STILL needs password — investigate"
```

Why both: the drop-in survives if SO ever rewrites `/etc/sudoers` from a Salt state (current SO releases don't, but the safety belt costs nothing). Editing `/etc/sudoers` in place is what makes Ansible's `become: true` work today — without it every `make deploy-security-onion` fails on the very first task with "Missing sudo password".

### 3.2 Run the post-install playbook

```bash
make deploy-security-onion
```

This runs `ansible/playbooks/security-onion.yml` against the static inventory entry in `ansible/inventory/static/security_onion.yml`. It is **idempotent**; safe to re-run.

What the playbook does (and, importantly, what it does **not** touch):

| Action | Why |
|---|---|
| Install `node_exporter` as a systemd service on `:9100` | Prometheus scrapes it (same pattern as every other host) |
| Install Wazuh agent RPM, register to `10.10.40.35:1514` in group `default,security_onion` | Host-level SIEM coverage of the SO box |
| `so-firewall includehost analyst <CIDR>` for VLAN 40 / VLAN 10 / WireGuard | Opens `:443` SOC etc. for trusted source CIDRs (SO 2.4 ships with only `:22` open from outside) |
| *(optional)* Mount an NFS archive share from TrueNAS at `/nsm/archive` if `so_nfs_archive_enabled: true` | Cold PCAP offload — deferred, off by default |
| **Does NOT** run the `common` role | SO is RPM-based and Salt-managed; `common` is Debian/apt only |
| **Does NOT** touch `/etc/firewalld/` directly, only adds `so-allow` + opens a scoped zone | Salt will re-reconcile firewalld; our changes stay in its whitelist model |
| **Does NOT** install/modify the `monitoring_client` role | That role is Debian-apt; Wazuh agent is installed from the RPM repo inline |

### 3.3 Verify

```bash
# Prometheus can scrape it:
curl -s http://10.10.40.55:9100/metrics | head -5

# Wazuh agent has connected:
ssh somaint@10.10.40.55 'sudo /var/ossec/bin/agent_control -l' | grep -i securityonion
# Expect: ID, name=securityonion, status=Active

# Caddy route is live:
curl -sI https://securityonion.int.example.com/ | head -3
# Expect: HTTP/2 200 (or redirect to /login)
```

---

## Phase 4 — SSO (Keycloak OIDC) — **NOT AVAILABLE ON COMMUNITY EDITION**

> **TL;DR — SOC SSO via Keycloak is a Pro-licensed feature. The community edition silently drops your config. SOC stays on local auth (email + password); use Keycloak SSO for everything else.**

This was not obvious from SO's docs and cost a session of debugging — documenting fully so the next person doesn't repeat it.

### 4.1 What the gate looks like

`/opt/so/saltstack/default/salt/kratos/files/kratos.yaml.jinja` (the template that renders the live Kratos config) wraps the OIDC provider block in a feature-flag check:

```jinja
{% if KRATOSMERGED.oidc.enabled and 'odc' in salt['pillar.get']('features') %}
{%   do KRATOSMERGED.config.selfservice.methods.update({'oidc': {...}}) %}
{% endif %}
```

The `features` pillar lives at `/opt/so/saltstack/local/pillar/soc/license.sls`:

```yaml
license_id:
features: []
```

…and the file's own header reads (Elastic License 2.0):

> "You may not move, change, disable, or **circumvent the license key functionality** in the software, and you may not remove or obscure any functionality in the software that is **protected by the license key**."

So adding `'odc'` to that list is a license violation, not a config workaround. The only legitimate way to populate `features` is to apply a Security Onion Pro license via SOC → Administration → License.

### 4.2 What this means in practice

When you fill in the OIDC fields in the SOC UI (Administration → Configuration → kratos.oidc.config.*) on the community edition:

- Your input **is saved** to `/opt/so/saltstack/local/pillar/kratos/soc_kratos.sls`.
- `salt-call state.apply` runs successfully.
- The rendered `/opt/so/conf/kratos/kratos.yaml` does **NOT** contain a `selfservice.methods.oidc.config.providers[]` block — the Jinja `if` skips it.
- Kratos starts with no OIDC providers configured.
- The SOC login page shows only the local form. No SSO button appears.
- No error is surfaced anywhere — log levels stay clean.

It looks exactly like a normal SSO misconfiguration and you'll spend hours chasing redirect URIs and client secrets that have nothing to do with the actual problem.

### 4.3 Diagnosis steps (if you suspect this on a different SO version)

```bash
ssh somaint@10.10.40.55
# 1. Is the feature flag present?
sudo salt-call pillar.get features
# Expect on Pro: a list containing 'odc'. Empty list = community edition.

# 2. Did the renderer emit an OIDC provider block?
sudo grep -A 5 'selfservice:' /opt/so/conf/kratos/kratos.yaml | head -30
# Look for `methods: oidc: enabled: true` with `providers:` populated.
# If `oidc` is missing entirely, the feature gate failed.

# 3. Is the license recognised?
sudo grep license_id /opt/so/saltstack/local/pillar/soc/license.sls
# Empty value = no license applied; `odc` will never appear in features.
```

### 4.4 The three options if you want SSO into SOC

| # | Option | What you get | Trade-off |
|---|---|---|---|
| 1 | **Buy and apply a Security Onion Pro license** | Native OIDC into SOC works exactly as our original config attempt | Annual cost; check current pricing at [securityonionsolutions.com](https://securityonionsolutions.com/) |
| 2 | **Stay on SOC local auth** (this build's default) | One extra password to manage. SOC is already locked down by `so-firewall analyst <CIDR>` so only VLAN 40, VLAN 10, and WireGuard peers can reach the login page in the first place | No SSO — but for a single-admin home lab the cost/benefit doesn't pay back |
| 3 | **Front SOC behind oauth2-proxy via Caddy `forward_auth`** (see [oauth2-proxy.md](oauth2-proxy.md)) | Outer Keycloak gate before SOC | SOC still has its own login under it → effectively double-login (Keycloak → SOC's email/password). **Not recommended** for SOC specifically; works for stateless services like Prometheus where double-login isn't an issue |

This build defaults to **Option 2**.

### 4.5 If you ever apply a Pro license

This repo intentionally ships **no** SSO automation for SO (no Keycloak client, no role tasks, no `so_oidc_enabled` flag). To wire it up after a Pro license is applied:

1. Verify `salt-call pillar.get features` returns a list containing `odc`.
2. Add a `security_onion` entry back to `keycloak_clients` in [ansible/roles/keycloak/defaults/main.yml](../../ansible/roles/keycloak/defaults/main.yml):
   ```yaml
     - id: security_onion
       secret: "{{ '{{' }} lookup('env', 'KEYCLOAK_CLIENT_SECRET_SECURITY_ONION') }}"
       root_url: "https://securityonion.{{ '{{' }} CLOUDFLARE_DOMAIN }}"
       redirect_uris:
         - "https://securityonion.{{ '{{' }} CLOUDFLARE_DOMAIN }}/self-service/methods/oidc/callback/keycloak"
   ```
3. Add `KEYCLOAK_CLIENT_SECRET_SECURITY_ONION` to `secrets.env` and `secrets.env.example`.
4. Add the lookup to [group_vars/all/main.yml](../../ansible/inventory/group_vars/all/main.yml).
5. Run `make sync-keycloak-clients`.
6. In Keycloak, set the `security_onion` user's email to match a `so-user list` entry (or pre-create with `sudo so-user add --email <kc-email> --role superuser`).
7. Configure SOC OIDC via the UI — `id: keycloak`, `provider: generic`, `issuer_url: https://sso.int.example.com/realms/homelab`, `scope: openid,email,profile`, `client_secret` matching `secrets.env`.
8. Set `enabled: true`. SOC reloads via salt state.apply; SSO button appears.

---

## Phase 5 — Decide on the sensor feed

The VM has the sensor NIC wired. But nothing interesting will land on it until you enable **one** of the feed options in [security-onion-network-setup.md](security-onion-network-setup.md):

- **Option A (default, recommended):** ESXi promiscuous mirror (already done via the VM-NETWORK-MONITOR port group — traffic starts flowing the moment SO binds Suricata/Zeek to `ens224`).
- **Option B (optional, physical-host coverage):** Cisco SG500X SPAN session from TE1/TE2 to a dedicated Cisco port → a second ESXi NIC → a second port group → a second sensor vNIC on SO.

Option A is enough for virtually every interesting flow in this network. Option B is a phase-2 upgrade.

**Verify Option A is live:**

```bash
ssh somaint@10.10.40.55
sudo tcpdump -i ens224 -nn -c 20
# Expect to see traffic from MULTIPLE source IPs across MULTIPLE VLANs.
# If you only see broadcasts or ARP, the ESXi port group is not promiscuous.
```

In SOC → Dashboards → Zeek → `conn.log`, you should start seeing connections within a few minutes.

---

## Day-2 operations

### Updates

Security Onion updates itself via `soup` (its orchestrated upgrade tool), **not** via `dnf`. Do not `dnf upgrade` the SO box — you will break it.

```bash
ssh somaint@10.10.40.55
sudo soup                 # interactive
sudo soup -y              # non-interactive (use with care)
```

Take an ESXi snapshot before every `soup` — rollback is the fastest fix if an upgrade regresses.

### Rule tuning

Rule tuning happens in SOC → Detections → Suricata. Tuning survives `soup` because it is stored in SO's config DB, not in `/etc`.

### Retention

SO manages its own retention via Curator (configured during `so-setup`, default ~30 days for PCAP depending on disk space). Watch `/nsm` fill level — if it exceeds 80% for more than 24h, either grow the VMDK or shorten retention in SOC → Administration → Configuration.

### Backups

This stack is **deliberately not in `backup_client`'s standard rotation.** Rationale:

- The OpenSearch indices + PCAP on `/nsm` are huge and replaceable (alerts are historical; new alerts come from live traffic).
- Config is recoverable from this repo + Keycloak realm + the SO admin UI snapshot.

We back up only the small, irreplaceable slices:

| Path | Why | Where |
|---|---|---|
| `/opt/so/saltstack/local/` | Custom pillars (firewall hostgroups, tuning overrides) | MinIO `stack-security-onion` bucket |
| `/opt/so/conf/` | SO base config | MinIO `stack-security-onion` bucket |
| Nothing under `/nsm` | Re-ingested from live traffic | — |

See the `backup_paths` in `ansible/inventory/group_vars/stack_security_onion/main.yml`.

### Prometheus scrape on `:9100`

`node_exporter` is installed and listening on `:9100`, but **SO's own host firewall does not allow inbound `:9100` by default** — only the analyst ports (`:443` etc.) are open via the `analyst` hostgroup. To let Prometheus on `10.10.40.35` scrape:

1. SOC UI → Administration → Configuration → search `firewall.hostgroups.analyst`.
2. Open the `analyst` hostgroup's portgroup list and add a new entry: port `9100`, protocol `tcp`.
3. Save → SO will queue a `salt-call state.apply`. Verify with `iptables-save | grep 9100`.

Alternative: edit `/opt/so/saltstack/local/pillar/firewall/soc_firewall.sls` to add `9100/tcp` to the analyst portgroup, then `sudo salt-call state.apply`. The SOC UI path is preferred because it survives `soup` upgrades cleanly.

### Monitoring alerts

- Prometheus node_exporter scrapes CPU/RAM/disk (same dashboard as every other host) — **once you've opened `:9100` per the section above**.
- `so-status` exit code is **not** scraped today — if you want it, add a `textfile_collector` drop in `ansible/roles/monitoring_client/templates/` in a follow-up.

---

## Failure modes + fail-back

| Symptom | First check | Fix |
|---|---|---|
| **SOC UI unreachable on first install** (timeout to `10.10.40.55:443` from your workstation, even though `so-status` is all green) | `sudo iptables -L INPUT -n` — does it only ACCEPT `tcp dpt:22`? | SO 2.4 ships with the host firewall locked down to SSH only. Open analyst access with `sudo so-firewall includehost analyst 10.10.40.0/24 && sudo so-firewall --apply apply` (and similarly for `10.10.10.0/24` MGMT and `172.16.10.0/24` WireGuard). The `security_onion_config` role's `so_allow.yml` task does this automatically on `make deploy-security-onion` — if you skipped that step, run it now. |
| **Caddy → SOC redirect loop** (browser shows infinite 307s, `curl -L` errors with "Maximum redirects followed") | `curl -k -sSI https://10.10.40.55/` — does it return `307 Location: https://10.10.40.55/`? | SO's nginx selects its server block by SNI; if Caddy forwards with SNI=upstream-IP it hits the catch-all that redirects to the canonical FQDN, which Caddy proxies again with SNI=IP — loop. The `securityonion` entry in `caddy_services` MUST set both `preserve_host: true` AND `tls_server_name: securityonion.int.example.com` so Caddy sends the FQDN as Host and SNI upstream. See [stack_provisioner/main.yml](../../ansible/inventory/group_vars/stack_provisioner/main.yml). |
| **`url_base` in SO pillar still has the IP, not the FQDN** (Kratos redirects every request to `https://10.10.40.55/...` instead of the public hostname) | `grep url_base /opt/so/saltstack/local/pillar/global/soc_global.sls` | Edit that line to `url_base: "securityonion.int.example.com"` and run `sudo salt-call state.apply` (or wait for the periodic state run, ~15 min). This is what the SO installer would have asked you to set if you'd answered "FQDN" instead of "static IP" at install time — easier to just edit and re-apply. |
| SOC UI 502 through Caddy (after analyst CIDRs are in) | `curl -kI https://10.10.40.55/` direct — is it SO or Caddy? | Restart `so-dockers` via `sudo so-restart`; if direct hit fails, roll back the last `soup` from snapshot |
| Wazuh agent not reporting | `sudo /var/ossec/bin/agent_control -i <id>` on Wazuh Manager | Re-register: `sudo /var/ossec/bin/agent-auth -m 10.10.40.35`, then `sudo systemctl restart wazuh-agent` |
| No traffic on sensor NIC (Zeek logs empty) | `sudo tcpdump -i ens224 -c 5` | Check ESXi: `VM-NETWORK-MONITOR` port group Security tab must show **Promiscuous = Accept** and VLAN = 4095 |
<!-- (SSO is Pro-only — see Phase 4. No SSO redirect loop applies on community edition.) -->
| `soup` upgrade wrecked the box | `sudo so-status` red everywhere | **Power off, revert to ESXi snapshot taken before `soup`.** SO recommends snapshot-before-upgrade for this reason. |
| Disk full on `/nsm` | `df -h /nsm` | Shorten retention in SOC → Administration → Configuration → `retention_hot_days`; or grow VMDK + `growpart`/`lvextend` |

### Break-glass access when Caddy is down

Direct hits to `https://10.10.40.55/` will 307-redirect to the FQDN — that's by design (Kratos cookies are bound to a single canonical URL, mixing the IP and FQDN breaks login). When Caddy is unreachable you have two options:

```bash
# Option 1 — SSH port-forward, then browse to https://localhost:8443
ssh -L 8443:localhost:443 somaint@10.10.40.55
# (accept the cert warning; SO's self-signed cert covers localhost)

# Option 2 — workstation hosts-file override (Linux/macOS):
sudo sh -c 'echo "10.10.40.55 securityonion.int.example.com" >> /etc/hosts'
# Browse https://securityonion.int.example.com normally; remove the line
# from /etc/hosts once Caddy is back up.
```

### Full rebuild

Because the sensor feed is live and the Keycloak realm is external, rebuilding SO is cheap:

1. Destroy / power off the VM.
2. Re-create per Phase 1 + 2 (fresh ISO install).
3. `make deploy-security-onion` → Phase 3 reruns cleanly.
4. Set `url_base` in `/opt/so/saltstack/local/pillar/global/soc_global.sls` to `securityonion.int.example.com` and `salt-call state.apply` (skip if you answered FQDN at the `so-setup` "Hostname for the SOC web interface" prompt).
5. Alerts start flowing within minutes. Historical PCAP/indices are lost by design (see Backups above).

Total time: ~90 minutes, mostly waiting for the installer.

---

## Cross-references

- [security-onion-network-setup.md](security-onion-network-setup.md) — OPNsense rules, ESXi `VM-NETWORK-MONITOR` port group setup, Cisco SPAN (optional)
- [sso-rollout.md](sso-rollout.md) — phase 1 SSO rollout, fail-back pattern
- [caddy-certificate-management.md](caddy-certificate-management.md) — wildcard cert behaviour
- [monitoring-server.md](monitoring-server.md) — Wazuh Manager side
