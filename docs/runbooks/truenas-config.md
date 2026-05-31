# TrueNAS SCALE — Fresh Configuration Runbook

**Stack:** `truenas` — TrueNAS-Server-1 @ `10.10.40.10`  
**Target version:** TrueNAS SCALE 25.10.x (Dragonfish / Electric Eel)  
**Last updated:** 2026-04-09

---

## Overview

This runbook configures a freshly-installed TrueNAS SCALE instance from scratch. It assumes POOL01 has already been imported and all datasets exist with their original data (the manual install/import is done by hand before this).

It covers:
1. Groups (GIDs preserved from CORE)
2. Service users and SFTP access user
3. Dataset ownership and permissions
4. NFS shares
5. SSH / SFTP hardening (key-only, no passwords)
6. Periodic ZFS snapshot tasks
7. Alerts and SMTP

> **On dataset permissions:** POOL01 was imported from a CORE (FreeBSD) system. The existing dataset permissions are POSIX-mode permissions, not NFSv4 ACLs. TrueNAS SCALE defaults to NFSv4 ACLs on new datasets but will respect whichever ACL type is already on disk. **Do not change the ACL type on any dataset that has existing data** unless you know what you're doing — converting between ACL types rewrites every ACL on the dataset and can be destructive. Verify in Storage → each dataset → Edit → ACL Type before touching permissions.

---

## Phase 1 — Groups

Create all groups before users. Preserving GIDs from CORE ensures NFS clients (Backup-Server, app VMs, etc.) resolve the same numeric IDs without re-chowning their local files.

Navigate to **Credentials → Local Groups → Add**.

The Add Group dialog has these fields:

```
GID                               ← overwrite the auto-assigned value
Name
Privileges                        ← leave blank
Allowed sudo commands             ← leave blank
[ ] Allow all sudo commands
Allowed sudo commands with no password  ← leave blank
[ ] Allow all sudo commands with no password
[ ] SMB Group
```

Create the following groups. Unless noted, all checkboxes are **off** and all text fields are **blank**.

| Group | GID | SMB Group | Purpose |
|---|---|---|---|
| `photos` | `1002` | ☐ | Photos dataset access |
| `repository` | `1003` | ☐ | Repository dataset access |
| `bkrsrvr` | `1005` | ☐ | Backup-Server rclone NFS account |
| `bkprsnl` | `1006` | ☑ | Personal backup SMB access — must be an SMB group for Windows auth |

> **GID:** TrueNAS auto-assigns the next available GID (shown as `3001` or similar). **Overwrite this** with the value from the table — click into the GID field and type the correct number before saving.
>
> **SMB Group:** only `bkprsnl` needs this enabled. It registers the group with the Samba backend so Windows clients can authenticate members of this group against the SMB share.

---

## Phase 2 — Users

The SCALE Add User dialog has the following structure. Fields not mentioned for a given user use their defaults.

```
Username
Allow Access:  [ ] SMB Access  [ ] TrueNAS Access  [ ] Shell Access  [ ] SSH Access
Authentication: Password / Confirm Password / [x] Disable Password
Additional Details: Full Name | Email | Groups | UID | Home Directory
```

> **SSH Public Key** is not available on the Add User screen. After saving, open the user via Edit to find the SSH Public Key field.

### 2.1 Service accounts

Service accounts are used by services (Backup-Server rclone, etc.) to authenticate against NFS shares. They are not interactive users — no access of any kind should be enabled.

Navigate to **Credentials → Local Users → Add**.

#### `bkrsrvr` — Backup-Server rclone

| Field | Value |
|---|---|
| Username | `bkrsrvr` |
| SMB Access | ☐ off |
| TrueNAS Access | ☐ off |
| Shell Access | ☐ off |
| SSH Access | ☐ off |
| Disable Password | ☑ on |
| Full Name | `Backup Server Service` |
| Groups | `bkrsrvr` |
| UID | `1005` |
| Home Directory | `/var/empty` (default) |

> The rclone process on Backup-Server runs as the `debian` user (UID 1000). Configure the NFS share with `Mapall User = bkrsrvr` (see Phase 4) — this maps all client UIDs to the `bkrsrvr` account which owns the dataset.

