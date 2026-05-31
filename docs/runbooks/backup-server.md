# Backup Server Runbook

**Stack:** `backup` — Backup-Server @ 10.10.40.30  
**Console:** https://minio.int.example.com (via Caddy on provisioner)  
**Last updated:** 2026-04-05

---

## Overview

The backup stack provides two layers of redundancy for all infrastructure data:

```
Each stack VM                         Backup-Server (10.10.40.30)
──────────────                        ──────────────────────────────────────────
Restic (systemd timer 01:xx) ──────►  MinIO S3  :9000  /opt/minio/data
                                              │
                                              │  Rclone (cron 02:00)
                                              ▼
                                       TrueNAS NFS  /mnt/nas-backup
                                       (10.10.40.11:/mnt/POOL01/backup_servers)

Provisioner (runs locally)            MinIO bucket: terraform-states
make backup-states-remote ──────────► all deployed stack tfstate files
```

### What is backed up

| Stack | Backup paths | MinIO bucket | Timer |
|---|---|---|---|
| provisioner | `/etc/caddy`, `~/.local/share/caddy`, `/home/debian/projects` | `stack-provisioner` | 01:00 |
| dev | `/home` | `stack-dev` | 01:10 |
| backup | `/opt/minio/config` | `stack-backup` | 01:30 |
| *all stacks* | Terraform state files | `terraform-states` | on-demand |

---

## Pre-deployment checklist

Before running `make deploy-backup`, complete these steps:

### 1. Create TrueNAS backup dataset and user

On TrueNAS (`https://truenas.int.example.com`):

1. **Dataset:** Ensure `/mnt/POOL01/backup_servers` exists on TrueNAS (created automatically when POOL01 is imported if it existed before, or create it via Storage → Add Dataset).
2. **User:** Create a `bkrsrvr` local user with UID 1005, group `bkrsrvr` — see `truenas-config.md` Phase 2.
3. **NFS export:** Add an NFS share for `/mnt/POOL01/backup_servers`
   - Authorised networks: `10.10.40.0/24`
   - Mapall user: `bkrsrvr`
4. **DNS:** Add `backup.homelab.local → 10.10.40.30` in OPNsense (or use IP directly)

### 2. Update group_vars with real credentials

Edit `ansible/inventory/group_vars/stack_backup/main.yml`:

```yaml
minio_root_password:  "your-strong-password-here"   # ← change this
backup_uid:           1005   # ← bkrsrvr UID on TrueNAS
backup_gid:           1005   # ← bkrsrvr GID on TrueNAS
backup_nas_share:     "/mnt/POOL01/backup_servers"  # ← TrueNAS NFS export path
```

> **Note:** `backup_minio_password` inherits from `minio_root_password` automatically — you only need to change `minio_root_password`.

### 3. Set backup_minio_password on all other stacks

Each stack VM's Restic client needs to reach MinIO. The credential is set globally in `backup_client/defaults/main.yml`:

```yaml
backup_minio_password: "changeme"
```

**Option A (recommended for homelab):** Set a single global password in `ansible/inventory/group_vars/all/main.yml`:
```yaml
backup_minio_password: "your-strong-password-here"
```

**Option B:** Set `backup_minio_password` in each stack's group_vars individually.

The `backup_minio_user` defaults to `minioadmin` — only change if you create a dedicated MinIO service account.

---

## Deployment

```bash
# 1. Deploy the backup VM (Terraform + Ansible)
make deploy-backup

# 2. Apply backup_client to all existing live VMs
#    (safe to run — Ansible is idempotent)
make ansible STACK=all

# 3. Update provisioner Caddy to expose MinIO console
make ansible STACK=provisioner TAGS=caddy

# 4. Upload current Terraform states to MinIO
make backup-states-remote

# 5. Verify
curl -s http://10.10.40.30:9000/minio/health/live   # should return HTTP 200
# Then open https://minio.int.example.com
```

---

## Day-to-day operations

### View backup status on any VM

```bash
# SSH to a stack VM (e.g. dev)
ssh debian@10.10.40.50

# Check timer status
systemctl status restic-backup.timer
systemctl status restic-backup.service

# List snapshots in MinIO
restic --env-file /etc/restic/restic.env snapshots

# Check last backup log
journalctl -u restic-backup.service --since yesterday
```

