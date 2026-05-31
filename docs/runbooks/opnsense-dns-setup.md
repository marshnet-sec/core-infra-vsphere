# OPNsense DNS Setup for int.example.com

This runbook covers configuring OPNsense Unbound DNS to resolve `*.int.example.com`
to the Caddy reverse proxy on the provisioner VM (10.10.40.5).

## Why This Is Needed

Without this override, LAN clients querying `gitlab.int.example.com` would ask
Cloudflare's public DNS, which has no A records for internal IPs. By adding a
domain override in OPNsense's Unbound resolver, all `*.int.example.com` queries
resolve to the Caddy host on the local network — this is called **split-horizon DNS**.

## Prerequisites

- OPNsense admin access
- Caddy running on the provisioner VM (10.10.40.5)
- LAN clients using OPNsense as their DNS resolver

## Steps

### 1. Add a Host Override (Wildcard)

1. Log in to the OPNsense web UI
2. Navigate to **Services > Unbound DNS > Overrides**
3. Under **Host Overrides**, click **+** to add a new entry:

| Field | Value |
|-------|-------|
| **Host** | `*` |
| **Domain** | `int.example.com` |
| **Type** | `A or AAAA` |
| **IP** | `10.10.40.5` |
| **Description** | `Caddy reverse proxy - wildcard for internal services` |

4. Click **Save**
5. Click **Apply Changes**

> **Note:** If OPNsense does not support wildcard (`*`) host overrides in your
> version, you will need to add individual host overrides for each service
> (gitlab, nextcloud, grafana, etc.). See the fallback section below.

### 2. Fallback — Individual Host Overrides

If wildcard overrides are not supported, add one entry per service:

| Host | Domain | IP |
|------|--------|----|
| `gitlab` | `int.example.com` | `10.10.40.5` |
| `nextcloud` | `int.example.com` | `10.10.40.5` |
| `grafana` | `int.example.com` | `10.10.40.5` |
| `prometheus` | `int.example.com` | `10.10.40.5` |
| `alertmanager` | `int.example.com` | `10.10.40.5` |
| `wazuh` | `int.example.com` | `10.10.40.5` |
| `minio` | `int.example.com` | `10.10.40.5` |
| `sso` | `int.example.com` | `10.10.40.5` |
| `unifi` | `int.example.com` | `10.10.40.5` |
| `vault` | `int.example.com` | `10.10.40.5` |
| `vaultwarden` | `int.example.com` | `10.10.40.5` |

All entries point to the provisioner (10.10.40.5) because Caddy handles TLS
termination and proxying to the correct backend based on the hostname.

### 3. Verify DNS Resolution

From any LAN client:

```bash
# Should resolve to 10.10.40.5
nslookup gitlab.int.example.com

# Or with dig
dig gitlab.int.example.com @10.10.40.1 +short
# Expected: 10.10.40.5
```

Replace `10.10.40.1` with your OPNsense LAN IP if different.

### 4. Verify End-to-End

After DNS is working and Caddy has obtained its certificate:

```bash
curl -v https://gitlab.int.example.com
```

You should see:
- TLS handshake with a valid Let's Encrypt certificate for `*.int.example.com`
- HTTP response proxied from the backend service

## VLAN Considerations

All VLANs that need access to `*.int.example.com` services must:

1. Use OPNsense as their DNS resolver (or have DNS forwarded to it)
2. Have firewall rules allowing traffic to the provisioner VM (10.10.40.5) on ports 80 and 443

This should already work for VLAN40 (servers) clients. For other VLANs, check
the OPNsense firewall rules allow traffic to 10.10.40.5:443.

## Adding New Services

When a new service is added to `caddy_services` in
`ansible/inventory/group_vars/provisioner/main.yml`:

1. Re-run Ansible: `make ansible STACK=provisioner`
2. Add the host override in OPNsense (if not using wildcard)
3. Verify: `curl https://newservice.int.example.com`