#### `bkprsnl` — Personal backup Windows Robocopy user

This is the SMB authentication account for the Windows Robocopy job that syncs to `/mnt/POOL01/backup_personal`. Unlike the other service accounts, it needs **SMB Access** and a **password** (Windows Robocopy authenticates with stored credentials, not keys).

| Field | Value |
|---|---|
| Username | `bkprsnl` |
| SMB Access | ☑ **on** |
| TrueNAS Access | ☐ off |
| Shell Access | ☐ off |
| SSH Access | ☐ off |
| Disable Password | ☐ off — set a strong password |
| Password | set a strong password and store it in your password manager |
| Full Name | `Personal Backup` |
| Groups | `bkprsnl` |
| UID | `1006` |
| Home Directory | `/var/empty` (default) |

> Store this password in your password manager. You will enter it into Windows Credential Manager as a saved credential for `\\10.10.40.10\backup_personal` so Robocopy can run unattended. See Phase 4 SMB section and the Windows Robocopy setup in the Appendix.

### 2.2 SFTP access user

One interactive user for SFTP browsing across all datasets.

| Field | Value |
|---|---|
| Username | `nasadmin` |
| SMB Access | ☐ off |
| TrueNAS Access | ☐ off (enable if you also want UI login) |
| Shell Access | ☑ **on** |
| SSH Access | ☑ **on** |
| Disable Password | ☑ **on** — key-only auth (see Phase 5) |
| Full Name | `NAS Admin` |
| Groups | `photos`, `repository`, `bkrsrvr`, `bkprsnl` |
| UID | `1010` (or next available — click pencil to set manually) |
| Home Directory | `/mnt/POOL01/home/nasadmin` |
| Create Home Directory | ☑ on |
| Default Permissions | ☑ on (leave as-is, `700`) |

> **Pre-requisite:** SCALE 25.x requires home directories to be on a data pool — pool mountpoints and system paths are both rejected. Before saving this user, create a home dataset:
>
> **Storage → POOL01 → Add Dataset → Name: `home` → Save** (all other settings default)
>
> Then set Home Directory to `/mnt/POOL01/home/nasadmin` with **Create Home Directory** ticked — SCALE will create the `nasadmin` subdirectory automatically on save.
>
> Configure your SFTP client to open at `/mnt/POOL01` on connect so you land at the pool root, not the home directory:
> - **WinSCP:** Session → Edit → Advanced → Directories → Remote directory: `/mnt/POOL01`
> - **FileZilla:** Site Manager → site → Default remote directory: `/mnt/POOL01`
>
> Dataset access is controlled by group membership (Phase 3), not the home directory setting.

**After saving**, edit `nasadmin` to add the SSH public key:

Credentials → Local Users → `nasadmin` → Edit → scroll to **SSH Public Key** → paste the contents of `~/.ssh/id_truenas.pub` (generated in Phase 5).

---

## Phase 3 — Dataset permissions

POOL01 was imported with existing POSIX permissions from CORE. Verify and correct ownership. The NFS server uses these permissions to enforce access.

Navigate to **Storage → POOL01 → (each dataset) → Edit Permissions** (three-dot menu → Edit Permissions).

> Before editing permissions: check **ACL Type** on each dataset. If it shows `POSIX`, keep it POSIX. If it shows `NFSv4`, decide whether to keep it (NFSv4 ACLs are more powerful but require NFSv4 clients). **Do not switch types** unless you are prepared to re-apply all permissions.

### 3.1 The ownership problem — SFTP vs NFS

When `nasadmin` uploads a file via SFTP, the file is created owned by `nasadmin:nasadmin`. When a service then accesses the same file via NFS (mapped to its own service user), it arrives as "other" — read-only at best, unable to write or cleanly delete.

**The fix is setgid on the directory.** When the setgid bit is set on a directory, any file or subdirectory created inside — regardless of who creates it (SFTP, NFS, shell) — inherits the **group** of the parent directory, not the creator's primary group. This means:

- `nasadmin` uploads via SFTP → file inherits the directory's group
- The NFS client (mapped to that service account) can read/write as a group member
- No ownership conflict

This only works if `nasadmin` is a member of the relevant group (already configured in Phase 2) and files are created with mode `664` not `644`. The difference is nasadmin's umask: use `002` (group-writable) not `022` (group-read-only). Set this in `/home/nasadmin/.bashrc`:

