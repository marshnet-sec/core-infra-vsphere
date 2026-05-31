# Connection settings (gbl_vsphere_*, gbl_datacenter, gbl_datastore) → vsphere.env
# Template path (gbl_template_path) → versions.env (DEBIAN_TEMPLATE)
# Environment (gbl_environment) → ENV Makefile variable (default: production)
# gbl_vm_count and gbl_vm_domain use their variables.tf defaults (1 and "local")

# VM Settings — Vault Server
# Runs HashiCorp Vault (single-node, integrated Raft storage) in Docker.
# TLS terminates at Caddy on the Provisioner; Vault's listener is HTTP-only
# on the internal VLAN (Caddy does X-Forwarded-* headers, Vault is configured
# with `tls_disable=true` and `api_addr` set to the public Caddy URL).
gbl_vm_name      = "Vault-Server"
gbl_vm_cpu       = 2
gbl_vm_memory    = 4096
gbl_vm_disk_size = 30
gbl_vm_network   = "VLAN40-SERVERS"
gbl_vm_ip_base   = "10.10.40.65"
gbl_vm_netmask   = 24
gbl_vm_gateway   = "10.10.40.1"
gbl_dns_servers  = ["10.10.40.1"]
