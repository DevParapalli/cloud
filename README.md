# cloud

Infrastructure as code for self-hosted services operated by DevParapalli.

The key words "MUST", "MUST NOT", "SHOULD" and "MAY" are to be interpreted as
described in RFC 2119 and RFC 8174 when, and only when, they appear in all
capitals.

## 1. Purpose

This repository describes, and is the source of truth for, the cloud resources
and host provisioning behind the following services:

| Hostname              | Service   | Fronted by                                                              |
| --------------------- | --------- | ----------------------------------------------------------------------- |
| `files.parapalli.dev` | copyparty | Cloudflare proxy, origin certificate on 443, Authenticated Origin Pulls |

The origin rejects TLS connections that do not present a client certificate
signed by `aop-ca.pem` (`ssl_verify_client on`), and HTTP requests from
addresses outside Cloudflare's published ranges.

copyparty serves three folders without login. Everything else requires the
`devparapalli` account.

| Path     | Anonymous access                     | Limits                                               |
| -------- | ------------------------------------ | ---------------------------------------------------- |
| `/up`    | Upload only; cannot list or download | 5 GiB per file, 20 GiB total                         |
| `/down`  | List and download only               | none                                                 |
| `/limbo` | Upload, list and download; no delete | 5 GiB per file, 10 GiB total, deleted after 24 hours |

Anonymous uploads are limited to 100 files and 5 GiB per client address per
hour. `/limbo` is not durable storage.

Secrets are not stored here. See Section 6.

## 2. Layout

| Path                           | Contents                                                                  |
| ------------------------------ | ------------------------------------------------------------------------- |
| `oci/main.tofu`                | OCI network, compute instance, block volume, attachment and backup policy |
| `oci/vault.tofu`               | Vault, key, dynamic group and the policy that lets the VM read secrets    |
| `oci/cloud-init.yaml`          | First-boot provisioning, rendered through `templatefile()`                |
| `oci/terraform.tfvars.example` | Variables a local `terraform.tfvars` must set                             |
| `oci/oci_key.pub`              | SSH public key authorised for the `ubuntu` user                           |
| `oci/.terraform.lock.hcl`      | Provider lock against `registry.opentofu.org`                             |
| `azure/`                       | Dev VM, Foundry and clean-up scripts. Refer to `azure/README.md`          |

Further top-level directories (for example `workstation/`) are added only when
they have content.

## 3. Prerequisites

1. OpenTofu 1.11 or later, invoked as `tofu`. Terraform is not supported.
2. The OCI CLI with a session-token profile named `terraform`:

   ```sh
   oci session authenticate --profile-name terraform --region ap-hyderabad-1
   ```

   Session tokens expire; when a command fails with an authentication error,
   run the command again.
3. The files listed in Section 6, present in `oci/`.

## 4. Usage

```sh
cd oci
cp terraform.tfvars.example terraform.tfvars   # then fill in real values
tofu init
tofu plan
tofu apply
```

`tofu plan` SHOULD be read in full before every `tofu apply`. State is kept in
the local backend (`oci/terraform.tfstate`); see Section 6.3.

## 5. Rebuild semantics

1. The instance ignores changes to `metadata`. Editing `cloud-init.yaml`,
   `oci_key.pub` or any template input does not change the running VM.
2. Such edits take effect only on an explicit rebuild:

   ```sh
   tofu apply -replace=oci_core_instance.copyparty
   ```

3. A rebuild replaces the instance and its ephemeral public IP. DNS records
   pointing at the old address MUST be updated after a rebuild.
4. The data volume (`/media/data`) is a separate resource and survives a
   rebuild. cloud-init formats it only when it carries no filesystem, and
   mounts it by filesystem UUID.
5. Fixes made to the running VM by hand MUST also be reflected in
   `cloud-init.yaml`, so that the next rebuild reproduces them.
6. At first boot the VM fetches its secrets from Vault (Section 6.2). The
   secrets, the dynamic group and the policy MUST exist before a rebuild, or
   cloud-init stops before starting nginx and copyparty.
7. The data volume is backed up by policy `data-monthly`: an incremental
   backup at 21:00 UTC on the 1st of each month, kept 105 days, so at most 4
   exist. Together with one manual backup this is the Always Free limit of 5
   volume backups; further manual backups are billed.

## 6. Secrets

### 6.1 Inputs

The following files are required in `oci/`, are ignored by git, and MUST NOT be
committed:

| File               | Contents                                                              |
| ------------------ | --------------------------------------------------------------------- |
| `terraform.tfvars` | `tenancy_ocid`, `vault_secret_ids` (see the `.example`)               |
| `aop-ca.pem`       | CA certificate that signs Cloudflare's origin-pull client certificate |

They are kept outside this repository and placed in `oci/` before running
`tofu`.

### 6.2 Vault secrets

The VM reads three secrets from OCI Vault with its instance principal:

| Secret               | Installed as                                          |
| -------------------- | ----------------------------------------------------- |
| `origin-pem`         | `/etc/ssl/cloudflare/origin.pem`                      |
| `origin-key`         | `/etc/ssl/cloudflare/origin.key`                      |
| `copyparty-password` | `/etc/copyparty/accounts.conf`, included by copyparty |

1. Secrets are created and versioned outside OpenTofu, so their values never
   enter `user_data` or state. Only their OCIDs are inputs.
2. Every instance in the root compartment matches the dynamic group
   `root-compartment-instances` and can read these three secrets, and no
   others.
3. `/usr/local/sbin/fetch-secrets` runs once at first boot. After a new secret
   version is made current, run it again on the VM, then
   `systemctl reload nginx` or `systemctl restart copyparty`.

### 6.3 State

State MUST NOT be committed and SHOULD be readable only by its owner (mode
`0600`). The instance currently running was created with secrets in its
`user_data`, which both the state and the instance metadata service still hold
until the instance is rebuilt.

## 7. License

MIT. See `LICENSE`.