```bash
echo "umask 002" >> /home/nasadmin/.bashrc
```

Or force permissions per-upload in WinSCP/FileZilla (Settings → Transfer → set default permissions to `664`).

Setgid is **not** needed on datasets that are only ever written by a single service (e.g. backup) — those use NFS Mapall which already presents a consistent identity.

### 3.2 Dataset ownership table

In the TrueNAS **Edit Permissions** dialog, permissions are set via checkboxes for **Owner**, **Group**, and **Other**, each with **Read**, **Write**, **Execute** columns.

**Mode `770`** — owner and group full access, others no access:

| | Read | Write | Execute |
|---|---|---|---|
| Owner | ☑ | ☑ | ☑ |
| Group | ☑ | ☑ | ☑ |
| Other | ☐ | ☐ | ☐ |

**Mode `775`** — owner and group full access, others read+execute (browse) only:

| | Read | Write | Execute |
|---|---|---|---|
| Owner | ☑ | ☑ | ☑ |
| Group | ☑ | ☑ | ☑ |
| Other | ☑ | ☐ | ☑ |

---

| Dataset path | Owner | Group | Mode | setgid | Notes |
|---|---|---|---|---|---|
| `/mnt/POOL01/backup_servers` | `bkrsrvr` | `bkrsrvr` | `770` | ✗ | Single writer via NFS Mapall; SFTP not used |
| `/mnt/POOL01/backup_personal` | `bkprsnl` | `bkprsnl` | `770` | ✗ | Single writer via SMB (Windows Robocopy); SFTP not used |
| `/mnt/POOL01/photos` | `nasadmin` | `photos` | `775` | ✓ | Mixed SFTP + NFS; group inheritance keeps files accessible to all group members |
| `/mnt/POOL01/repository` | `nasadmin` | `repository` | `775` | ✓ | As above |

### 3.3 Apply permissions

For each dataset:
1. **Storage → POOL01 → expand tree → three-dot on dataset → Edit Permissions**
2. Set User and Group as per table above
3. Set the mode checkboxes to match the Mode column
4. **Apply permissions recursively** only if you're certain subdirectory ownership is wrong — check first with `ls -la` in the shell on a sample of subdirectories before recursing. Recursive chown on a large dataset is slow and irreversible.

After setting permissions via the UI, apply the correct modes and setgid recursively via the TrueNAS shell (**System Settings → Shell**).

> **Important:** Use `2775` (not `775`) for the `find -type d` command — the `2` prefix sets the setgid bit on every subdirectory, not just the root. Without it, files created in nested subdirectories won't inherit the group.

```bash
# photos — 775 dirs, 664 files, setgid on all dirs
chown -R nasadmin:photos /mnt/POOL01/photos
find /mnt/POOL01/photos -type d -exec chmod 2775 {} \;
find /mnt/POOL01/photos -type f -exec chmod 664 {} \;

# repository — 775 dirs, 664 files, setgid on all dirs
chown -R nasadmin:repository /mnt/POOL01/repository
find /mnt/POOL01/repository -type d -exec chmod 2775 {} \;
find /mnt/POOL01/repository -type f -exec chmod 664 {} \;

# backup_servers — 770 dirs, 660 files (no setgid — single writer via NFS Mapall)
chown -R bkrsrvr:bkrsrvr /mnt/POOL01/backup_servers
find /mnt/POOL01/backup_servers -type d -exec chmod 770 {} \;
find /mnt/POOL01/backup_servers -type f -exec chmod 660 {} \;

# backup_personal — 770 dirs, 660 files (no setgid — single writer via SMB)
chown -R bkprsnl:bkprsnl /mnt/POOL01/backup_personal
find /mnt/POOL01/backup_personal -type d -exec chmod 770 {} \;
find /mnt/POOL01/backup_personal -type f -exec chmod 660 {} \;

# Verify setgid on mixed-access datasets — should show 's' in group execute (drwxrwsr-x)
ls -la /mnt/POOL01/ | grep -E 'photos|repository'
```

---

## Phase 4 — NFS Shares

Navigate to **Sharing → Unix Shares (NFS) → Add**.

