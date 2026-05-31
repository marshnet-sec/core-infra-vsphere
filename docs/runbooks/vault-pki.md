# Vault PKI — Internal Certificate Authority

> Runbook for the Vault-backed internal CA. Issues short-lived leaves to
> services running inside the estate. Distinct from Caddy's Let's Encrypt
> wildcard (which still terminates TLS for browser-facing routes).

## Why Vault PKI (and not step-ca)

The original future-work sketch in [DOCUMENTATION.md](../../DOCUMENTATION.md)
proposed step-ca first, then "graduate" to Vault PKI. We skipped step-ca
for two reasons:

1. **Vault is already running** with the operator workflow we'd have had
   to learn for step-ca. Spinning up a second secrets daemon to replace
   it later is churn for no gain.
2. **One backup target, one set of unseal keys, one OIDC integration.**
   PKI is a Vault secrets engine — adding it costs zero new processes,
   no new VM, and reuses the existing Raft snapshot backup path.

## How it works (mental model)

A PKI ("public key infrastructure") is a chain of trust. Every cert is
signed by another cert higher up the chain, all the way to a **root** that
clients trust unconditionally because it's been pre-installed in their
trust store.

```
Homelab Internal Root CA            ◄── installed in every VM's trust store
   │  (signs)
   ▼
Homelab Internal Intermediate CA    ◄── lives in Vault, never leaves
   │  (signs)
   ▼
loki.svc.example.com (leaf, 7d)      ◄── what services actually present
```

**Why a client trusts a leaf cert it's never seen before:** the client
doesn't validate the leaf directly. It walks the chain — leaf → signed by
intermediate → signed by root — and stops when it hits a cert it already
trusts (the root, in `/etc/ssl/certs/`). If every signature checks out,
the leaf is trusted.

**Why the root never signs leaves directly:** the root is offline-style
(its key only ever moves when an intermediate is signed once every few
years). Day-to-day issuance churns the intermediate, which is recoverable
if compromised. Compromising the root means re-installing trust on every
device — a much bigger blast radius.

### What happens when you issue a cert

`make vault-pki-issue HOSTNAME=app.svc.example.com` does this end-to-end:

1. SSH to the Vault VM (uses the unsealed Vault on localhost).
2. POST to `pki_int/issue/internal` with the hostname. Vault:
   - Generates a fresh keypair.
   - Builds a CSR for `app.svc.example.com` (allowed because the role
     permits `*.svc.example.com`).
   - Signs the CSR with the intermediate's private key.
   - Returns `{ certificate, private_key, ca_chain, issuing_ca }`.
3. Writes `cert.pem`, `key.pem`, `chain.pem` to `outputs/pki/<hostname>/`.

The intermediate's private key never leaves Vault. The leaf's private key
only ever exists on the issuing host's disk and the consumer's disk.

### What happens when a client validates that cert

Service presents `cert.pem` (the leaf) and ideally also `chain.pem` (the
intermediate). The client:

1. Reads the leaf's "issuer" field — points to the intermediate.
2. Verifies the leaf's signature using the intermediate's public key
   (from the chain bundle).
3. Reads the intermediate's "issuer" field — points to the root.
4. Looks up the root in its local trust store (`/etc/ssl/certs/`).
5. Verifies the intermediate's signature using the root's public key.
6. If every signature validates and no cert is expired, the leaf is
   trusted.

This is why the `internal_ca` Ansible task only needs to install the root
on each VM — the intermediate travels with each leaf cert via the chain.

### What ACME adds

