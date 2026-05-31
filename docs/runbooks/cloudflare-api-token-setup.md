# Cloudflare API Token Setup

This runbook covers creating a scoped Cloudflare API token for Caddy to obtain
Let's Encrypt wildcard certificates via DNS-01 challenge.

## Prerequisites

- Cloudflare account with `example.com` zone active
- Access to the Cloudflare dashboard

## Steps

### 1. Navigate to API Tokens

1. Log in to the [Cloudflare dashboard](https://dash.cloudflare.com)
2. Click your profile icon (top right) > **My Profile**
3. Select **API Tokens** from the left sidebar

### 2. Create a Custom Token

1. Click **Create Token**
2. Select **Create Custom Token** (at the bottom, not one of the templates)
3. Configure the token:

| Field | Value |
|-------|-------|
| **Token name** | `caddy-dns-homelab` |
| **Permissions** | Zone > DNS > **Edit** |
| **Zone Resources** | Include > Specific zone > `example.com` |
| **IP Address Filtering** | (optional) Restrict to provisioner's public IP |
| **TTL** | (optional) Leave blank for no expiry |

4. Click **Continue to summary**
5. Click **Create Token**
6. **Copy the token immediately** — it will not be shown again

### 3. Verify the Token

Run this from any machine with internet access:

```bash
curl -X GET "https://api.cloudflare.com/client/v4/user/tokens/verify" \
  -H "Authorization: Bearer YOUR_TOKEN_HERE" \
  -H "Content-Type: application/json"
```

Expected response:
```json
{
  "result": { "status": "active" },
  "success": true
}
```

### 4. Find Your Zone ID (optional)

If you need the zone ID for `CLOUDFLARE_ZONE_ID` in `vsphere.env`:

1. In the Cloudflare dashboard, select the `example.com` zone
2. Scroll down on the **Overview** page
3. The **Zone ID** is in the right sidebar under **API**

Alternatively:
```bash
curl -X GET "https://api.cloudflare.com/client/v4/zones?name=example.com" \
  -H "Authorization: Bearer YOUR_TOKEN_HERE" \
  -H "Content-Type: application/json" | jq '.result[0].id'
```

## Usage

The token is **never stored in files**. It is prompted interactively when running:

```bash
make deploy-provisioner
```

For automation or re-running Ansible only, pre-export it:

```bash
export CLOUDFLARE_API_TOKEN=your-token
make ansible STACK=provisioner
```

The token is cleaned up from the shell environment when the deploy script exits.

## Security Notes

- The token is scoped to **DNS Edit on example.com only** — it cannot access other zones or Cloudflare settings
- The token is passed to the Caddy Docker container as an environment variable
- Docker persists the container environment, so Caddy retains the token across container restarts
- If the token is rotated, re-run `make deploy-provisioner` or `make ansible STACK=provisioner` with the new token