### 4.1 NFS shares

Create the following 5 NFS shares via **Sharing → Unix Shares (NFS) → Add**. Fields not listed use defaults.

---

#### `/mnt/POOL01/backup_servers`

| Field | Value |
|---|---|
| Path | `/mnt/POOL01/backup_servers` |
| Description | `Backup-Server rclone target` |
| Networks | `10.10.40.0/24` |
| Mapall User | `bkrsrvr` |
| Mapall Group | `bkrsrvr` |
| Security | `SYS` |

> Backup-Server's rclone runs as `debian` (UID 1000). `Mapall` maps all client UIDs to the `bkrsrvr` account which owns the dataset — simpler and correct for a trusted internal network.

---

#### `/mnt/POOL01/photos`

| Field | Value |
|---|---|
| Path | `/mnt/POOL01/photos` |
| Description | `Photo library` |
| Networks | `10.10.40.0/24` |
| Mapall User | `nasadmin` |
| Mapall Group | `photos` |
| Security | `SYS` |

---

#### `/mnt/POOL01/repository`

| Field | Value |
|---|---|
| Path | `/mnt/POOL01/repository` |
| Description | `Repository storage` |
| Networks | `10.10.40.0/24` |
| Mapall User | `nasadmin` |
| Mapall Group | `repository` |
| Security | `SYS` |

---

### 4.2 SMB share — `backup_personal` (Windows Robocopy)

`backup_personal` is accessed by Windows via SMB, not NFS. Create this share via **Sharing → Windows Shares (SMB) → Add**.

| Field | Value |
|---|---|
| Path | `/mnt/POOL01/backup_personal` |
| Name | `backup_personal` |
| Description | `Personal backup — Windows Robocopy` |
| Enabled | ✓ |
| Purpose | `No presets` |
| Read Only | ☐ off |
| Browsable | ☐ off (hide from network browse list — accessed by direct path) |

Leave all other options at defaults. The `bkprsnl` user (created in Phase 2) authenticates to this share.

**Enable the SMB service:**

**System Settings → Services → SMB → toggle ON → Start Automatically: on**

SMB service settings can be left at defaults for a single-share home lab use case.

**Windows Credential Manager setup** (on the Windows machine running Robocopy):

1. Open **Credential Manager** → **Windows Credentials → Add a Windows credential**
2. Internet or network address: `\\10.10.40.10` (or `\\truenas.int.example.com` after cutover)
3. Username: `bkprsnl`
4. Password: the password you set in Phase 2

Test access before configuring Robocopy:
```
net use \\10.10.40.10\backup_personal /user:bkprsnl
dir \\10.10.40.10\backup_personal
```

**Robocopy command template** (run from Windows Task Scheduler or a `.bat` file):

```bat
robocopy "C:\Users\YourName\Documents" "\\10.10.40.10\backup_personal\Documents" ^
  /MIR /R:3 /W:10 /LOG+:"C:\logs\robocopy-nas.log" /NP /NDL /TEE
```

| Flag | Meaning |
|---|---|
| `/MIR` | Mirror source to destination (copies new, updates changed, **deletes removed**) |
| `/R:3` | Retry 3 times on failure |
| `/W:10` | Wait 10 seconds between retries |
| `/LOG+` | Append to log file |
| `/NP` | No progress percentage (cleaner logs) |
| `/NDL` | Don't log directory names |

> `/MIR` will delete files from the NAS that were deleted on the Windows source. If you want to keep deleted files on the NAS as an archive, use `/E` instead of `/MIR`.

---

### 4.3 Enable the NFS service

**System Settings → Services → NFS → toggle ON → Start Automatically: on**

Configure NFS service settings (**System Settings → Services → NFS → edit icon**):

| Setting | Value |
|---|---|
| Number of threads | 4 (increase to 8 if NFS throughput becomes a bottleneck) |
| NFSv3 | enabled (for older clients and better Mapall compatibility) |
| NFSv4 | enabled |
| NFSv4 DNS domain | `homelab.local` |
| Allow non-root mount | no |
| mountd(8) bind port | *(leave blank)* |
| rpc.statd(8) bind port | *(leave blank)* |
| rpc.lockd(8) bind port | *(leave blank)* |

