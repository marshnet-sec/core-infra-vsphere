# Connection settings (gbl_vsphere_*, gbl_datacenter, gbl_datastore) → vsphere.env
# Template path (gbl_template_path) → versions.env (DEBIAN_TEMPLATE)
# Environment (gbl_environment) → ENV Makefile variable (default: production)
# gbl_vm_count and gbl_vm_domain use their variables.tf defaults (1 and "local")

# VM Settings — Vaultwarden Server
# Bitwarden-compatible password manager (Rust + SQLite). Tiny resource
# footprint by design — TLS terminates at Caddy on the Provisioner;
# Vaultwarden's HTTP listener is proxied to over the internal VLAN.
# See docs/runbooks/vaultwarden.md for the full lifecycle.
gbl_vm_name      = "Vaultwarden-Server"
gbl_vm_cpu       = 2
gbl_vm_memory    = 1024
gbl_vm_disk_size = 30
gbl_vm_network   = "VLAN40-SERVERS"
gbl_vm_ip_base   = "10.10.40.70"
gbl_vm_netmask   = 24
gbl_vm_gateway   = "10.10.40.1"
gbl_dns_servers  = ["10.10.40.1"]
