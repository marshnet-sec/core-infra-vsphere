# core-infra-vsphere — Core Infrastructure Repository

Single repository for all Homelab VM infrastructure:
**Packer → Terraform → Ansible** pipeline for vSphere.

> **Note:** this is a sanitised, public copy of a private homelab repository.
> Secrets are externalised (see `secrets.env.example`), and the IP addresses,
> VLAN IDs, and the `int.example.com` domain are **illustrative examples** —
> see *Prerequisites & Assumptions* below.

## Prerequisites & Assumptions

This project assumes a specific platform. It is not a turnkey "clone and
deploy" — you will need to adapt the variables and provide the following.

### Platform dependencies

| Dependency | Used for | Notes |
|------------|----------|-------|
| **VMware vSphere** (vCenter + ESXi) | All VM provisioning via the Terraform `vsphere` provider | You supply vCenter credentials, datacenter, datastore, cluster, and a VM network/portgroup in `vsphere.env`. |
| **A Debian 13 VM template** | Base image every stack clones | Built by the `packer/` pipeline; pinned in `versions.env`. |
| **A control node** (Linux VM or WSL on Windows) | One-time bootstrap of the provisioner | Needs Terraform, Ansible, Packer, govc and Python — see the WSL/Linux prerequisites section further down. After bootstrap, all deploys run from the provisioner VM. |
| **OPNsense** (firewall/router) | VLAN segmentation, inter-VLAN firewall rules, and split-horizon DNS | Unbound host-overrides resolve `*.int.example.com` to the Caddy provisioner — see [docs/runbooks/opnsense-dns-setup.md](docs/runbooks/opnsense-dns-setup.md). |
| **TrueNAS** (external appliance) | NFS/SMB shares for backups and app data | Not provisioned by this repo; configured via the `truenas_config` role — see [docs/runbooks/truenas-config.md](docs/runbooks/truenas-config.md). |
| **Cloudflare account + API token** | Caddy wildcard TLS via Let's Encrypt DNS-01 | For `*.int.example.com` — see [docs/runbooks/cloudflare-api-token-setup.md](docs/runbooks/cloudflare-api-token-setup.md). |
| **Security Onion ISO** (optional) | The NIDS stack | Installed manually from ISO; configured post-install by Ansible. |

### Network assumptions — IPs and VLANs are examples

- The repo models a **VLAN-segmented network**. IP addresses and VLAN IDs
  throughout the Terraform tfvars, Ansible defaults, monitoring targets, and
  docs are **examples from a reference environment** — private RFC1918
  addresses in the `10.10.0.0/16` range, with VLANs named like
  `VLAN10-MGMT` and `VLAN40-SERVERS`.
- The central [infra.env](infra.env) (and the `group_vars/all` fallbacks)
  ship with neutral placeholder IPs (`10.0.0.x`) that you **override** for
  your own layout. Everything is private; nothing here is internet-routable.
- **You must replace the IPs and VLAN names to match your own network.**
  Treat every address in the repo as illustrative.

### Domain assumption

- `int.example.com` is a **placeholder internal domain**. Replace it (and
  `CLOUDFLARE_DOMAIN` in `vsphere.env`) with your own. The original private
  repo used a real internal domain; it has been genericised here.

## Stacks

| Stack | VM | IP | VLAN | Role |
|-------|----|----|------|------|
| `provisioner` | Provisioner-Server | 10.10.40.5 | VLAN40-SERVERS | Runs all other deployments |
| `backup` | Backup-Server | 10.10.40.x | VLAN40-SERVERS | MinIO S3 + NFS rclone sync |
| `monitoring` | Monitoring-Server | 10.10.40.x | VLAN40-SERVERS | Wazuh SIEM + Prometheus + Grafana |
| `dev` | Dev-Server | 10.10.40.20 | VLAN40-SERVERS | Developer workstation |
| `unifi` | UniFi-Server | 10.10.10.20 | VLAN10-MGMT | UniFi OS Server (Wi-Fi AP controller) |
| `gitlab` | GitLab-Server | 10.10.40.40 | VLAN40-SERVERS | Self-hosted GitLab CE (Omnibus) |
| `nextcloud` | Nextcloud-Server | 10.10.40.45 | VLAN40-SERVERS | Nextcloud (Docker) + Postgres + Redis |
| `keycloak` | Keycloak-Server | 10.10.40.60 | VLAN40-SERVERS | Keycloak identity provider (SSO via OIDC) |
| `security_onion` | Security-Onion | 10.10.40.55 | VLAN40-SERVERS | NIDS (Suricata + Zeek + Stenographer) — **manual ISO install**, post-install via Ansible. See [docs/runbooks/security-onion-server.md](docs/runbooks/security-onion-server.md) |