### 4.3 Verify from a client

From Backup-Server or another Linux machine on VLAN40:

```bash
showmount -e 10.10.40.10
# Expected: 5 NFS paths listed (backup_personal is SMB only, not listed here)

# Test mount
mount -t nfs 10.10.40.10:/mnt/POOL01/backup_servers /tmp/test-mount
ls /tmp/test-mount
umount /tmp/test-mount
```

---

## Phase 5 — SSH and SFTP

SCALE disables root SSH login by default. You'll use the `nasadmin` user (or the TrueNAS `admin` account) for SFTP.

### 5.1 Generate an SSH key pair (if you don't have one)

On your workstation:

```bash
ssh-keygen -t ed25519 -C "nasadmin@homelab" -f ~/.ssh/id_truenas
```

This creates:
- `~/.ssh/id_truenas` — private key (keep on your workstation only)
- `~/.ssh/id_truenas.pub` — public key (paste into TrueNAS)

### 5.2 Add public key to `nasadmin`

**Credentials → Local Users → `nasadmin` → Edit**

- **SSH Public Key:** paste the full contents of `~/.ssh/id_truenas.pub`
- **Password disabled:** confirmed

### 5.3 Configure the SSH service

**System Settings → Services → SSH → edit icon**

| Setting | Value | Reason |
|---|---|---|
| TCP Port | `22` (or `2222` for reduced noise) | Standard; change if you have external exposure |
| Log in as Root with Password | **off** | Root password login is never safe |
| Password Authentication | **off** | Key-only enforces no brute-force surface |
| Allow TCP Port Forwarding | off | Not needed |
| Compress Connections | off | Negligible on LAN |

Enable the service: **System Settings → Services → SSH → toggle ON → Start Automatically: on**

### 5.4 Test SFTP

From your workstation:

```bash
sftp -i ~/.ssh/id_truenas nasadmin@10.10.40.11
# (use temporary IP during burn-in, switch to 10.10.40.10 after cutover)
```

Expected: you're dropped into `/mnt/POOL01` and can `ls` all dataset directories.

```
sftp> ls
backup_personal  backup_servers  photos  repository
sftp> ls backup_servers
(backup files listed)
```

### 5.5 Chroot per-user SFTP (optional — home lab: skip)

If you want to lock SFTP users to a specific directory (e.g., prevent `nasadmin` from browsing outside POOL01), you can configure an OpenSSH chroot in the TrueNAS SSH config override. For a trusted internal network this is not necessary and adds complexity. Skip for now; revisit if external-facing access is ever needed.

### 5.6 SFTP from Windows (WinSCP / FileZilla)

- **Protocol:** SFTP
- **Host:** `10.10.40.10` (production IP after cutover)
- **Port:** `22`
- **Username:** `nasadmin`
- **Key file:** convert `id_truenas` to PuTTY `.ppk` format via PuTTYgen (WinSCP), or load the OpenSSH key directly (FileZilla 3.x supports OpenSSH keys natively)

---

## Phase 6 — Periodic Snapshot Tasks

ZFS snapshots are cheap (copy-on-write, near-instant) and are your first line of defence against accidental deletion. Configure automated snapshot schedules for each dataset.

Navigate to **Data Protection → Periodic Snapshot Tasks → Add**.

### Recommended schedule

| Dataset | Frequency | Keep | Naming pattern | Notes |
|---|---|---|---|---|
| `POOL01` (recursive) | Daily at 00:00 | 30 days | `auto-daily` | Covers all child datasets |
| `POOL01` (recursive) | Weekly (Sunday 01:00) | 52 weeks | `auto-weekly` | 1 year of weekly points |
| `POOL01/backup_servers` | Hourly | 24 hours | `auto-hourly` | Backup data changes frequently |
| `POOL01/backup_personal` | Hourly | 24 hours | `auto-hourly` | Windows Robocopy runs periodically |

> The recursive daily/weekly on the pool root is the simplest starting point — it covers every dataset with a single task. Add per-dataset schedules only where finer granularity is needed (like the backup targets which change every day).

### Create each task

For the **recursive daily** task:

