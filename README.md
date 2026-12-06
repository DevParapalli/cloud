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

Secrets are not stored here. See Section 6.

## 2. Layout

| Path                           | Contents                                                       |
| ------------------------------ | -------------------------------------------------------------- |
| `oci/main.tofu`                | OCI network, compute instance, block volume and attachment     |
| `oci/cloud-init.yaml`          | First-boot provisioning, rendered through `templatefile()`     |
| `oci/terraform.tfvars.example` | Variables a local `terraform.tfvars` must set                  |
| `oci/oci_key.pub`              | SSH public key authorised for the `ubuntu` user                |
| `oci/.terraform.lock.hcl`      | Provider lock against `registry.opentofu.org`                  |

Further top-level directories (for example `azure/`, `workstation/`) are added
only when they have content.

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
the local backend (`oci/terraform.tfstate`); see Section 6.2.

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

## 6. Secrets

### 6.1 Inputs

The following files are required in `oci/`, are ignored by git, and MUST NOT be
committed:

| File               | Contents                                                              |
| ------------------ | --------------------------------------------------------------------- |
| `terraform.tfvars` | `tenancy_ocid`, `copyparty_password` (see the `.example`)             |
| `origin.pem`       | Cloudflare Origin CA certificate for `files.parapalli.dev`            |
| `origin.key`       | Private key for `origin.pem`                                          |
| `aop-ca.pem`       | CA certificate that signs Cloudflare's origin-pull client certificate |

They are kept outside this repository and placed in `oci/` before running
`tofu`.

### 6.2 State

`terraform.tfstate` contains the rendered `user_data`, which includes the
origin private key and the copyparty password. State MUST NOT be committed and
SHOULD be readable only by its owner (mode `0600`).

## 7. License

MIT. See `LICENSE`.