### Deployment order

The four stacks above have a strict dependency chain:

1. **`provisioner`** — must always be first; all other deploys run from it
2. **`backup`** — must come before monitoring and all app stacks; MinIO S3 must exist because every other VM's `backup_client` role initialises a Restic repository against it at provision time (hard failure if MinIO is unreachable)
3. **`monitoring`** — must come after backup; the monitoring server's `backup_client` role will fail if MinIO is not yet up; once monitoring is deployed, subsequent stack deploys will register their Wazuh agents automatically
4. **app stacks** (`dev`, `unifi`, `gitlab`, `nextcloud`, `keycloak`) — can be deployed in any order or in parallel once backup and monitoring are running
   - **`gitlab` has one extra pre-req**: the Caddy route (`gitlab.int.example.com`) and OPNsense DNS override must already be live on the `provisioner` before you deploy `gitlab`. GitLab's `external_url` is written into its Rails config on the very first `gitlab-ctl reconfigure` and changing it later forces every developer to rewrite their git remotes. See [docs/runbooks/gitlab-server.md](docs/runbooks/gitlab-server.md).
   - **`keycloak` has the same Caddy/DNS pre-req** as GitLab. `KC_HOSTNAME` is baked into how Keycloak validates `redirect_uri` on every OIDC request, so `sso.int.example.com` must resolve and the Caddy route must be live *before* the first boot. See [docs/runbooks/keycloak-server.md](docs/runbooks/keycloak-server.md).
   - **Deploy `keycloak` before you enable SSO on any consumer** (GitLab, Nextcloud, Grafana, MinIO). The consumer-side OIDC wiring is flag-gated (`<service>_oidc_enabled`, default `false`) so consumer stacks keep working untouched until you flip the flag with `make enable-sso`. See [docs/runbooks/sso-rollout.md](docs/runbooks/sso-rollout.md).
   - **Phase 2** adds oauth2-proxy in front of Caddy for upstreams that don't speak OIDC natively (Prometheus, Alertmanager, MinIO browser). Off by default; opt in per service with `make enable-forward-auth SERVICE=<name>`. Per-service isolation (own Keycloak client, own cookie domain, own container). See [docs/runbooks/oauth2-proxy.md](docs/runbooks/oauth2-proxy.md).

## Configuration

Before running anything, create your local vSphere settings file:

```bash
cp vsphere.env.example vsphere.env
# Edit vsphere.env — set VSPHERE_SERVER, VSPHERE_USER, VSPHERE_DATACENTER,
#                        VSPHERE_DATASTORE, VSPHERE_CLUSTER, VSPHERE_NETWORK
```

`vsphere.env` is **gitignored** and never committed. It is the single source of truth for
all vSphere connection settings, used by both Terraform (`TF_VAR_*`) and Packer (`PKR_VAR_*`).
`make setup` will create it from the example automatically if it is missing, then exit with
instructions to fill it in.

The tracked `vsphere.env.example` always reflects the required fields — update it when
adding new variables.

## WSL Prerequisites (Provisioner Stack Only)

This section covers bootstrapping a Debian WSL environment so you can run
`make deploy-provisioner` from Windows. Once the provisioner VM exists, all
subsequent deployments run from it — you only need this setup once.

### 1. System dependencies

```bash
sudo apt update && sudo apt install -y \
    build-essential curl git make jq \
    libssl-dev zlib1g-dev libbz2-dev libreadline-dev \
    libsqlite3-dev libffi-dev liblzma-dev
```

