#===============================================================================
# Packer Configuration for Debian VM Templates
# Supports: Debian 12 (Bookworm), Debian 13 (Trixie)
# Target: VMware vSphere
#===============================================================================

packer {
  required_version = ">= 1.9.0"

  required_plugins {
    vsphere = {
      source  = "github.com/hashicorp/vsphere"
      version = ">= v1.2.1"
    }
  }
}

#===============================================================================
# Variables
#===============================================================================

# vCenter Connection
variable "vcenter_server" {
  type        = string
  description = "vCenter server address"
}

variable "vcenter_username" {
  type        = string
  description = "vCenter username"
}

variable "vcenter_password" {
  type        = string
  sensitive   = true
  description = "vCenter password"
}

variable "vcenter_insecure" {
  type        = bool
  default     = true
  description = "Allow insecure connection to vCenter"
}

# vSphere Resources
variable "datacenter" {
  type        = string
  description = "vSphere datacenter name"
}

variable "cluster" {
  type        = string
  description = "vSphere cluster name"
}

variable "datastore" {
  type        = string
  description = "vSphere datastore name"
}

variable "network_name" {
  type        = string
  description = "vSphere network name"
}

variable "folder" {
  type        = string
  default     = ""
  description = "vSphere folder for the VM (optional)"
}

# VM Configuration
variable "vm_name" {
  type        = string
  description = "Name of the VM/template"
}

variable "cpu_num" {
  type        = number
  default     = 2
  description = "Number of CPUs"
}

variable "ram_gb" {
  type        = number
  default     = 2
  description = "RAM in GB"
}

variable "disk_size" {
  type        = number
  default     = 30720
  description = "Disk size in MB"
}

# ISO Configuration
variable "iso_url" {
  type        = string
  description = "URL to the Debian ISO"
}

variable "iso_checksum" {
  type        = string
  description = "SHA256 checksum of the ISO"
}

variable "iso_version" {
  type        = string
  description = "Debian version (e.g., 12.8.0 or 13.2.0)"
}

# Profile Selection
variable "profile" {
  type        = string
  default     = "debian12"
  description = "Build profile: debian12 or debian13"

  validation {
    condition     = contains(["debian12", "debian13"], var.profile)
    error_message = "Profile must be 'debian12' or 'debian13'."
  }
}

# SSH Configuration
variable "ssh_username" {
  type        = string
  default     = "debian"
  description = "SSH username for provisioning"
}

variable "ssh_password" {
  type        = string
  sensitive   = true
  description = "SSH password for provisioning"
}

variable "ssh_timeout" {
  type        = string
  default     = "30m"
  description = "SSH connection timeout"
}

variable "http_ip" {
  type        = string
  default     = ""
  description = "IP address for Packer's HTTP server. Set to your host machine's IP reachable from ESXi (required when running from WSL). Maps to PACKER_HTTP_IP in vsphere.env."
}

#===============================================================================
# Local Variables
#===============================================================================

locals {
  # Unique identifiers
  state_id   = uuidv4()
  build_date = formatdate("YYYY-MM-DD hh:mm:ss ZZZ", timestamp())

  # Version info
  builder_version = "2.0.0"

  # Determine Debian major version from profile
  debian_major = var.profile == "debian13" ? "13" : "12"

  # Guest OS type mapping
  guest_os_types = {
    "debian12" = "debian12_64Guest"
    "debian13" = "debian12_64Guest" # Use debian12_64Guest until vSphere adds debian13
  }

  # HTTP directory mapping
  http_directories = {
    "debian12" = "modules/debian12/http"
    "debian13" = "modules/debian13/http"
  }

  # Script directory mapping
  script_directories = {
    "debian12" = "modules/debian12/scripts"
    "debian13" = "modules/debian13/scripts"
  }

  # VM notes with template information
  vm_notes = <<-EOF
    Template Information
    ====================
    Name: ${var.vm_name}
    Profile: ${var.profile}
    Debian Version: ${var.iso_version}

    Build Information
    =================
    Built By: Packer ${local.builder_version}
    Build Date: ${local.build_date}
    State ID: ${local.state_id}

    SSH Keys
    ========
    Location: ../outputs/ssh_keys/${var.profile}-id_${local.state_id}
    Username: ${var.ssh_username}

    Notes
    =====
    - SSH host keys regenerate on first boot
    - Root login disabled
    - Passwordless sudo enabled for ${var.ssh_username}
  EOF
}

#===============================================================================
# Source: Debian 12 (Bookworm)
#===============================================================================

