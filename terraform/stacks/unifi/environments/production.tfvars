# Connection settings (gbl_vsphere_*, gbl_datacenter, gbl_datastore) → vsphere.env
# Template path (gbl_template_path) → versions.env (DEBIAN_TEMPLATE)
# Environment (gbl_environment) → ENV Makefile variable (default: production)
# gbl_vm_count and gbl_vm_domain use their variables.tf defaults (1 and "local")

# VM Settings - UniFi Server (UniFi OS Server controller for UniFi Wi-Fi APs)
# UniFi OS Server minimums: 2 vCPU, 2 GB RAM, 50 GB disk.
# Bumped to 4 vCPU / 4 GB / 60 GB to match the other app-stack VMs.
gbl_vm_name      = "UniFi-Server"
gbl_vm_cpu       = 4
gbl_vm_memory    = 4096
gbl_vm_disk_size = 60
gbl_vm_network   = "VLAN10-MGMT"
gbl_vm_ip_base   = "10.10.10.20"
gbl_vm_netmask   = 24
gbl_vm_gateway   = "10.10.10.1"
gbl_dns_servers  = ["10.10.10.1"]
