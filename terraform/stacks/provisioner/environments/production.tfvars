# Connection settings (gbl_vsphere_*, gbl_datacenter, gbl_datastore) → vsphere.env
# Template path (gbl_template_path) → versions.env (DEBIAN_TEMPLATE)
# Environment (gbl_environment) → ENV Makefile variable (default: production)
# gbl_vm_count and gbl_vm_domain use their variables.tf defaults (1 and "local")

# VM Settings - Core Provisioner
gbl_vm_name      = "Provisioner-Server"
gbl_vm_cpu       = 2
gbl_vm_memory    = 4096
gbl_vm_disk_size = 40
gbl_vm_network   = "VLAN40-SERVERS"
gbl_vm_ip_base   = "10.10.40.5"
gbl_vm_netmask   = 24
gbl_vm_gateway   = "10.10.40.1"
gbl_dns_servers  = ["10.10.40.1"]