source "vsphere-iso" "debian12" {
  # vCenter Connection
  vcenter_server      = var.vcenter_server
  username            = var.vcenter_username
  password            = var.vcenter_password
  insecure_connection = var.vcenter_insecure
  datacenter          = var.datacenter
  cluster             = var.cluster
  datastore           = var.datastore
  folder              = var.folder != "" ? var.folder : null

  # VM Configuration
  vm_name              = var.vm_name
  notes                = local.vm_notes
  guest_os_type        = local.guest_os_types["debian12"]
  CPUs                 = var.cpu_num
  RAM                  = var.ram_gb * 1024
  disk_controller_type = ["pvscsi"]
  firmware             = "bios"

  storage {
    disk_size             = var.disk_size
    disk_thin_provisioned = true
  }

  network_adapters {
    network      = var.network_name
    network_card = "vmxnet3"
  }

  # ISO Configuration
  iso_url      = var.iso_url
  iso_checksum = var.iso_checksum

  # Boot Configuration
  boot_command = [
    "<esc><wait>",
    "auto ",
    "url=http://{{ .HTTPIP }}:{{ .HTTPPort }}/preseed.cfg ",
    "hostname={{ .Name }} ",
    "domain=local ",
    "interface=auto ",
    "vga=788 noprompt quiet -- <enter>"
  ]
  boot_wait      = "5s"
  http_directory = local.http_directories["debian12"]
  http_ip        = var.http_ip != "" ? var.http_ip : null

  # SSH Configuration
  ssh_username           = var.ssh_username
  ssh_password           = var.ssh_password
  ssh_timeout            = var.ssh_timeout
  ssh_handshake_attempts = 100

  # Template Configuration
  convert_to_template = true
  create_snapshot     = false

  # Shutdown Configuration
  shutdown_command = "sudo shutdown -P now"
  shutdown_timeout = "15m"
}

#===============================================================================
# Source: Debian 13 (Trixie)
#===============================================================================

source "vsphere-iso" "debian13" {
  # vCenter Connection
  vcenter_server      = var.vcenter_server
  username            = var.vcenter_username
  password            = var.vcenter_password
  insecure_connection = var.vcenter_insecure
  datacenter          = var.datacenter
  cluster             = var.cluster
  datastore           = var.datastore
  folder              = var.folder != "" ? var.folder : null

  # VM Configuration
  vm_name              = var.vm_name
  notes                = local.vm_notes
  guest_os_type        = local.guest_os_types["debian13"]
  CPUs                 = var.cpu_num
  RAM                  = var.ram_gb * 1024
  disk_controller_type = ["pvscsi"]
  firmware             = "bios"

  storage {
    disk_size             = var.disk_size
    disk_thin_provisioned = true
  }

  network_adapters {
    network      = var.network_name
    network_card = "vmxnet3"
  }

  # ISO Configuration
  iso_url      = var.iso_url
  iso_checksum = var.iso_checksum

  # Boot Configuration - Debian 13
  # <esc> → isolinux boot: prompt; prefix "install" to select the text-mode installer label,
  # then append preseed parameters. The graphical installer (default highlight) ignores preseed
  # timing; text-mode install with auto=true fetches the URL before showing any prompts.
  boot_command = [
    "<esc><wait2>",
    "install auto=true url=http://{{ .HTTPIP }}:{{ .HTTPPort }}/preseed.cfg ",
    "priority=critical hostname={{ .Name }} domain=local quiet<enter>"
  ]
  boot_wait      = "5s"
  http_directory = local.http_directories["debian13"]
  http_ip        = var.http_ip != "" ? var.http_ip : null

  # SSH Configuration
  ssh_username           = var.ssh_username
  ssh_password           = var.ssh_password
  ssh_timeout            = var.ssh_timeout
  ssh_handshake_attempts = 100

  # Template Configuration
  convert_to_template = true
  create_snapshot     = false

  # Shutdown Configuration
  shutdown_command = "sudo shutdown -P now"
  shutdown_timeout = "15m"
}

#===============================================================================
# Build: Debian 12
#===============================================================================

