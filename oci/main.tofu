terraform {
  required_version = ">= 1.11"

  required_providers {
    oci = {
      source  = "oracle/oci"
      version = "~> 9.15"
    }
  }
}

provider "oci" {
  region              = "ap-hyderabad-1"
  auth                = "SecurityToken"
  config_file_profile = "terraform"
}

locals {
  # Everything lives in the root compartment.
  compartment_id = var.tenancy_ocid

  ubuntu_image_id = "ocid1.image.oc1.ap-hyderabad-1.aaaaaaaakismgoshenczkdzz6wo3xasexwyftnxuu6ip6o23x4vg5cc2b3ja"
}

variable "tenancy_ocid" {
  type = string
}

variable "copyparty_version" {
  type    = string
  default = "1.20.29"
}

# Installs the CLI the VM uses to fetch its secrets from Vault at boot.
variable "oci_cli_version" {
  type    = string
  default = "3.97.1"
}

# ── VCN ───────────────────────────────────────────────────────────────────────

resource "oci_core_vcn" "vcn_devparapalli" {
  dns_label      = "internal"
  cidr_block     = "10.0.0.0/16"
  compartment_id = local.compartment_id
  display_name   = "vcn_devparapalli"
}

# ── Internet Gateway ──────────────────────────────────────────────────────────

resource "oci_core_internet_gateway" "igw" {
  compartment_id = local.compartment_id
  vcn_id         = oci_core_vcn.vcn_devparapalli.id
  display_name   = "igw_devparapalli"
  enabled        = true
}

# ── Route Table ───────────────────────────────────────────────────────────────

resource "oci_core_route_table" "rt" {
  compartment_id = local.compartment_id
  vcn_id         = oci_core_vcn.vcn_devparapalli.id
  display_name   = "rt_devparapalli"

  route_rules {
    destination       = "0.0.0.0/0"
    destination_type  = "CIDR_BLOCK"
    network_entity_id = oci_core_internet_gateway.igw.id
  }
}

# ── Security List ─────────────────────────────────────────────────────────────
# Opens: SSH (22), HTTPS (443). No port 80: Cloudflare "Always Use HTTPS"
# redirects at the edge, so plain HTTP never reaches the origin.
# Remove any ports you don't need.

resource "oci_core_security_list" "sl" {
  compartment_id = local.compartment_id
  vcn_id         = oci_core_vcn.vcn_devparapalli.id
  display_name   = "sl_devparapalli"

  # Allow all outbound traffic
  egress_security_rules {
    destination = "0.0.0.0/0"
    protocol    = "all"
  }

  # SSH
  ingress_security_rules {
    protocol = "6" # TCP
    source   = "0.0.0.0/0"
    tcp_options {
      min = 22
      max = 22
    }
  }


  # HTTPS
  ingress_security_rules {
    protocol = "6"
    source   = "0.0.0.0/0"
    tcp_options {
      min = 443
      max = 443
    }
  }
}

# ── Subnet ────────────────────────────────────────────────────────────────────

resource "oci_core_subnet" "subnet_vcn_devparapalli" {
  cidr_block        = "10.0.1.0/24"
  compartment_id    = local.compartment_id
  vcn_id            = oci_core_vcn.vcn_devparapalli.id
  display_name      = "subnet_vcn_devparapalli"
  route_table_id    = oci_core_route_table.rt.id
  security_list_ids = [oci_core_security_list.sl.id]
  dns_label         = "subnet1"
}

# ── Instance ──────────────────────────────────────────────────────────────────

resource "oci_core_instance" "copyparty" {
  availability_domain = "chdz:AP-HYDERABAD-1-AD-1"
  compartment_id      = local.compartment_id
  shape               = "VM.Standard.A1.Flex"
  display_name        = "cppty-softsrv-srv-primary"

  shape_config {
    ocpus         = 2
    memory_in_gbs = 12
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.subnet_vcn_devparapalli.id
    assign_public_ip = true
  }

  metadata = {
    ssh_authorized_keys = file("${path.module}/oci_key.pub")
    user_data = base64encode(templatefile("${path.module}/cloud-init.yaml", {
      aop_ca            = file("${path.module}/aop-ca.pem")
      secret_ids        = var.vault_secret_ids
      oci_cli_version   = var.oci_cli_version
      copyparty_version = var.copyparty_version
    }))
  }

  source_details {
    boot_volume_size_in_gbs = 50
    boot_volume_vpus_per_gb = 10
    source_type             = "image"
    source_id               = local.ubuntu_image_id
  }

  # Changing user_data replaces the instance, and that changes the ephemeral
  # public IP the DNS records point at. Rebuild explicitly:
  # tofu apply -replace=oci_core_instance.copyparty
  lifecycle {
    ignore_changes = [metadata]
  }
}

# ── Block Volume ──────────────────────────────────────────────────────────────

resource "oci_core_volume" "data" {
  compartment_id      = local.compartment_id
  availability_domain = "chdz:AP-HYDERABAD-1-AD-1"
  display_name        = "data-volume"
  size_in_gbs         = 120 # adjust as needed, OCI free tier includes 200GB total
  vpus_per_gb         = 10
}

# Monthly, keeping at most 4. With the one manual FULL backup that is 5, the
# Always Free limit. 105 days is longer than any 3 months and shorter than any
# 4, so the oldest expires before the fifth is taken. 21:00 UTC on the 1st is
# 02:30 IST on the 2nd.
resource "oci_core_volume_backup_policy" "data_monthly" {
  compartment_id = local.compartment_id
  display_name   = "data-monthly"

  schedules {
    backup_type       = "INCREMENTAL"
    period            = "ONE_MONTH"
    day_of_month      = 1
    hour_of_day       = 21
    time_zone         = "UTC"
    retention_seconds = 105 * 24 * 3600
  }
}

resource "oci_core_volume_backup_policy_assignment" "data" {
  asset_id  = oci_core_volume.data.id
  policy_id = oci_core_volume_backup_policy.data_monthly.id
}

resource "oci_core_volume_attachment" "data_attach" {
  attachment_type                     = "paravirtualized"
  instance_id                         = oci_core_instance.copyparty.id
  volume_id                           = oci_core_volume.data.id
  display_name                        = "data-volume-attach"
  is_pv_encryption_in_transit_enabled = false
}




# ── Outputs ───────────────────────────────────────────────────────────────────

output "data_volume_id" {
  value = oci_core_volume.data.id
}

output "instance_public_ip" {
  value = oci_core_instance.copyparty.public_ip
}