### Manually trigger a backup

```bash
# On any stack VM
systemctl start restic-backup.service
journalctl -fu restic-backup.service   # follow output
```

### Upload Terraform states to MinIO (on-demand)

```bash
# From the provisioner or local machine (where the repo lives)
make backup-states-remote

# With custom MinIO password
MINIO_ROOT_PASSWORD=mypass make backup-states-remote
```

### Check rclone sync (backup server)

```bash
# SSH to backup server
ssh debian@10.10.40.30

# Check last sync log
tail -100 /var/log/rclone-backup.log

# Run sync manually (dry-run first)
rclone sync minio: nas-backup:/mnt/nas-backup --dry-run --log-level INFO
rclone sync minio: nas-backup:/mnt/nas-backup --log-level INFO
```

### Check MinIO bucket contents

```bash
# SSH to backup server
ssh debian@10.10.40.30

# List all buckets
docker run --rm --network host quay.io/minio/mc:latest \
  /bin/sh -c "mc alias set local http://localhost:9000 minioadmin 'your-password' && mc ls local"

# List snapshots bucket for the dev stack
docker run --rm --network host quay.io/minio/mc:latest \
  /bin/sh -c "mc alias set local http://localhost:9000 minioadmin 'your-password' && mc ls local/stack-dev"
```

---

## Restore procedures

### Restore files from Restic snapshot

```bash
# SSH to the target VM
ssh debian@10.10.40.50   # dev server example

# List available snapshots
restic --env-file /etc/restic/restic.env snapshots

# Restore latest snapshot to /tmp/restore
restic --env-file /etc/restic/restic.env restore latest --target /tmp/restore

# Restore a specific snapshot
restic --env-file /etc/restic/restic.env restore abc12345 --target /tmp/restore

# Restore a specific path from latest snapshot
restic --env-file /etc/restic/restic.env restore latest \
  --include /home/debian/projects \
  --target /tmp/restore
```

### Restore a Terraform state file

```bash
# Download current state from MinIO
docker run --rm --network host -v $(pwd):/work quay.io/minio/mc:latest \
  /bin/sh -c "
    mc alias set local http://10.10.40.30:9000 minioadmin 'your-password'
    mc cp local/terraform-states/dev/terraform.tfstate /work/recovered-dev.tfstate
  "

# Or restore a specific snapshot
docker run --rm --network host -v $(pwd):/work quay.io/minio/mc:latest \
  /bin/sh -c "
    mc alias set local http://10.10.40.30:9000 minioadmin 'your-password'
    mc ls local/terraform-states/dev/snapshots/
    mc cp local/terraform-states/dev/snapshots/terraform.tfstate.20260401-020000 /work/
  "
```

### Restore from NFS (NAS secondary copy)

If MinIO is unavailable, files are mirrored at `/mnt/POOL01/backup_servers` on TrueNAS. Mount the share or browse via TrueNAS UI.

### Restore from a downloaded Restic repo (offline / disaster recovery)

Use this when MinIO **and** the source VM are gone, and you've copied a stack's repo folder (e.g. `stack-gitlab/`) off TrueNAS directly. The folder should contain `config`, `data/`, `index/`, `keys/`, `snapshots/`.

You will need the Restic **repo password** — it lives on the source VM in `/etc/restic/restic.env` as `RESTIC_PASSWORD`. Without it, the repo cannot be decrypted.

> **Note:** `-r .` tells Restic the repo is the current directory (local filesystem repo), so no MinIO/S3 credentials are needed.

#### Windows (cmd.exe)

```cmd
cd C:\Users\hexcon\Desktop\backups\stack-gitlab

REM Set the repo password (or omit and let restic prompt)
set RESTIC_PASSWORD=your-restic-password

REM Sanity check — prints repo config
restic_0.18.1_windows_amd64.exe -r . cat config

REM List snapshots
restic_0.18.1_windows_amd64.exe -r . snapshots

REM Verify repo integrity (recommended)
restic_0.18.1_windows_amd64.exe -r . check

REM Restore latest snapshot into .\restored
restic_0.18.1_windows_amd64.exe -r . restore latest --target .\restored

REM Restore a specific snapshot by ID (from `snapshots` output)
restic_0.18.1_windows_amd64.exe -r . restore abc12345 --target .\restored

REM Restore only a specific path
restic_0.18.1_windows_amd64.exe -r . restore latest --include /opt/gitlab/config --target .\restored
```