### 2. pyenv + Python 3.12

```bash
curl https://pyenv.run | bash
```

Add to `~/.bashrc`:

```bash
export PATH="$HOME/.pyenv/bin:$PATH"
eval "$(pyenv init -)"
```

```bash
exec $SHELL
pyenv install 3.12
pyenv global 3.12
python --version   # should show 3.12.x
```

### 3. Ansible 2.20 in a venv

```bash
python -m venv ~/.venvs/ansible
source ~/.venvs/ansible/bin/activate
pip install ansible-core==2.20.2
```

Add the activation line to `~/.bashrc` and/or `~/.zshrc` so it persists across sessions:

```bash
echo 'source ~/.venvs/ansible/bin/activate' >> ~/.bashrc
echo 'source ~/.venvs/ansible/bin/activate' >> ~/.zshrc
```

### 4. tfenv + Terraform 1.9.8

[tfenv](https://github.com/tfutils/tfenv) manages Terraform versions the same way pyenv manages Python.

```bash
git clone --depth=1 https://github.com/tfutils/tfenv.git ~/.tfenv
echo 'export PATH="$HOME/.tfenv/bin:$PATH"' >> ~/.bashrc
echo 'export PATH="$HOME/.tfenv/bin:$PATH"' >> ~/.zshrc
exec $SHELL

tfenv install 1.9.8
tfenv use 1.9.8
terraform version   # should show 1.9.8
```

### 5. pkenv + Packer 1.11.2

[pkenv](https://github.com/iamhsa/pkenv) is a Packer version manager modeled directly on tfenv.
Required for `make packer-build` to build the Debian template before deploying the provisioner.

```bash
git clone https://github.com/iamhsa/pkenv.git ~/.pkenv
echo 'export PATH="$HOME/.pkenv/bin:$PATH"' >> ~/.bashrc
echo 'export PATH="$HOME/.pkenv/bin:$PATH"' >> ~/.zshrc
exec $SHELL

pkenv install 1.11.2
pkenv use 1.11.2
packer version   # should show 1.11.2
```

> **Note:** The provisioner VM installs and manages its own toolchain (Terraform via tfenv,
> Ansible, Packer, govc) via the `provisioner` Ansible role. The above is only needed
> on your WSL machine to bootstrap the initial build and deploy.

**Python / Ansible compatibility reference:**

| Python | Max Ansible |
|--------|-------------|
| 3.11   | 2.19.x      |
| 3.12+  | 2.20.x      |

---

## Packer: Firewall Requirements (WSL / Windows)

When running `make packer-setup` or `make packer-build` from **WSL or a Windows machine**,
Packer starts a local HTTP server to serve `preseed.cfg` to the VM being built.
Two firewall layers must allow inbound traffic on the Packer HTTP port range (`8000–9000 TCP`)
or the build VM will hang at the blue installer screen indefinitely.

### 1. Set your host IP in `vsphere.env`

Packer must advertise a reachable IP to the build VM. Set this once:

```bash
# vsphere.env
PACKER_HTTP_IP=10.10.20.x   # your Windows machine's IP on the ESXi-reachable network
```

`make packer-setup` will auto-detect this is WSL and remind you if it is not set.

### 2. OPNsense — VLAN40_SERVERS rule

The build VM (on `VLAN40-SERVERS`) must be able to reach your Windows machine to download
the preseed. Add this rule on `VLAN40_SERVERS` **above** the "Block Servers to Trusted" rule:

| Field | Value |
|-------|-------|
| Action | Pass |
| Protocol | TCP |
| Source | NET_SERVERS |
| Destination | `PACKER_HTTP_IP` (your Windows machine IP) |
| Destination Port | `8000 – 9000` |
| Description | Allow Packer HTTP preseed during builds |

### 3. Windows Defender Firewall — inbound rule

Even with OPNsense allowing the traffic, Windows Firewall will block the inbound connection
before it reaches the Packer process in WSL. Run once in an **elevated PowerShell**:

```powershell
New-NetFirewallRule `
  -DisplayName "Packer HTTP Server" `
  -Direction Inbound `
  -Protocol TCP `
  -LocalPort 8000-9000 `
  -Action Allow `
  -Profile Any
```

`make packer-setup` will detect WSL automatically and offer to add this rule for you during
the dependency check phase.

---

## Quick Start

```bash
# 0. Configure vSphere settings (first time only)
cp vsphere.env.example vsphere.env   # then edit with your values

# 1. Build Debian template (run from the machine with Packer access)
make packer-setup                    # Interactive: sets preseed password + picks version
make packer-build PROFILE=debian13

# 2. Deploy provisioner VM first
make setup                           # Check prereqs, create vsphere.env if missing
make deploy-provisioner              # Creates Core-Provisioner and runs Ansible

# 3. From the provisioner VM — deploy backup, vault, and monitoring before app stacks
make deploy-backup                   # MinIO S3 must exist before any backup_client can init
make deploy-vault                    # Secrets backbone — see docs/runbooks/vault-server.md
make vault-init                      # First-boot init (one-time; prints root token + unseal keys)
make vault-bootstrap                 # Apply policies + approle (idempotent)
make vault-migrate                   # Push secrets.env into Vault (brownfield-safe, idempotent)
make deploy-monitoring               # Wazuh SIEM + Prometheus + Grafana (needs MinIO first)

# 4. Deploy app stacks (any order, or in parallel — backup + monitoring must be up)
make deploy STACK=dev                # Single stack
make deploy STACK=all                # All: dev, gitlab, keycloak, nextcloud, unifi, vaultwarden (sequential)

# 5. Re-run Ansible only (no Terraform)
make ansible STACK=nextcloud

# 5b. Enable SSO (Phase 1 — native OIDC) on an already-running consumer.
#     Keycloak must already be deployed; per-client secret must be in secrets.env.
make deploy STACK=keycloak            # deploy the Keycloak stack
make enable-sso STACK=gitlab          # flip OIDC login on — GitLab only
make enable-sso STACK=all             # flip it on for every SSO-capable consumer
make disable-sso STACK=gitlab         # fail back to local-auth-only

# 5c. Enable SSO (Phase 2 — oauth2-proxy) on upstreams without native OIDC.
#     Covers Prometheus, Alertmanager, MinIO browser SSO.
#     Per-service isolation: own Keycloak client, own cookie, own container.
#     See docs/runbooks/oauth2-proxy.md for the full rollout runbook.
make enable-forward-auth SERVICE=prometheus  # gate a single service
make enable-forward-auth SERVICE=all         # gate every Phase 2 service
make list-forward-auth                       # show what's gated
make disable-forward-auth SERVICE=prometheus # ungate (Caddy talks direct again)

# 5a. Re-run only Caddy tasks (e.g. after adding a new service)
make ansible STACK=provisioner TAGS=caddy

# 6. See what would change before applying
make plan STACK=dev
```

## Makefile Targets

```
make setup                           Check prereqs, create vsphere.env if missing
make packer-validate PROFILE=...     Validate Packer config
make packer-build    PROFILE=...     Build VM template
make deploy-provisioner              Deploy provisioner VM (always first)
make destroy-provisioner             Destroy provisioner VM
make deploy-backup                   Deploy backup server / MinIO (before monitoring + stacks)
make destroy-backup                  Destroy backup server
make deploy-vault                    Deploy Vault server / secrets backbone (after backup)
make destroy-vault                   Destroy Vault server
make vault-init                      First-boot Vault init (one-time)
make vault-bootstrap                 Apply Vault policies + approle (idempotent)
make vault-migrate                   Push secrets.env into Vault (brownfield-safe)
make vault-export                    Emit `export FOO=bar` lines from Vault (use with eval)
make vault-token ROLE=<role>         Mint a short-lived AppRole token for VAULT_TOKEN
make deploy-monitoring               Deploy monitoring server / Wazuh + Grafana (after backup)
make destroy-monitoring              Destroy monitoring server
make plan    STACK=<name|all>        Terraform plan (no apply)
make deploy  STACK=<name|all>        Full deploy: Terraform + Ansible
make deploy-parallel                 Deploy all app stacks in parallel (export password first)
make destroy STACK=<name>            Destroy one stack (never 'all')
make force-destroy STACK=<name>      Destroy + purge external artifacts (see below)
make ansible STACK=<name|all>        Ansible only (re-configure)
make list                            Show which stacks are deployed
make backup-states                   Archive all state files (local tarball)
make backup-states-remote            Upload all state files to MinIO
make restore-states-remote STACK=... Download state file(s) from MinIO
make clean                           Remove .terraform dirs and lock files
```

Pass `EXTRA_VARS="key=value"` to override any Ansible variable at deploy time:

```bash
make deploy STACK=nextcloud EXTRA_VARS="nextcloud_version=30.0.2"
make ansible STACK=dev EXTRA_VARS="some_var=value"
```

Pass `TAGS=<tag>` to run only a subset of Ansible tasks:

```bash
# Re-deploy Caddy config only (e.g. after adding a new caddy_service entry)
export CLOUDFLARE_API_TOKEN=your-token
make ansible STACK=provisioner TAGS=caddy
```

Available tags: `caddy`

## Force-destroy

`make destroy` removes the VM and local Terraform state but leaves external
artifacts behind (Wazuh agent registration, Restic snapshots in MinIO, Caddy
certs on the Provisioner, etc.). `make force-destroy` chases those down too.

```bash
# Conservative nuke: VM + Wazuh agent + Caddy certs + local state + known_hosts
make force-destroy STACK=dev

# Also delete Restic snapshots (MinIO bucket + NFS mirror on TrueNAS)
make force-destroy STACK=dev WIPE_BACKUPS=1

# Clean up leftovers without touching the VM (e.g. after a failed destroy)
make force-destroy STACK=dev KEEP_VM=1
```

| Flag | Effect |
|------|--------|
| *(default)* | Terraform destroy + Wazuh de-register + Caddy certs + local state + SSH known_hosts |
| `WIPE_BACKUPS=1` | Also purge MinIO bucket `stack-<name>` + rclone mirror under `/mnt/nas-backup/stack-<name>/` |
| `WIPE_REMOTE_STATE=1` | Also delete the remote Terraform state object from `terraform-states` |
| `KEEP_VM=1` | Skip `terraform destroy`, only clean external artifacts |
| `YES=1` | Non-interactive — skip confirmation prompts |

Manual follow-ups the script can't automate:
- **unifi** — APs show "Managed by Other" until you factory-reset them or `set-inform` to the new controller
- **monitoring** rebuild — consider `WAZUH_RESET_INDEXER_DATA=true make deploy-monitoring`

Caddy routes and Prometheus/Blackbox scrape targets are defined statically in
`group_vars/stack_provisioner/main.yml` and
`ansible/roles/monitoring_server/defaults/main.yml` respectively — if you are
retiring a stack permanently (not rebuilding), remove those entries by hand and
re-run the relevant Ansible tag. If you are rebuilding with the same IP, leave
them as-is.

## Configuration Files

| File | Tracked | Purpose |
|------|---------|---------|
| `versions.env` | Yes | Pinned tool versions (Terraform, Ansible, Packer, etc.) |
| `vsphere.env` | **No** | vSphere connection settings — copy from `vsphere.env.example` |
| `vsphere.env.example` | Yes | Template for `vsphere.env` |

A version bump = one line change in `versions.env`. A vSphere server change = one line
change in `vsphere.env`. Both propagate to all stacks and Packer automatically.

## Tool Versions

Pinned in [versions.env](versions.env):

```
TERRAFORM_VERSION=1.9.8
ANSIBLE_VERSION=2.20.2
PACKER_VERSION=1.11.2
VSPHERE_PROVIDER_VERSION=2.10.0
GOVC_VERSION=0.52.0
DEBIAN_TEMPLATE=debian-13.3.0-template
```

## Repository Structure

```
infra/
├── Makefile                        # Entrypoint for all operations
├── versions.env                    # Pinned tool versions
├── vsphere.env.example             # vSphere settings template (copy → vsphere.env)
├── vsphere.env                     # vSphere settings — gitignored, not committed
├── packer/                         # VM template builds (Debian 12/13)
├── terraform/
│   ├── modules/vsphere-vm/         # Shared Terraform module (one copy)
│   └── stacks/
│       ├── _shared/                # Shared .tf files (symlinked into each stack)
│       ├── provisioner/
│       ├── dev/
│       ├── gitlab/
│       ├── keycloak/
│       ├── nextcloud/
│       ├── vault/
│       └── unifi/
├── ansible/
│   ├── ansible.cfg
│   ├── inventory/
│   │   ├── ansible_inventory.py    # Multi-stack dynamic inventory
│   │   ├── group_vars/             # Per-stack configuration variables
│   │   └── ssh_keys/               # SSH keys (not committed)
│   ├── playbooks/                  # site.yml + per-stack playbooks
│   └── roles/                      # common + all service roles
├── scripts/
│   ├── lib/                        # Shared bash libraries (common, terraform, ansible, cleanup)
│   ├── deploy.sh
│   ├── destroy.sh
│   ├── force-destroy.sh            # Destroy VM + chase external artifacts
│   ├── setup.sh
│   └── packer.sh
└── outputs/
    ├── logs/                       # Timestamped operation logs
    ├── terraform/                  # Per-stack JSON inventory outputs
    └── states/                     # Terraform state + versioned backups
```

## SSH Keys

Keys are generated by the Packer build and automatically copied into
`ansible/inventory/ssh_keys/` by `packer.sh`. If adding keys manually:

```bash
cp /path/to/vsphere_ansible_key      ansible/inventory/ssh_keys/
cp /path/to/vsphere_ansible_key.pub  ansible/inventory/ssh_keys/
make setup   # Sets correct permissions
```

## State Files

State is stored in `outputs/states/<stack>/terraform.tfstate`.
A dated backup is created automatically before every `deploy` and `destroy`.

```bash
make backup-states      # Manual full archive
ls outputs/states/dev/backups/    # View existing backups
```

### Remote state (MinIO on Backup-Server)

State files are mirrored to MinIO on the Backup-Server (bucket: `terraform-states`).
After every successful `make deploy` the state is uploaded — a timestamped snapshot
is also kept for point-in-time recovery (retention: 30 days).

```bash
# Upload all local state files to MinIO (runs automatically after deploy)
make backup-states-remote

# List what's in the remote bucket
make restore-states-remote STACK=dev LIST=1

# Download the latest state for a single stack
make restore-states-remote STACK=dev

# Download a specific snapshot
make restore-states-remote STACK=dev SNAPSHOT=20260419-120000

# Download everything at once
make restore-states-remote STACK=all

# Overwrite existing local state without prompting (pre-restore backup is still saved)
make restore-states-remote STACK=dev FORCE=1
```

Both `make deploy` and `make destroy` automatically detect when local state is
missing and — if `MINIO_ROOT_PASSWORD` is set and a remote copy exists —
prompt to download it before proceeding. This is the fresh-clone / new-laptop
recovery flow:

```bash
export MINIO_ROOT_PASSWORD=...
make destroy STACK=dev          # detects missing state → offers to restore → destroys
```

Set `RESTORE_STATE_AUTO=1` to skip the interactive prompt in automation.

The restore script writes state to both
`outputs/states/<stack>/terraform.tfstate` (canonical copy) and
`terraform/stacks/<stack>/terraform.tfstate.d/<env>/terraform.tfstate`
(workspace state that Terraform actually reads).

## Future: CI/CD (GitLab)

The Makefile is CI-ready. When GitLab is available:
- Add `.gitlab-ci.yml` using `make plan` / `make deploy` targets
- Use GitLab's HTTP Terraform backend for remote state
- Set `VSPHERE_*` variables as CI/CD secret variables; they map directly to `TF_VAR_*`/`PKR_VAR_*`