| Field | Value |
|---|---|
| Dataset | `POOL01` |
| Recursive | ✓ |
| Snapshot Lifetime | 30 Days |
| Naming Schema | `auto-%Y-%m-%d_%H-%M` |
| Schedule | Daily (Custom: `0 0 * * *`) |
| Allow Taking Empty Snapshots | off |
| Enabled | ✓ |

For the **recursive weekly** task:

| Field | Value |
|---|---|
| Dataset | `POOL01` |
| Recursive | ✓ |
| Snapshot Lifetime | 52 Weeks |
| Naming Schema | `auto-%Y-%m-%d_%H-%M` |
| Schedule | Weekly (Custom: `0 1 * * 0`) |
| Enabled | ✓ |

For the **hourly backup targets** — create one task for each:

| Field | Value |
|---|---|
| Dataset | `POOL01/backup_servers` (then repeat for `POOL01/backup_personal`) |
| Recursive | ✓ |
| Snapshot Lifetime | 1 Day |
| Naming Schema | `auto-%Y-%m-%d_%H-%M` |
| Schedule | Hourly (Custom: `0 * * * *`) |
| Enabled | ✓ |

### Verify snapshots are being taken

After the first scheduled window passes, confirm:

```bash
zfs list -t snapshot -r POOL01 | head -20
```

Or in the UI: **Storage → Snapshots** — you should see `auto-*` snapshots appearing.

---

## Phase 7 — Alerts and SMTP

Configure email alerting so you're notified of pool degradation, disk failures, and scrub results.

### 7.1 SMTP (send alerts via your email provider)

**System Settings → General → Email → Add**

| Field | Value |
|---|---|
| From Email | `truenas@homelab.local` (or your real address) |
| From Name | `TrueNAS-Server-1` |
| Outgoing Mail Server | your SMTP relay (e.g. OPNsense postfix, or Gmail SMTP) |
| Mail Server Port | 587 (STARTTLS) or 465 (SSL) |
| Security | STARTTLS or SSL depending on port |
| SMTP Authentication | on (if your relay requires it) |
| Username / Password | SMTP credentials |

Click **Send Test Mail** to confirm delivery.

### 7.2 Alert settings

**System Settings → Alert Settings**

Recommended minimum severity thresholds:

| Alert | Threshold |
|---|---|
| Pool status | Warning and above |
| Disk temperature | Warning (typically >45°C) |
| Scrub results | Warning and above |
| Update available | Info |
| SSH login | Warning |

---

## Phase 8 — Post-configuration verification checklist

Run through this before proceeding to Phase 9 (cutover) in the reprovision runbook.

```
[ ] All groups created with correct GIDs
[ ] Service users created (bkrsrvr) with password disabled
[ ] nasadmin user created with SSH public key and all auxiliary groups
[ ] Dataset ownership matches Phase 3 table
[ ] All 6 NFS shares created and visible in showmount -e output
[ ] NFS mount test from Backup-Server succeeds with correct permissions
[ ] SSH service enabled, password auth off, root login off
[ ] SFTP login as nasadmin succeeds from workstation
[ ] SFTP: all dataset directories browseable under /mnt/POOL01
[ ] Periodic snapshot tasks created and at least one test snapshot taken
[ ] Test email alert delivered successfully
[ ] zpool status POOL01 → ONLINE, no errors
[ ] zpool scrub POOL01 → clean (run this in Phase 8 of reprovision runbook)
```

---

## Appendix — Client mount examples

### Backup-Server (`/etc/fstab` entry)

```
10.10.40.10:/mnt/POOL01/backup_servers  /mnt/nas-backup  nfs  rw,hard,intr,timeo=14,retrans=3,nfsvers=3,_netdev  0  0
```

### Windows Robocopy — `backup_personal` (SMB)

```bat
robocopy "C:\Users\YourName\Documents" "\\10.10.40.10\backup_personal\Documents" ^
  /MIR /R:3 /W:10 /LOG+:"C:\logs\robocopy-nas.log" /NP /NDL /TEE
```

Credentials stored in Windows Credential Manager for `\\10.10.40.10` as user `bkprsnl`. See Phase 4.2 for full setup.

> After IP cutover to `10.10.40.10` update any existing `/etc/fstab` entries on client VMs that still reference the old IP or hostname. The NFS path (`/mnt/POOL01/...`) stays the same.
