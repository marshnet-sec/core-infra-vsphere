# Services Directory

Quick-navigation reference for every service exposed via the Caddy reverse proxy
on the Provisioner (10.10.40.5). All `*.int.example.com` hostnames resolve via
the OPNsense internal DNS override and terminate TLS on Caddy with the
Cloudflare wildcard certificate.

> Source of truth: [stack_provisioner/main.yml](../ansible/inventory/group_vars/stack_provisioner/main.yml) (`caddy_services`) and [infra.env](../infra.env).

---

## VMs

| Host | IP | VLAN | Stack |
| --- | --- | --- | --- |
| Provisioner-Server | 10.10.40.5  | VLAN40-SERVERS | provisioner |
| Backup-Server     | 10.10.40.30 | VLAN40-SERVERS | backup |
| Monitoring-Server | 10.10.40.35 | VLAN40-SERVERS | monitoring |
| Dev-Server        | 10.10.40.50 | VLAN40-SERVERS | dev |
| UniFi-Server      | 10.10.10.20 | VLAN10-MGMT    | unifi |
| GitLab-Server     | 10.10.40.40 | VLAN40-SERVERS | gitlab |
| Nextcloud-Server  | 10.10.40.45 | VLAN40-SERVERS | nextcloud |
| Keycloak-Server   | 10.10.40.60 | VLAN40-SERVERS | keycloak |
| Vault-Server      | 10.10.40.65 | VLAN40-SERVERS | vault |
| Security-Onion    | 10.10.40.55 | VLAN40-SERVERS | security_onion (ISO install) |
| TrueNAS (external)| 10.10.40.11 | VLAN40-SERVERS | — |

---

## Web UIs (via Caddy)

### Storage & Backup
| Service  | URL                                                    | Backend                       |
| ---      | ---                                                    | ---                           |
| TrueNAS  | [https://truenas.int.example.com](https://truenas.int.example.com) | http://10.10.40.11           |
| MinIO    | [https://minio.int.example.com](https://minio.int.example.com)     | http://10.10.40.30:9001      |

### Monitoring & SIEM
| Service      | URL                                                              | Backend                        |
| ---          | ---                                                              | ---                            |
| Grafana      | [https://grafana.int.example.com](https://grafana.int.example.com)           | http://10.10.40.35:3000        |
| Prometheus   | [https://prometheus.int.example.com](https://prometheus.int.example.com)     | http://10.10.40.35:9090        |
| Alertmanager | [https://alertmanager.int.example.com](https://alertmanager.int.example.com) | http://10.10.40.35:9093        |
| Wazuh        | [https://wazuh.int.example.com](https://wazuh.int.example.com)               | https://10.10.40.35:5601       |
| Security Onion SOC | [https://securityonion.int.example.com](https://securityonion.int.example.com) | https://10.10.40.55            |

### Network
| Service | URL                                                      | Backend                   |
| ---     | ---                                                      | ---                       |
| UniFi   | [https://unifi.int.example.com](https://unifi.int.example.com) | https://10.10.10.20:11443 |

### Developer Tools
| Service | URL                                                            | Backend             |
| ---     | ---                                                            | ---                 |
| GitLab  | [https://gitlab.int.example.com](https://gitlab.int.example.com) | http://10.10.40.40  |

Git over SSH: `ssh://git@gitlab.int.example.com:22/<namespace>/<repo>.git`
(served by the host sshd on the GitLab VM via `AuthorizedKeysCommand`, not via Caddy).

### Identity & SSO
| Service  | URL                                                        | Backend                  |
| ---      | ---                                                        | ---                      |
| Keycloak | [https://sso.int.example.com](https://sso.int.example.com) | http://10.10.40.60:8180  |
| Vault    | [https://vault.int.example.com](https://vault.int.example.com) | http://10.10.40.65:8200 |

OIDC provider for the `homelab` realm. Phase 1 consumers: GitLab, Nextcloud,
Grafana, MinIO console. (Security Onion SOC is **not** in this list — its OIDC
is a Pro-licensed feature; see [runbooks/security-onion-server.md](runbooks/security-onion-server.md) §"Phase 4 — SSO".) See
[runbooks/keycloak-server.md](runbooks/keycloak-server.md)
and [runbooks/sso-rollout.md](runbooks/sso-rollout.md).

Vault is the secrets backbone (kv-v2 at `secret/`, Raft storage). Optional
OIDC federation to Keycloak — flip on with `make enable-sso STACK=vault`.
See [runbooks/vault-server.md](runbooks/vault-server.md) and
[runbooks/secrets-migration.md](runbooks/secrets-migration.md).

### Collaboration & Files
| Service   | URL                                                                  | Backend             |
| ---       | ---                                                                  | ---                 |
| Nextcloud | [https://nextcloud.int.example.com](https://nextcloud.int.example.com) | http://10.10.40.45  |

User data lives on the TrueNAS NFS share `/mnt/POOL01/nextcloud` (UID/GID 1007),
mounted at `/var/nextcloud` on the VM and bind-mounted into the Nextcloud
container as `/var/www/html/data`. Postgres and Redis run as sidecar containers
on the VM's local disk; the Nextcloud app itself is `nextcloud:fpm-alpine`
fronted by `nginx:alpine` on port 80.

---

## Direct ports (no reverse proxy)

These are operational ports used by agents/exporters or accessed directly when bypassing Caddy.

| Service             | Port  | Hosts                                    |
| ---                 | ---   | ---                                      |
| SSH                 | 22    | All VMs                                  |
| node_exporter       | 9100  | All VMs (scraped by Prometheus)          |
| cAdvisor            | 8080  | Hosts with `monitoring_has_docker: true` |
| Wazuh agent → manager | 1514/1515 | All VMs → 10.10.40.35              |
| Prometheus (raw)    | 9090  | 10.10.40.35                              |
| Alertmanager (raw)  | 9093  | 10.10.40.35                              |
| Grafana (raw)       | 3000  | 10.10.40.35                              |
| Wazuh dashboard (raw)| 5601 | 10.10.40.35                              |
| MinIO API           | 9000  | 10.10.40.30                              |
| MinIO console (raw) | 9001  | 10.10.40.30                              |
| UniFi web           | 11443 | 10.10.10.20                              |
| UniFi inform        | 8080  | 10.10.10.20                              |
| UniFi STUN          | 3478/udp | 10.10.10.20                           |
| GitLab HTTP (raw)   | 80    | 10.10.40.40 (Caddy upstream only)        |
| GitLab Git-SSH      | 22    | 10.10.40.40 (shared with admin sshd)     |
| Nextcloud nginx (raw)| 80   | 10.10.40.45 (Caddy upstream only)        |
| Keycloak HTTP (raw) | 8180  | 10.10.40.60 (Caddy upstream only)        |
| Keycloak Postgres   | 5432  | 10.10.40.60 (container-local only)       |
| Vault API (raw)     | 8200  | 10.10.40.65 (Caddy upstream only)        |
| Vault Raft cluster  | 8201  | 10.10.40.65 (single-node, reserved for HA) |

---

## Adding a new service

1. Add an entry to `caddy_services` in [stack_provisioner/main.yml](../ansible/inventory/group_vars/stack_provisioner/main.yml).
2. Add the hostname to the OPNsense Unbound DNS overrides (see [opnsense-dns-setup.md](runbooks/opnsense-dns-setup.md)).
3. Re-run `make ansible STACK=provisioner`.
4. Update the table above.