#### Windows (PowerShell)

```powershell
cd C:\Users\hexcon\Desktop\backups\stack-gitlab
$env:RESTIC_PASSWORD = "your-restic-password"

.\restic_0.18.1_windows_amd64.exe -r . snapshots
.\restic_0.18.1_windows_amd64.exe -r . check
.\restic_0.18.1_windows_amd64.exe -r . restore latest --target .\restored
```

#### Linux / macOS

```bash
cd ~/backups/stack-gitlab

# Set the repo password (or omit and let restic prompt)
export RESTIC_PASSWORD='your-restic-password'

# Sanity check
restic -r . cat config

# List snapshots
restic -r . snapshots

# Verify repo integrity
restic -r . check

# Restore latest snapshot
restic -r . restore latest --target ./restored

# Restore a specific snapshot by ID
restic -r . restore abc12345 --target ./restored

# Restore only a specific path
restic -r . restore latest --include /opt/gitlab/config --target ./restored
```

Restored files preserve their original absolute paths under `--target`, e.g. `./restored/opt/gitlab/config/...`. Copy them back to the rebuilt VM with `scp` / `rsync` and restart the stack's services.

---

## Adding backup to a new stack

When you create a new stack in the future, follow this pattern:

### Step 1 — Add `backup_client` to the stack playbook

Edit `ansible/playbooks/<stackname>.yml`:
```yaml
- name: Configure <Name> Server
  hosts: stack_<stackname>
  become: true
  roles:
    - common
    - <main_role>
    - backup_client     # ← add this line
```

### Step 2 — Configure backup vars in group_vars

Edit `ansible/inventory/group_vars/stack_<stackname>/main.yml` and add:
```yaml
# ── Backup client ──────────────────────────────────────────────────────────────
backup_bucket:       "stack-<stackname>"
backup_timer_offset: "XX"     # pick a unique minute (00-55), avoid conflicts with table above
backup_paths:
  - /path/to/important/data
  - /another/path
```

**Timer offsets in use** — pick a free slot:

| Minute | Stack |
|---|---|
| 00 | provisioner |
| 10 | dev |
| 30 | backup |
| **35+** | *available* |

### Step 3 — Add the MinIO bucket

Edit `ansible/inventory/group_vars/stack_backup/main.yml` and append to `minio_buckets`:
```yaml
minio_buckets:
  - terraform-states
  - stack-provisioner
  - stack-dev
  - stack-<stackname>    # ← add this
```

Then apply to the backup server:
```bash
make ansible STACK=backup
```

### Step 4 — Deploy the new stack normally

```bash
make deploy STACK=<stackname>
```

The `backup_client` role runs as part of deployment and:
1. Downloads and installs Restic
2. Initialises a Restic repository in MinIO (idempotent — safe if repo already exists)
3. Creates `/etc/restic/restic.env` with MinIO credentials
4. Installs and enables the `restic-backup.service` + `restic-backup.timer`

### Step 5 — Verify

```bash
# SSH to the new VM
ssh debian@<new-vm-ip>
systemctl status restic-backup.timer
restic --env-file /etc/restic/restic.env snapshots
```

---

## Re-running backup configuration on existing VMs

If you update `backup_paths` or `backup_timer_offset` for an existing stack:

```bash
# Apply backup_client changes only
make ansible STACK=<name> TAGS=backup

# Or re-run the full Ansible for that stack
make ansible STACK=<name>
```

The backup_client role is idempotent — Restic init is skipped if the repo already exists, and the systemd unit files are updated in-place.

---

## Changing the MinIO password

