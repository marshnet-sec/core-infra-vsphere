# Caddy Certificate Management

This runbook covers how TLS certificates work in the Caddy reverse proxy setup,
how to add new services, and how to troubleshoot certificate issues.

## How It Works

1. Caddy runs on the provisioner VM (10.10.40.5) as a Docker container
2. On startup, Caddy requests a wildcard certificate for `*.int.example.com` from Let's Encrypt
3. To prove domain ownership, Caddy uses the **DNS-01 challenge**: it creates a TXT record in Cloudflare DNS via the API token
4. Let's Encrypt verifies the TXT record and issues the certificate
5. Caddy stores the certificate in `/opt/caddy/data` (Docker volume) and automatically renews it before expiry (certificates are valid for 90 days, Caddy renews at ~30 days remaining)

**Only the provisioner VM needs internet access** — backend services can be fully air-gapped.

## Certificate Storage

Certificates are persisted in the Docker volume mounted at `/opt/caddy/data`.
This survives container restarts and redeployments.

```bash
# On the provisioner VM
sudo ls /opt/caddy/data/caddy/certificates/
```

## Adding a New Service

1. Edit `ansible/inventory/group_vars/provisioner/main.yml` and add an entry to `caddy_services`:

   ```yaml
   caddy_services:
     # ... existing services ...
     - name: newservice
       domain: newservice.int.example.com
       backend: "http://10.10.40.XX:PORT"
   ```

2. Re-run Ansible (caddy tag only — skips common/provisioner roles):
   ```bash
   export CLOUDFLARE_API_TOKEN=your-token
   make ansible STACK=provisioner TAGS=caddy
   ```

   Or run the full provisioner playbook if you also want to update other roles:
   ```bash
   make ansible STACK=provisioner
   ```

3. Add OPNsense DNS override if not using wildcard (see `opnsense-dns-setup.md`)

4. Verify:
   ```bash
   curl -v https://newservice.int.example.com
   ```

No new certificate is needed — the existing wildcard `*.int.example.com` covers all subdomains.

## Removing a Service

1. Remove the entry from `caddy_services` in group_vars
2. Re-run Ansible: `make ansible STACK=provisioner`
3. Optionally remove the OPNsense DNS override

## Troubleshooting

### Check Caddy Logs

```bash
# On the provisioner VM
docker logs caddy
docker logs caddy --tail 50 -f   # follow live
```

### Check Certificate Status

```bash
# From any LAN client with DNS configured
curl -vI https://gitlab.int.example.com 2>&1 | grep -A5 "Server certificate"
```

### Force Certificate Renewal

```bash
# On the provisioner VM
docker exec caddy caddy reload --config /etc/caddy/Caddyfile
```

Or restart the entire stack:
```bash
cd /opt/caddy
docker compose down && docker compose up -d
```

### Common Issues

| Symptom | Cause | Fix |
|---------|-------|-----|
| `TLS handshake error` | Certificate not yet obtained | Check logs; Caddy may still be waiting for DNS propagation (up to 2 minutes) |
| `DNS challenge failed` | Invalid Cloudflare API token | Verify token: `curl -H "Authorization: Bearer $TOKEN" https://api.cloudflare.com/client/v4/user/tokens/verify` |
| `too many certificates` | Let's Encrypt rate limit hit | Wait 1 hour, or switch to staging CA for testing |
| `connection refused` | Caddy not running or firewall blocking | Check `docker ps`, check UFW: `sudo ufw status` |
| `502 Bad Gateway` | Backend service unreachable | Verify the backend IP:port is accessible from the provisioner |

### Staging vs Production

For testing, use the Let's Encrypt staging CA to avoid rate limits:

1. Set in `ansible/inventory/group_vars/provisioner/main.yml`:
   ```yaml
   caddy_acme_ca: "https://acme-staging-v02.api.letsencrypt.org/directory"
   ```
2. Re-run: `make ansible STACK=provisioner`
3. Staging certs are not trusted by browsers (you'll see a warning) but confirm the flow works

Switch back to production by removing or emptying `caddy_acme_ca` and re-running Ansible.

## Let's Encrypt Rate Limits

- **50 certificates per registered domain per week** (example.com)
- Wildcard certificates count as 1 certificate
- Renewals are exempt from the limit
- The staging CA has much higher limits — use it for testing

Since we use a single wildcard cert, rate limits are not a concern for normal operations.

## Rotating the Cloudflare API Token

If you need to rotate the token (e.g., compromise or policy):

1. Create a new token in Cloudflare (see `cloudflare-api-token-setup.md`)
2. Re-deploy with the new token:
   ```bash
   make deploy-provisioner    # will prompt for new token
   ```
3. Revoke the old token in the Cloudflare dashboard