ACME (RFC 8555, what Let's Encrypt uses) is a protocol for clients to
request certs without a human in the loop. Vault's `pki_int/acme/`
endpoint speaks ACME, so any client (Caddy, cert-manager, acme.sh) can:

1. Hit `/v1/pki_int/acme/directory` to discover the endpoints.
2. Solve a challenge (HTTP-01 by default — Vault expects the client
   to serve a token at `http://<hostname>/.well-known/acme-challenge/<token>`).
3. Receive a signed cert, automatically.

Same chain as `vault-pki-issue`, but the client handles renewal itself
on a timer instead of relying on Ansible re-runs. Per-route opt-in —
see "Boundaries" below for when it's worth wiring up.

## Architecture

Two-tier PKI. Both mounts live inside the existing Vault VM at
[10.10.40.65](../../infra.env):

```
pki/                    Root CA       — 10y, signs ONLY the intermediate
└── pki_int/            Intermediate  — 5y, signs every leaf cert
    ├── roles/internal  → 7d default leaf TTL, 30d max
    └── acme/directory  → RFC 8555 ACME endpoint (opt-in clients)
```

**Why two tiers**: a compromised intermediate is recoverable by re-signing
it from the still-trusted root. A compromised root means rebuilding every
trust store on every VM — much more expensive.

**Why short leaves**: a 7-day cert that's been exfiltrated stops being
useful in a week. Revocation (CRL/OCSP) is hard to get right on a homelab
scale and rarely matters when leaves age out faster than incident response.

## Boundaries — what Vault PKI is and isn't for

| Use case | Issuer | Why |
|----------|--------|-----|
| `*.int.example.com` browser routes (Caddy) | Let's Encrypt via Cloudflare DNS-01 | Personal devices already trust LE; no need to install our root |
| Service-to-service mTLS, internal APIs | **Vault PKI** | Short leaves, cheap to rotate, no DNS round-trip |
| `*.svc.example.com` (future internal-only namespace) | **Vault PKI** | Never needs to be browser-trusted |
| Future Caddy routes that aren't user-browsed (e.g. the Vault API itself, internal Loki) | Either | Operator's call — both work via Caddy's per-site `acme_ca` |

**Caddy's existing wildcard for `*.int.example.com` stays on Let's Encrypt.**
Wiring it to Vault ACME would force every personal device to trust our root
CA just to load grafana/nextcloud — a UX regression for "long-term simple."

## Lifecycle

### 1. Bootstrap (one-time)

Pre-requisites: Vault deployed, initialised, unsealed.

```bash
make vault-pki-bootstrap
```

What this does (idempotent — re-running on a bootstrapped Vault is a no-op):

1. Mounts `pki/` (max-lease 10 y) and `pki_int/` (max-lease 5 y).
2. Generates the root CA (RSA-4096, CN = "Homelab Internal Root CA").
3. Generates an intermediate CSR, signs it against the root, imports the
   signed bundle back into `pki_int/`.
4. Configures issuer URLs on both mounts so `curl
   https://vault.int.example.com/v1/pki/ca/pem` returns the cert chain.
5. Creates the `internal` issuance role bound to the domains in
   [vault_pki_allowed_domains](../../ansible/roles/vault/defaults/main.yml).
6. Writes the `pki-issuer` policy (used by AppRole bindings later).
7. Enables ACME on `pki_int` so future automation can pull certs without
   an Ansible round-trip.

The role logs the four canonical URLs at the end:

```
Root CA:          https://vault.int.example.com/v1/pki/ca/pem
Intermediate CA:  https://vault.int.example.com/v1/pki_int/ca/pem
Issuance role:    pki_int/issue/internal
ACME directory:   https://vault.int.example.com/v1/pki_int/acme/directory
```

### 2. Distribute the root cert

```bash
make vault-pki-distribute
```

This pulls `http://10.10.40.65:8200/v1/pki/ca/pem` on every VM and
installs it to `/usr/local/share/ca-certificates/homelab-internal-root.crt`,
then runs `update-ca-certificates`.

**Why this convenience target exists**: `make ansible STACK=all
TAGS=internal_ca` only iterates `DEPLOYABLE_STACKS` — it skips the
explicit-only stacks (provisioner, backup, monitoring, vault). The
`vault-pki-distribute` target runs the deployable sweep first, then
loops over each explicit-only stack that has an inventory file.
Idempotent — silently no-ops on stacks where the cert is already current.

**Why direct HTTP instead of the Caddy URL**: bootstrapping over
`https://vault.int.example.com` would chain on three things we can't
guarantee on day 0 — DNS overrides on OPNsense, Caddy already up, and
the Let's Encrypt chain in the system trust store. Direct HTTP to the
Vault VM on the LAN bypasses all three. The data is a public root cert,
so HTTP-over-LAN is fine. (You can still override
`internal_ca_root_url` to an `https://` value if you want — the
validate_certs flag flips automatically based on the scheme.)

The task is gated by [internal_ca_enabled](../../ansible/roles/common/defaults/main.yml)
(default `true`). Silently no-ops when Vault PKI is unreachable, so a fresh
estate where PKI hasn't been bootstrapped yet doesn't fail this task — it
emits a `debug` message saying "Vault PKI not reachable" and continues
the play. This means subsequent roles (vaultwarden, monitoring_client,
crowdsec_agent, backup_client) still run normally; the trust store update
just gets retried on the next deploy or distribute call.

### 3. Issue a leaf cert

For one-off certs, use the helper script:

```bash
make vault-pki-issue HOSTNAME=app.svc.example.com
make vault-pki-issue HOSTNAME=loki.int.example.com TTL=720h   # 30 days
```

Output lands under `outputs/pki/<hostname>/`:

```
outputs/pki/app.svc.example.com/
├── cert.pem    # Leaf cert
├── key.pem     # Private key (chmod 600)
└── chain.pem   # Intermediate + root, in that order
```

For automation, an AppRole bound to the `pki-issuer` policy can call
`vault write pki_int/issue/internal common_name=...` directly without the
SSH round-trip.

### 4. Use the ACME endpoint (optional)

Any RFC 8555 client (Caddy, cert-manager, acme.sh, lego) can pull a cert
without going through `vault-pki-issue.sh`:

```bash
# acme.sh example
acme.sh --server https://vault.int.example.com/v1/pki_int/acme/directory \
        --issue -d app.int.example.com
```

Caddy:
```caddyfile
app.int.example.com {
  tls {
    ca https://vault.int.example.com/v1/pki_int/acme/directory
  }
  reverse_proxy http://10.10.40.50:8080
}
```

The default Caddyfile in this repo does NOT use Vault ACME — see the
"Boundaries" table above for why. Per-route opt-in is intentional.

## Rotation

| Cert | Lifetime | Action when ≤ 6 months left |
|------|---------:|-----------------------------|
| Leaves | 7d (default), 30d (max) | Re-issue. They're disposable. |
| Intermediate | 5y | `vault write pki/root/sign-intermediate ...` against the existing root, replace via `pki_int/intermediate/set-signed`. Old leaves remain valid until they age out. |
| Root | 10y | The "clock tower" exercise. Generate a new root, cross-sign the existing intermediate, distribute new root via the `internal_ca` task. Plan a maintenance window. |

There's no `make vault-pki-rotate-int` yet — when the time comes (≈2030),
the manual flow above is one short script. Adding the helper as a one-shot
PR when somebody actually needs it beats writing it now and having it rot.

## Troubleshooting

| Symptom | Likely cause | Action |
|---------|--------------|--------|
| `make vault-pki-bootstrap` exits silently mid-play | Vault is sealed | `make vault-init` or unseal manually; re-run bootstrap. The role's `meta: end_play` on a sealed Vault is by design. |
| Play log shows "Vault PKI not reachable" on every VM | PKI not bootstrapped yet, OR firewall blocks 10.10.40.65:8200 from this VLAN | First case: run `make vault-pki-bootstrap`. Second case: confirm the OPNsense rule that lets the agent's VLAN reach VLAN40-SERVERS (the same rule used for Wazuh agent → manager and CrowdSec agent → LAPI). |
| `update-ca-certificates: 0 added` after `internal_ca` task | Cert already in trust store (idempotent) | None — that's the success case. |
| `curl: SSL certificate problem` to a `*.svc.example.com` URL from a VM | Internal CA task hasn't run on this VM | `make ansible STACK=<name> TAGS=internal_ca`, or `make vault-pki-distribute` to do every VM at once. |
| ACME client gets 404 from `/v1/pki_int/acme/directory` | `vault_pki_acme_enabled=false` or Vault < 1.14 | Confirm `vault read pki_int/config/acme`; bump VAULT_VERSION if older than 1.14. |
| Leaf cert rejected by client with "bad certificate" | Client doesn't trust the chain | The chain.pem from `vault-pki-issue.sh` includes intermediate + root — feed BOTH to the client (or rely on the system trust store after `internal_ca` task). |
| Vault VM itself doesn't have the root cert in its trust store | First `make deploy-vault` ran while Vault was still starting up — the probe failed | `make ansible STACK=vault TAGS=internal_ca` (or `make vault-pki-distribute`). Idempotent. |

## Related

- [vault-server.md](vault-server.md) — Vault VM lifecycle (init, unseal, backup)
- [secrets-migration.md](secrets-migration.md) — Migrating plaintext `secrets.env` keys
- [vaultwarden.md](vaultwarden.md) — Human-facing password manager (different stack, similar trust theme)
