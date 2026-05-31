# Firewall Lockdown — Restricting Backend Ports to Caddy

> Per-stack toggle that scopes Docker-published backend ports to the
> Caddy upstream IP only. Default off, opt-in post-bringup.

## What it does

Every Caddy-fronted service publishes a backend HTTP port (e.g.
Vaultwarden on `8222`, Keycloak on `8180`). By default these are reachable
from any device on the LAN — which is convenient during bringup but
bypasses every Caddy-level protection (TLS termination, CrowdSec bouncer,
forward-auth/SSO gates, rate limiting).

Lockdown adds iptables rules that allow the backend port only from the
Provisioner IP (where Caddy lives), so the only path becomes:

```
Browser → https://<service>.int.example.com → Caddy → backend
                                              ▲
                                              │
                          all other paths now refused
```

Anyone hitting `http://<vm-ip>:<port>` directly gets a TCP timeout instead
of a working response.

## Why two firewall layers (UFW + iptables DOCKER-USER)

Docker bypasses UFW. When Docker publishes a port via `ports: 8222:80` in
a compose file, it installs a DNAT rule in the iptables `nat` table that
fires *before* UFW gets to evaluate. UFW rules on port 8222 never see
Docker traffic.

The fix is iptables' `DOCKER-USER` chain — Docker's documented operator
hook that runs first in the FORWARD chain (before any Docker-managed
chains). Lockdown rules go there, scoped via `-m conntrack --ctorigdstport`
so they match the *original* destination port (8222) rather than the
post-DNAT container port (80).

The role keeps UFW rules too — they govern non-Docker host listeners
(SSH, the Vault binary running directly on the host, etc.).

## Usage

```bash
make enable-lockdown  STACK=vaultwarden   # one stack
make enable-lockdown  STACK=all           # every stack in LOCKDOWN_STACKS
make disable-lockdown STACK=vaultwarden   # rollback (e.g. for debugging)
make disable-lockdown STACK=all
```

State is persisted to `ansible/inventory/group_vars/stack_<name>/main.yml`
as `firewall_lockdown_enabled: true|false`, so it survives subsequent
`make ansible STACK=<name>` runs. The role's `firewall.yml` runs both
the open-mode and lockdown-mode rules every play, with `delete:` toggled
by the flag — so the transition is idempotent in either direction.

## Verifying

After enabling lockdown on a stack, three checks should hold:

```bash
# From the Provisioner (allowed) — should work
ssh debian@10.10.40.5 'curl http://<vm-ip>:<port>/...'

# From any other VM — should time out
ssh debian@10.10.40.35 'timeout 5 curl http://<vm-ip>:<port>/...'

# Public HTTPS via Caddy — should still work
curl https://<service>.int.example.com/...
```

The DOCKER-USER chain on the locked VM should show three rules per port:

```bash
ssh debian@<vm-ip> 'sudo iptables -L DOCKER-USER -n -v'
# 1. ACCEPT  source <provisioner-ip>     ctorigdstport <port>  /* allow */
# 2. ACCEPT  ctstate ESTABLISHED,RELATED ctorigdstport <port>  /* estab */
# 3. DROP                                ctorigdstport <port>  /* drop  */
```

Rule 1 lets Caddy initiate connections. Rule 2 lets the container's
return traffic out (without it, SYN-ACK from the container would be
DROPped). Rule 3 catches everything else.

## Reboot caveat

DOCKER-USER rules are NOT persisted across reboots. We can't use
`iptables-persistent` because installing it triggers UFW removal on
Debian (the two packages conflict). After a VM reboot, re-run
`make ansible STACK=<name>` to re-apply the lockdown rules.

A systemd oneshot to apply on boot is a future enhancement — until
then, the operational pattern is: reboot VM → re-run Ansible.

## Stacks supported

Listed in the `LOCKDOWN_STACKS` Makefile variable. As of writing:

| Stack | Locked port(s) | Notes |
|---|---|---|
| vaultwarden | 8222 | proof of concept |

### Stacks intentionally NOT supported

| Stack | Reason |
|---|---|
| vault | Service tokens hit Vault directly from any VM — locking to Provisioner would break that |
| backup (MinIO API) | Restic clients on every VM hit the MinIO API directly |
| unifi | No Caddy in front; accessed directly by design |

For services with mixed direct/Caddy traffic (e.g. MinIO has both an
admin console behind Caddy AND an API hit directly), the admin console
port could be locked while the API stays open — but that requires a
per-port `lockdown_from` configuration, not implemented today.

## Extending to another stack

1. Add the stack name to `LOCKDOWN_STACKS` in the Makefile.
2. In the role's `defaults/main.yml`, add `lockdown_from:
   "{{ provisioner_server_ip }}"` to the relevant ports in
   `<stack>_firewall_ports`.
3. In the role's `tasks/firewall.yml`, replace the single
   `ufw allow port` task with the four-task pattern:
   - UFW open-mode (`delete: when lockdown ON`)
   - UFW lockdown-mode (`delete: when lockdown OFF`)
   - UFW always-open fallback (for ports without `lockdown_from`)
   - DOCKER-USER add/remove pairs for each rule (estab, allow, drop)
4. Use `vaultwarden/tasks/firewall.yml` as a template — the structure
   transfers directly with one find/replace of the comment string.
5. Make the firewall include in `tasks/main.yml` use the `apply: tags:`
   pattern so `TAGS=firewall` actually reaches the inner tasks
   (otherwise the include runs but the inner tasks get filtered out —
   classic `include_tasks` gotcha).

## Troubleshooting

| Symptom | Likely cause | Action |
|---|---|---|
| `make enable-lockdown` succeeds but direct hits still work | `include_tasks` filtered out the inner tasks under `TAGS=firewall` — use `apply: tags:` block in main.yml | See "Extending" step 5 |
| Provisioner gets HTTP 000 / connection hangs | DOCKER-USER missing the ESTABLISHED,RELATED rule — return traffic is being DROPped | Re-run `make ansible STACK=<name>` (re-applies all three rules) |
| UFW module fails with "Failed to find required executable ufw" | `iptables-persistent` was installed and uninstalled UFW (they conflict on Debian) | `apt-get install -y ufw` on the VM, then re-run Ansible. The role no longer installs iptables-persistent for this reason |
| Rules duplicate on each Ansible run | The `iptables -C` check doesn't include the comment match | The check command must include `-m comment --comment "<exact comment>"` to match the rule that's actually inserted |
| All connections to port DROPped including from Provisioner | Wrong rule order — the DROP rule sits before the ACCEPT | DROP must be appended (`-A`), ACCEPTs must be inserted (`-I`). Check `iptables -L DOCKER-USER --line-numbers` |
| After VM reboot, lockdown is gone | DOCKER-USER not persisted across reboots (known limitation) | Re-run `make ansible STACK=<name>`. See "Reboot caveat" above |
