# Connection settings (gbl_vsphere_*, gbl_datacenter, gbl_datastore) → vsphere.env
# Template path (gbl_template_path) → versions.env (DEBIAN_TEMPLATE)
# Environment (gbl_environment) → ENV Makefile variable (default: production)
# gbl_vm_count and gbl_vm_domain use their variables.tf defaults (1 and "local")

# VM Settings - GitLab Server (self-hosted GitLab CE, Omnibus package)
# GitLab CE recommended minimums (Omnibus): 4 vCPU, 8 GB RAM, 50 GB disk.
# Disk bumped to 100 GB to leave headroom for repos, artifacts and registry.
gbl_vm_name      = "GitLab-Server"
gbl_vm_cpu       = 4
gbl_vm_memory    = 8192
gbl_vm_disk_size = 100
gbl_vm_network   = "VLAN40-SERVERS"
gbl_vm_ip_base   = "10.10.40.40"
gbl_vm_netmask   = 24
gbl_vm_gateway   = "10.10.40.1"
gbl_dns_servers  = ["10.10.40.1"]