build {
  name = "debian12"

  sources = ["source.vsphere-iso.debian12"]

  # Base system setup
  provisioner "shell" {
    scripts = [
      "${local.script_directories["debian12"]}/base-setup.sh"
    ]
    environment_vars = [
      "DEBIAN_FRONTEND=noninteractive",
      "DEBCONF_NONINTERACTIVE_SEEN=true"
    ]
    execute_command   = "sudo -E bash '{{ .Path }}'"
    expect_disconnect = false
  }

  # Generate SSH keys for Ansible
  provisioner "shell" {
    scripts = [
      "${local.script_directories["debian12"]}/generate-ssh.sh"
    ]
    execute_command = "sudo -E bash '{{ .Path }}'"
  }

  # Verify SSH keys before download
  provisioner "shell" {
    inline = [
      "echo 'Verifying SSH keys exist...'",
      "ls -la /tmp/ansible_* || echo 'Warning: Keys not in /tmp'",
      "ls -la /var/tmp/packer_keys/ 2>/dev/null || echo 'Backup location not available'",
      "sleep 2"
    ]
  }

  # Download SSH private key
  provisioner "file" {
    direction   = "download"
    source      = "/tmp/ansible_private_key"
    destination = "../outputs/ssh_keys/${var.profile}-id_${local.state_id}"
  }

  # Download SSH public key
  provisioner "file" {
    direction   = "download"
    source      = "/tmp/ansible_public_key"
    destination = "../outputs/ssh_keys/${var.profile}-id_${local.state_id}.pub"
  }

  # Confirm key download
  provisioner "shell" {
    inline = [
      "echo 'SSH keys transferred successfully'",
      "echo 'State ID: ${local.state_id}'",
      "echo 'Profile: ${var.profile}'"
    ]
  }

  # Final cleanup
  provisioner "shell" {
    scripts = [
      "${local.script_directories["debian12"]}/cleanup.sh"
    ]
    environment_vars = [
      "DEBIAN_FRONTEND=noninteractive",
      "ZERO_DISK=false"
    ]
    execute_command   = "sudo -E bash '{{ .Path }}'"
    expect_disconnect = true
  }

  # Record state ID
  post-processor "shell-local" {
    inline = [
      "echo '${local.state_id}' > ../outputs/ssh_keys/latest_state_id.txt",
      "echo 'Build completed successfully!'",
      "echo 'State ID: ${local.state_id}'",
      "echo 'SSH Keys: ../outputs/ssh_keys/${var.profile}-id_${local.state_id}'"
    ]
  }
}

#===============================================================================
# Build: Debian 13
#===============================================================================

build {
  name = "debian13"

  sources = ["source.vsphere-iso.debian13"]

  # Base system setup
  provisioner "shell" {
    scripts = [
      "${local.script_directories["debian13"]}/base-setup.sh"
    ]
    environment_vars = [
      "DEBIAN_FRONTEND=noninteractive",
      "DEBCONF_NONINTERACTIVE_SEEN=true"
    ]
    execute_command   = "sudo -E bash '{{ .Path }}'"
    expect_disconnect = false
  }

  # Generate SSH keys for Ansible
  provisioner "shell" {
    scripts = [
      "${local.script_directories["debian13"]}/generate-ssh.sh"
    ]
    execute_command = "sudo -E bash '{{ .Path }}'"
  }

  # Verify SSH keys before download
  provisioner "shell" {
    inline = [
      "echo 'Verifying SSH keys exist...'",
      "ls -la /tmp/ansible_* || echo 'Warning: Keys not in /tmp'",
      "ls -la /var/tmp/packer_keys/ 2>/dev/null || echo 'Backup location not available'",
      "sleep 2"
    ]
  }

  # Download SSH private key
  provisioner "file" {
    direction   = "download"
    source      = "/tmp/ansible_private_key"
    destination = "../outputs/ssh_keys/${var.profile}-id_${local.state_id}"
  }

  # Download SSH public key
  provisioner "file" {
    direction   = "download"
    source      = "/tmp/ansible_public_key"
    destination = "../outputs/ssh_keys/${var.profile}-id_${local.state_id}.pub"
  }

  # Confirm key download
  provisioner "shell" {
    inline = [
      "echo 'SSH keys transferred successfully'",
      "echo 'State ID: ${local.state_id}'",
      "echo 'Profile: ${var.profile}'"
    ]
  }

  # Final cleanup
  provisioner "shell" {
    scripts = [
      "${local.script_directories["debian13"]}/cleanup.sh"
    ]
    environment_vars = [
      "DEBIAN_FRONTEND=noninteractive",
      "ZERO_DISK=false"
    ]
    execute_command   = "sudo -E bash '{{ .Path }}'"
    expect_disconnect = true
  }

  # Record state ID
  post-processor "shell-local" {
    inline = [
      "echo '${local.state_id}' > ../outputs/ssh_keys/latest_state_id.txt",
      "echo 'Build completed successfully!'",
      "echo 'State ID: ${local.state_id}'",
      "echo 'SSH Keys: ../outputs/ssh_keys/${var.profile}-id_${local.state_id}'"
    ]
  }
}