1. Update `minio_root_password` in `ansible/inventory/group_vars/stack_backup/main.yml`
2. Update `backup_minio_password` in `ansible/inventory/group_vars/all/main.yml` (or each stack's group_vars if set individually)
3. Apply to backup server: `make ansible STACK=backup`
4. Apply backup_client to all stacks: `make ansible STACK=all TAGS=backup`

---

## File reference

### New files added

```
terraform/stacks/backup/
├── main.tf                                        Terraform: vSphere VM provisioning
├── environments/production.tfvars                 VM sizing (4CPU/4GB/80GB, 10.10.40.30)
└── versions.tf / providers.tf / variables.tf / outputs.tf  (symlinks to _shared/)

ansible/roles/backup_server/
├── defaults/main.yml                              MinIO, NFS, Rclone defaults
├── tasks/main.yml                                 Task orchestration
├── tasks/nfs.yml                                  TrueNAS backup NFS mount
├── tasks/docker.yml                               Docker CE installation
├── tasks/minio.yml                                MinIO deploy + bucket creation
├── tasks/rclone.yml                               Rclone install + cron job
├── tasks/firewall.yml                             UFW: 9000/9001 TCP
├── tasks/healthcheck.yml                          Post-deploy verification
├── handlers/main.yml                              Docker/MinIO restart handlers
└── templates/
    ├── docker-compose.yml.j2                      MinIO Docker Compose definition
    ├── rclone.conf.j2                             Rclone MinIO→NAS config
    └── backup-server.service.j2                   Systemd service wrapper

ansible/roles/backup_client/
├── defaults/main.yml                              Restic, MinIO connection, retention
├── tasks/main.yml                                 Task orchestration
├── tasks/install.yml                              Restic binary install
├── tasks/repo.yml                                 Restic repo init (idempotent)
├── tasks/timer.yml                                Systemd timer setup
├── handlers/main.yml                              Systemd reload handler
└── templates/
    ├── restic-env.j2                              /etc/restic/restic.env credentials file
    ├── restic-backup.service.j2                   Backup service (runs restic + forget)
    └── restic-backup.timer.j2                     Daily timer with configurable offset

ansible/inventory/group_vars/stack_backup/main.yml  Backup server variables
ansible/playbooks/backup.yml                        Backup stack playbook
scripts/backup-states-remote.sh                     Terraform state → MinIO uploader
```

### Modified files

```
Makefile                            deploy-backup, destroy-backup, backup-states-remote targets
versions.env                        RESTIC_VERSION, RCLONE_VERSION, MINIO_CLIENT_VERSION
scripts/lib/common.sh               backup added to VALID_STACKS
ansible/inventory/group_vars/all/main.yml           restic_version, rclone_version lookups
ansible/inventory/group_vars/stack_provisioner/main.yml  minio Caddy entry; backup_client vars
ansible/inventory/group_vars/stack_dev/main.yml     backup_client vars
ansible/playbooks/{dev,provisioner}.yml  backup_client role added
```

---

## Troubleshooting

### MinIO won't start

```bash
ssh debian@10.10.40.30
systemctl status backup-server
docker logs minio --tail 50
# Check disk space
df -h /opt/minio/data
```

### Restic backup fails on a VM

```bash
# Check the service log
journalctl -u restic-backup.service -n 50

# Test connectivity to MinIO
nc -z -w 5 10.10.40.30 9000 && echo "MinIO reachable" || echo "Cannot reach MinIO"

# Check env file is correct
cat /etc/restic/restic.env
restic --env-file /etc/restic/restic.env snapshots
```

### NFS mount unavailable on backup server

```bash
ssh debian@10.10.40.30
df -h | grep nas-backup          # should show the mount
mountpoint -q /mnt/nas-backup    # rc=0 if mounted
# Remount if needed
mount -a
# Check TrueNAS NFS is exporting correctly
showmount -e 10.10.40.11
```

### Rclone sync failing

```bash
ssh debian@10.10.40.30
# Check log
tail -100 /var/log/rclone-backup.log
# Test manually
rclone lsd minio:            # list MinIO buckets
rclone lsd nas-backup:/mnt/nas-backup  # list NAS dest
```

### Terraform state upload fails

```bash
# Check MinIO is up
curl -s http://10.10.40.30:9000/minio/health/live
# Try with explicit password
MINIO_ROOT_PASSWORD=yourpassword make backup-states-remote
```
