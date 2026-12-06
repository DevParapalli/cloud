# Holds the secrets the VM fetches at boot with its instance principal, so
# none of them pass through user_data or the state. The secrets themselves are
# created out of band (README, Section 6); only their OCIDs come in as variables.

# DEFAULT is the shared-partition vault; with SOFTWARE keys it is Always Free.
# Destroying it only schedules deletion, 7 to 30 days out.
resource "oci_kms_vault" "vault" {
  compartment_id = local.compartment_id
  display_name   = "vault"
  vault_type     = "DEFAULT"
}

resource "oci_kms_key" "secrets" {
  compartment_id      = local.compartment_id
  display_name        = "secrets"
  management_endpoint = oci_kms_vault.vault.management_endpoint
  protection_mode     = "SOFTWARE"

  key_shape {
    algorithm = "AES"
    length    = 32
  }
}

# Matches by compartment rather than instance OCID, which changes on every
# rebuild. The compartment is the tenancy root, so every instance in it
# matches; the policy limits what they can read.
resource "oci_identity_dynamic_group" "instances" {
  compartment_id = var.tenancy_ocid
  name           = "root-compartment-instances"
  description    = "Every compute instance in the root compartment"
  matching_rule  = "ALL {instance.compartment.id = '${local.compartment_id}'}"
}

variable "vault_secret_ids" {
  description = "OCIDs of the Vault secrets the VM reads at boot (README, Section 6)"
  type = object({
    origin_pem         = string
    origin_key         = string
    copyparty_password = string
  })
}

# Read access to these secrets only, not to the vault, the key or other secrets.
resource "oci_identity_policy" "instances_read_secrets" {
  compartment_id = var.tenancy_ocid
  name           = "root-compartment-instances-read-secrets"
  description    = "Instances in the root compartment read the copyparty VM's secrets"
  statements = [
    "Allow dynamic-group ${oci_identity_dynamic_group.instances.name} to read secret-bundles in tenancy where any {${join(", ", [for id in values(var.vault_secret_ids) : "target.secret.id = '${id}'"])}}",
  ]
}
