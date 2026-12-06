# Next

Open work, in rough order. Remove an item when it is done.

## 1. `terra` age key

1. On `terra`, generate an age key.
2. Publish its public key next to `mars` in
   [`DevParapalli/DevParapalli/age.txt`](https://github.com/DevParapalli/DevParapalli/blob/master/age.txt),
   one recipient per line, with a `# terra` comment above it.

## 2. Rebuild the instance

The running instance was created with the origin certificate, its key and the
copyparty password in `user_data`. Those values have since been rotated or
revoked, but the old `user_data` still sits in the state and in the instance
metadata service. A rebuild replaces it with the current template, which
carries only Vault secret OCIDs.

1. `tofu plan -replace=oci_core_instance.copyparty` and read it in full. Only
   the instance should be replaced; the volume and its attachment must not be
   destroyed (the attachment is recreated).
2. Apply, then update the `files.parapalli.dev` DNS record to the new public IP.
3. Verify: cloud-init finished without errors, `/media/data` mounted by UUID,
   `fetch-secrets` ran, nginx and copyparty active, the site returns 200 through
   Cloudflare and 400 to a direct request without a client certificate.
4. Run `ssh-keygen -R <old ip>` and change the `Host` entry in
   `~/.ssh/config`.

The data volume and the backup policy are separate resources and are not
touched. The VM backups made during hardening delete themselves on 2027-01-05
(`expire-backups-20261206.timer`); a rebuild deletes them sooner.

## 3. `parapalli.dev/age.txt`

Serve the same two lines as `age.txt` in the profile repo, as `text/plain`.
Then `curl -fsS https://parapalli.dev/age.txt | age -R - ...` works.

## 4. Phase 5: k3s (plan, separate session)

Goal: single-node k3s on the same VM, copyparty as the first workload on
`/media/data`, Traefik terminating TLS with the origin certificate. Manifests
must stay portable to Talos.

Capacity: A1.Flex, 2 OCPU, 12 GB RAM, about 600 MB in use today. k3s fits.

### Shape

| Concern | Today | With k3s |
| --- | --- | --- |
| TLS and AOP | nginx, `ssl_verify_client on` | Traefik `IngressRoute` + `TLSOption` with `clientAuth.clientAuthType: RequireAndVerifyClientCert` |
| Cloudflare-only | nginx `allow` list, refreshed weekly | iptables on 443 limited to Cloudflare ranges, or a Traefik `ipAllowList` middleware |
| copyparty | venv + systemd | Deployment, 1 replica, `Recreate` strategy, image pinned by digest |
| Config | `/etc/copyparty.conf` | ConfigMap; accounts file from a Secret |
| Data | `/media/data/copyparty` | `local` PersistentVolume on `/media/data/copyparty` with node affinity |
| Secrets | `fetch-secrets` from Vault | Kubernetes Secrets populated from Vault (see decisions) |
| Install | cloud-init `runcmd` | cloud-init installs a pinned k3s binary, checksum verified; never `curl \| sh` |

Manifests live in `k8s/` as plain YAML with a kustomize base and a `k3s`
overlay, so a `talos` overlay only changes host paths and node names.

### Cutover

1. Install k3s with Traefik on a non-public port; nginx keeps 443.
2. Deploy copyparty against a copy of a small folder; test anonymous and admin
   access and the three folders.
3. Stop copyparty (systemd), point the Deployment at `/media/data/copyparty`,
   move 443 from nginx to Traefik.
4. Rollback: stop k3s, start nginx and the copyparty unit. Keep both for a week.

### Decisions to make first

1. Traefik: k3s's bundled chart (simple, k3s-specific `HelmChartConfig`) or
   disable it and install Traefik from manifests (portable to Talos).
2. Secrets into the cluster: a host script that turns `fetch-secrets` output
   into Secrets (no new component; not portable to Talos), or External Secrets
   Operator with its OCI Vault provider (portable; a new component to run).
3. Cloudflare-only at L3 (iptables) or L7 (Traefik middleware). L3 keeps the
   refresh script independent of the cluster.
4. API server: keep 6443 closed in the security list and reach it over SSH
   (`ssh -L 6443:127.0.0.1:6443`).
5. k3s state lives on the boot volume, which is not backed up. Accept that,
   since manifests are in git and data is on `/media/data`, or add an etcd
   snapshot to `/media/data`.

### Constraints

- Every instance in the root compartment can read the VM's three Vault
  secrets. More nodes later means either accepting that or moving them into
  their own compartment.
- Always Free: 4 OCPU and 24 GB across A1 instances, 200 GB block storage,
  5 volume backups. Currently in use: 2 OCPU, 12 GB, 50 GB boot + 120 GB data,
  5 backups.
