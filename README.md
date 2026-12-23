<!--
SPDX-License-Identifier: MIT
SPDX-FileCopyrightText: 2026 Sascha Brawer
-->

# production

Infrastructure-as-Code for [brawer.ch](https://brawer.ch) projects. Starting
minimal with Bunny.net S3-compatible storage; more will be added as needed.

## Stack (Phase 1)

| | |
|---|---|
| **Storage** | Bunny.net S3-compatible, DE region (Falkenstein) |
| **IaC** | [OpenTofu](https://opentofu.org/) |
| **State** | Local (`bunny/terraform.tfstate`, gitignored) |
| **Cost** | ~€2–5/month (storage + minimal CDN); capped — see [Cost guard rails](#cost-guard-rails) |

### Storage zones

Defined in [`bunny/storage.tf`](bunny/storage.tf) as `local.storage_zones`, one
`bunnynet_storage_zone` created per entry via `for_each`:

| Zone | Purpose |
|---|---|
| `brawer-homepage` | Hugo static site |
| `osmdiffs-data-de` | osmdiffs data files (`conflated.pmtiles`, etc.); `type = "S3"` |
| `osmdiffs-app` | osmdiffs React frontend build |
| `osmviews-data-de` | osmviews data files; `type = "S3"` |
| `osmviews-app` | osmviews React frontend build |

Every published object goes under a `data/` prefix in its zone, so the CDN
`/data/*` edge rule (below) always matches.

### CDN & DNS

[`bunny/cdn.tf`](bunny/cdn.tf) defines `local.sites` — one Bunny pull zone per
hostname group, each fronting a storage zone. [`bunny/dns.tf`](bunny/dns.tf)
hosts the domain's DNS on Bunny and links one `PullZone` record per hostname.

`dandelis.ch` was the guinea pig for the `brawer.ch` migration and has since
been decommissioned (2026-09-14) — parked, no Bunny DNS, no website, no mail —
now that `brawer.ch` is the real live domain:

The pull zone name is the canonical hostname with dots as dashes
(`brawer.ch` → `brawer-ch`).

| Hostname | Pull zone | Origin | Edge rule | Cutover |
|---|---|---|---|---|
| `brawer.ch` | `brawer-ch` | `brawer-homepage` | — | live |
| `www.brawer.ch` | `brawer-ch` | `brawer-homepage` | 301 → `https://brawer.ch` | live |
| `osmviews.brawer.ch` | `osmviews-brawer-ch` | `osmviews-app` | `/data/*` → `osmviews-brawer-ch-data` | live |
| `osmdiffs.brawer.ch` | `osmdiffs-brawer-ch` | `osmdiffs-app` | `/data/*` → `osmdiffs-brawer-ch-data` | live |

`brawer.ch`'s registrar transferred to Infomaniak and its nameservers delegate
to Bunny (`kiki`/`coco.bunny.net`, verified 2026-09-14), so `cutover` is `true`
— Bunny issues managed TLS certificates once a pull zone hostname's DNS
actually resolves to it. `dns.tf` also hosts Infomaniak mail records
(MX/SPF/autoconfig/autodiscover/DKIM) for it. See
[issue #6](https://github.com/brawer/production/issues/6).

Each `data_zone` gets a bare pull zone (`…-data`, no custom hostname) fronting
its data storage zone; the `/data/*` edge rule is an `OriginUrl` override to that
pull zone's `b-cdn.net` host, which Bunny fetches with the path appended
(`OriginStorage` is rejected by the API).

### Caching

Storage origins send no `Cache-Control`, so each site pull zone pins an explicit
**300 s** edge + browser TTL. A deploy is then
visible within minutes without a cache purge — which is deliberate: the deploy
pipelines are never given the Bunny account API key (it can't be scoped), and it
is the only credential that can purge.

The `spa` sites also serve an expired copy while the edge revalidates in the
background (`cache_stale` `"updating"`). That is instant, but it means the TTL
does not bound staleness: the first request after an idle spell gets the old copy,
however old. The `hugo` site does without it, so 300 s is a real bound there. Its
deploy deletes replaced hashed assets after a 72 h grace period
(`BUNNY_ORPHAN_GRACE_HOURS` in `brawer/homepage`), which is only safe if no older
HTML is still being served
([issue #19](https://github.com/brawer/production/issues/19)). Keep that grace
period well above the HTML TTL.

Content-hashed assets get a longer TTL (`local.immutable_max_age`) via a per-site
`immutable_assets` edge rule. The URL globs it matches depend on the site's
`kind`:

| `kind` | Matched as content-hashed |
|---|---|
| `hugo` | `*.min.*.css`, `*.min.*.js`, `*_hu*` images, `/fonts/*` |
| `spa` | `/assets/*` |

`immutable_max_age` is **30 days**, without an `immutable` token: a hashed URL
never changes content, and a bounded TTL lets any surprise (a bad glob, a
fingerprinting slip) heal itself within a month without a purge. It relies on the
deploy scripts uploading assets before HTML, and on `/fonts/*` files being
renamed when they change, since those are matched but not hashed
([issue #13](https://github.com/brawer/production/issues/13)).

**`/data/*`** (the projects' download CDN — see
[brawer/osmviews#110](https://github.com/brawer/osmviews/issues/110)) has its own
split, on the site zone so it reaches the client through the `OriginUrl` hop:
`datapackage.json` is overwritten in place each build, so the site zone does not
cache it at all (`data_manifest` rule, `OverrideCacheTime 0`) and browsers get
`local.data_manifest_max_age` (**60 s**); every other
`/data/` object is immutable by its dated URL (`osmviews-<date>.tiff`,
`*.pmtiles`, `*.parquet`, `*.cdx.json`, …) and gets
`local.data_immutable_max_age` (**600 s**, `data_immutable` rule, a negative
match so new file types need no change). That TTL stays short because Bunny
edge-caches a 404 for as long as the rule says, and a dated URL can be requested
before the builder has published it. The
inner `…-data` pull zone caches everything for 60 s and, unlike the site zones,
serves stale only while the origin is unreachable, not while revalidating.

The manifest is kept out of the site zone's cache because stale-while-revalidate
is a per-zone setting and does not respect the TTL: the first request after an
idle spell gets the old copy, however old. For a file that is polled rarely and
exists to announce a new build, that meant clients kept seeing the previous one
([issue #43](https://github.com/brawer/production/issues/43)).

`spa` sites will also need a `404 → /index.html` history-fallback edge rule once
a frontend actually exists (`TODO` in `cdn.tf`). The Hugo build side is
[brawer/homepage#81](https://github.com/brawer/homepage/issues/81).

### Cost guard rails

A hobby account should not be able to produce a surprise four-figure bill. Two
layers:

1. **Per-pull-zone monthly egress caps** — `limit_bandwidth` in `cdn.tf`
   (`local.sites[*].bandwidth_cap_gib`, `local.sites[*].data_bandwidth_cap_gib`). Bunny
   disables a zone once it serves that much in a calendar month, then re-enables
   it at the boundary. Stops one hammered zone from draining the whole balance;
   raise the number here or in the dashboard to lift a stop.
2. **Prepaid balance, auto-recharge OFF** — the absolute ceiling. Bunny never
   charges a card without auto-recharge and suspends zones on a negative
   balance, so exposure ≈ whatever is topped up. Keep it around €50; Bunny
   emails a warning as the balance falls, and the dashboard shows
   month-to-date charges.

No automated spend alert: it would need the un-scopeable account API key in a
scheduled job, which is not worth it once the caps bound the downside.

Global edge coverage is kept for every zone (small HTML + content-hashed
bundles); serving only `/data/*` from the cheaper EU + North America regions
would need those files on their own hostname — see
[issue #10](https://github.com/brawer/production/issues/10).

For a manual purge (e.g. after correcting a page), from a machine that has
`secrets/bunny_api_key`:

```sh
curl -X POST -H "AccessKey: $(cat secrets/bunny_api_key)" \
  "https://api.bunny.net/pullzone/$(cd bunny && tofu output -json pullzone_ids | jq '."brawer.ch"')/purgeCache"
```

Cutover for a domain:

1. `tofu apply` with `cutover = false` for the domain in `local.sites`
   (creates the pull zones, hostnames, edge rules, DNS zone, records — no
   effect on the live domain, which is still delegated elsewhere).
2. At the registrar, delegate the domain to the nameservers in
   `tofu output dns_nameservers` (a map keyed by domain). Verify with
   `dig NS <domain>` before the next step — don't trust it secondhand.
3. Flip `cutover = true` for the domain and `tofu apply` again; Bunny then
   attempts managed TLS certificate issuance. If a hostname fails with
   `loadFreeCertificate failed` / `"not pointing to our servers"`, that's a
   known race — just re-run `tofu apply`, no config change needed. Then
   verify over HTTPS.

`brawer.ch` completed this and is live (registrar transferred to Infomaniak,
NS delegated to Bunny, 2026-09-14) — see
[issue #6](https://github.com/brawer/production/issues/6). `dandelis.ch`, the
domain that proved out this checklist, has since been decommissioned.

## Setup

1. Install OpenTofu (`brew install opentofu`).
2. Create an API key at <https://dash.bunny.net/account/settings> and save it,
   with no trailing newline, to `secrets/bunny_api_key`:

   ```sh
   printf %s 'YOUR_API_KEY' > secrets/bunny_api_key
   ```

   The `secrets/` directory is gitignored (except `.gitkeep`).

## Usage

```sh
cd bunny
tofu init      # first time, and after provider bumps
tofu plan
tofu apply
```

### Getting storage credentials

```sh
tofu output s3_endpoints          # per-zone S3 endpoint URLs
tofu output -json s3_credentials  # per-zone "<access-key>:<secret>" (sensitive)
```

For S3-compatible access: the **access key ID is the zone name** (which is also
the bucket name), the **secret is the zone's read-write `password`**, and the
endpoint is per-region (`https://de-s3.storage.bunnycdn.com`). Bunny supports
**path-style URLs only**. Other outputs: `api_endpoints` (native Storage API
base URLs), `storage_zone_ids`, `passwords`, `passwords_readonly`.

The S3 API only works on zones created with `type = "S3"` (see
[`storage.tf`](bunny/storage.tf)) — currently the `-data` zones. `Standard`
zones (`-app`, homepage) expose only the native Storage API (`api_endpoints`).

### Uploading files

With the [AWS CLI](https://aws.amazon.com/cli/):

```sh
zone=osmdiffs-data-de
secret=$(tofu output -json passwords | jq -r ".\"$zone\"")

AWS_ACCESS_KEY_ID=$zone AWS_SECRET_ACCESS_KEY=$secret \
  aws --endpoint-url https://de-s3.storage.bunnycdn.com \
  s3 cp ./conflated.pmtiles "s3://$zone/"
```

With [rclone](https://rclone.org/) (`~/.config/rclone/rclone.conf`):

```ini
[bunny-osmdiffs-data-de]
type = s3
provider = Other
access_key_id = osmdiffs-data-de
secret_access_key = <password from `tofu output -json passwords`>
endpoint = https://de-s3.storage.bunnycdn.com
```

```sh
rclone sync ./public bunny-osmdiffs-data-de:osmdiffs-data-de
```

Or the native Storage API (no S3 client needed):

```sh
zone=brawer-homepage
curl -T ./index.html -H "AccessKey: $(tofu output -json passwords | jq -r ".\"$zone\"")" \
  "$(tofu output -json api_endpoints | jq -r ".\"$zone\"")index.html"
```

## Notes

- The local state file contains zone passwords in plaintext — it is gitignored;
  keep it private.
- `.terraform.lock.hcl` is committed to pin provider versions; run
  `tofu init -upgrade` to bump them deliberately.

## Infomaniak

**`infomaniak/` and `infomaniak-k8s/` are currently disabled** — every
resource in both is commented out (search either directory for "DISABLED"),
so `tofu apply` there is a guaranteed no-op rather than silently recreating
a real, billed Kubernetes cluster. They were torn down after a successful
validation run; `infomaniak-s3-auth/` and `infomaniak-storage/` are
unaffected and stay live. To use the cluster again, uncomment both
modules' `.tf` files and follow Usage below.

Four more OpenTofu root modules — `infomaniak/`, `infomaniak-k8s/`,
`infomaniak-s3-auth/`, and `infomaniak-storage/` — each with its own local
state and its own credentials (three different Infomaniak auth mechanisms;
see each module's Setup below). Two module boundaries here aren't just file
organization but work around the same constraint: a provider can't be
configured from a value that's only known after that same apply creates the
resource it comes from. `infomaniak-k8s/` reads its kubeconfig back from
`infomaniak/`'s already-applied state via `terraform_remote_state`, and
`infomaniak-storage/` reads its S3 credential back from
`infomaniak-s3-auth/`'s the same way.

| | |
|---|---|
| **`infomaniak/`** | Managed Kubernetes (KaaS) cluster, via the [Infomaniak provider](https://registry.terraform.io/providers/Infomaniak/infomaniak/latest) |
| **`infomaniak-k8s/`** | The CronJob workload on that cluster, via `hashicorp/kubernetes` |
| **`infomaniak-s3-auth/`** | An OpenStack EC2 credential (S3 access/secret keys) for the project, via `terraform-provider-openstack/openstack` |
| **`infomaniak-storage/`** | Object Storage buckets (Swift containers), via `terraform-provider-openstack/openstack`, including their public-read ACL. Jobs read and write them over the S3-compatible API, with that credential |
| **State** | Local (`<module>/terraform.tfstate`, all gitignored) |
| **Cost** | KaaS control plane free (`pack_name = "shared"`); worker node(s) billed only while running (`min_instances = 0`, scale-to-zero, ~$0.04/h when up); Object Storage billed per GB stored/transferred |

Domain registrar transfer (brawer.ch: itfactory.ag → Infomaniak, completed
2026-09-14) was a manual, one-time step outside OpenTofu — Infomaniak's
provider only manages DNS zones/records (`infomaniak_zone`/`infomaniak_record`)
and cloud resources (KaaS, DBaaS), not registrar transfers. Nothing here
depended on it: DNS hosting stays on Bunny (`bunny/dns.tf`) regardless of
which registrar holds the domain.

### KaaS cluster (`infomaniak/kaas.tf`)

One cluster (`infomaniak_kaas.cronjobs`) and one autoscaling node pool
(`infomaniak_kaas_instance_pool.cronjobs`), scaled to zero when idle — the
cronjob it exists for (below) runs ~4h once a week, so a fixed always-on node
would sit idle >99% of the time. Lives inside an existing Infomaniak Public
Cloud project (`public_cloud_id`/`public_cloud_project_id`, no Terraform
resource creates the project itself — a one-time manual step, Manager →
Public Cloud → create project). `region`, `kubernetes_version`,
`flavor_name`, and `availability_zone` are all verified against the real API
(`GET /1/public_clouds/kaas/{regions,versions,availability_zones}` and the
project's `.../kaas/flavors`) rather than guessed — see the comments in
`kaas.tf` for the exact calls, useful again if any of these need to change.

**Unverified, check on the first apply:** whether Infomaniak's autoscaler
actually supports scaling from zero, and whether the cluster's kubeconfig has
the client-certificate shape `infomaniak-k8s/main.tf` assumes (swap in a
bearer `token` there if not).

### CronJob workload (`infomaniak-k8s/cronjob.tf`)

A weekly `kubernetes_cron_job_v1`: 8 vCPUs / 8 GiB RAM, a 200 GiB ephemeral
scratch volume (`volume.ephemeral`, so it's created fresh per run and never
lingers between weeks), and S3 credentials injected via a
`kubernetes_secret_v1` (`env_from`). TODO before the first apply: replace the
`busybox` placeholder image/command with the real job, create
`secrets/infomaniak_cronjob_s3_credentials.json` (gitignored — see the
comment in `cronjob.tf` for its shape) with the real credentials, and verify
`storage_class_name` against `kubectl get storageclass` once the cluster
exists.

### S3 credential (`infomaniak-s3-auth/main.tf`)

Object Storage isn't reachable through the Infomaniak account API at all —
only through the OpenStack API for the Public Cloud project, using OpenStack
EC2-style access/secret keys, not the account token. Rather than the manual
"download `clouds.yaml`, run `openstack ec2 credentials create`" flow
Infomaniak's own docs describe, this module gets there entirely via the
account API and Terraform:

- Connection details (`auth_url`, project ID, username, domains, region) —
  fetched once via `GET .../users/{id}/openrc` (an async job; see the
  comments in `main.tf` for the exact calls) instead of a downloaded
  `clouds.yaml`.
- A password for the project's OpenStack user — this project's user had
  none, so one was set once via `PATCH .../users/{id}` (the one manual,
  non-Terraform-managed bootstrap step here, parallel to the Public Cloud
  project itself needing to exist first for `infomaniak/`). Stored in
  `secrets/infomaniak_openstack_password`; rotating it means re-running that
  `PATCH` with the new value.
- The actual EC2 credential — `openstack_identity_ec2_credential_v3`, a real
  Terraform resource that does exactly what `openstack ec2 credentials
  create` does.

**Unverified / worth knowing:** the AWS provider's default (virtual-hosted-
style S3 addressing) fails against Infomaniak's Swift-S3 layer with
`InvalidBucketName` on `CreateBucket` — `infomaniak-storage/`'s
`s3_use_path_style = true` is required, not cosmetic; removing it breaks bucket
creation (confirmed by reproducing the failure with `TF_LOG=DEBUG`).

### Object Storage (`infomaniak-storage/buckets.tf`)

Buckets for scheduled batch jobs: logs and inter-run caches. They're not for
public downloads; those go through Bunny's `/data/*` CDN. Infomaniak Public
Cloud Object Storage is Swift with an S3-compatible layer on top:
- **Jobs** use the S3 API: `https://s3.pub1.infomaniak.cloud`, path-style
  addressing (see above), `region` a pure compatibility placeholder (data
  stays in Infomaniak's Swiss DCs regardless), with the credential from
  `infomaniak-s3-auth/`.
- **The buckets themselves** are managed through the Swift API with the
  OpenStack provider, since only Swift can set a container's read ACL.
  Infomaniak's S3 layer accepts `put-bucket-acl --acl public-read` but
  silently ignores it (checked 2026-11-10). Until 2026-11-10 the bucket was
  an `aws_s3_bucket`; an `import` + `removed` block moved it over without
  recreating it.

`local.buckets` has one entry, **`osmdiffs-internal`** (created 2026-09-14),
holding the weekly osmdiffs run's `logs/<job-name>.log`. It's
**public-read** (`public_read = true`, Swift ACL `.r:*,.rlistings`):
anyone can list and download its contents without a key, but writing still
needs the credential. Nothing in it is confidential (input URLs, step
timings, memory and feature counts). Keep it that way: anything a job puts
in this bucket is public.

#### Reading without a key

The public address is the **Swift** URL (the S3 URL still needs a key), from
`tofu -chdir=infomaniak-storage output public_urls`:

```sh
B=https://s3.pub1.infomaniak.cloud/object/v1/AUTH_94641c761a454e58b221b309701db850/osmdiffs-internal
curl -sS "$B/?format=json"                 # list: name, bytes, last_modified, …
curl -sS "$B/?prefix=logs/&format=json"    # list one prefix
curl -sS "$B/logs/osmdiffs-manual-20261107c.log" | jq .   # one run's log (JSON lines)
```

This works for any client, including Claude Code sessions in the cloud,
with no secret to hand out. Uploads, deletes and ACL changes without a key
get HTTP 401.

### Setup

1. Create an Infomaniak account API token (used by `infomaniak/`'s
   `infomaniak_kaas` resources and `infomaniak-s3-auth/`'s OpenRC/password
   calls) at
   <https://www.infomaniak.com/en/support/faq/2582/generate-and-manage-infomaniak-api-tokens>
   — Public Cloud read+write scope covers everything here — and save it,
   with no trailing newline, to `secrets/infomaniak_api_token`.
2. Bootstrap `infomaniak-s3-auth/`'s OpenStack password (one-time, see that
   module's comments for the exact `PATCH` call) and save it to
   `secrets/infomaniak_openstack_password`.
3. Create `secrets/infomaniak_cronjob_s3_credentials.json` (see
   `infomaniak-k8s/cronjob.tf`) and replace `cronjob.tf`'s placeholder
   image/command with the real job.

### Usage

Apply in dependency order — each of these reads the previous one's state via
`terraform_remote_state`:

```sh
cd infomaniak && tofu init && tofu apply
cd ../infomaniak-k8s && tofu init && tofu apply

cd ../infomaniak-s3-auth && tofu init && tofu apply
cd ../infomaniak-storage && tofu init && tofu apply
```

(The two pairs are independent of each other — different providers, different
credentials.)

For your own manual access (`aws`/`s3cmd` from a workstation, not through
Terraform), get the credential values with:

```sh
cd infomaniak-s3-auth
tofu output -raw access
tofu output -raw secret
```

and point your client at the endpoint from `infomaniak-storage`'s
`s3_endpoint` output, with **path-style addressing** — same requirement as
the Terraform provider above. For the AWS CLI, a named profile
(`~/.aws/config`) — verified working end-to-end (`cp`/`ls`/`rm`) with
**both** settings below; each was a real, reproduced failure without it:

```ini
[profile infomaniak]
region = us-east-1
endpoint_url = https://s3.pub1.infomaniak.cloud
# NOT nested under `s3 =` below - that block is only for other S3 settings
# (addressing_style etc.); a nested endpoint_url there is silently ignored
# and every request goes to real AWS instead, failing with
# InvalidAccessKeyId (since our key isn't a real AWS key).
request_checksum_calculation = when_required
response_checksum_validation = when_required
# Without the two checksum settings above, `s3 cp` uploads fail with
# "NotImplemented: Transfering payloads in multiple chunks using
# aws-chunked is not supported" - the CLI's default streaming-checksum
# upload encoding, which Infomaniak's Swift-S3 layer doesn't implement.
s3 =
    addressing_style = path
```

then `aws --profile infomaniak s3 ls s3://osmdiffs-internal`. For `s3cmd`
(`brew install s3cmd`), a separate config file (e.g. `~/.s3cfg-infomaniak`,
so it doesn't touch any default `~/.s3cfg`) — also verified end-to-end
(`put`/`ls`/`get`/`del`):

```ini
[default]
access_key = <from tofu output>
secret_key = <from tofu output>
host_base = s3.pub1.infomaniak.cloud
host_bucket = s3.pub1.infomaniak.cloud/%(bucket)s
use_https = True
signature_v2 = True
```

`signature_v2 = True` (not `False`): SigV4 gave `403 SignatureDoesNotMatch`
on any bucket-scoped request (bare `s3cmd ls` with no bucket worked either
way) - a known rough edge for `s3cmd` against non-AWS S3-compatible
backends. Then `s3cmd -c ~/.s3cfg-infomaniak ls s3://osmdiffs-internal`.

## kube-shim

One OpenTofu root module (`kube-shim/`), provisioning the
[kube-shim](https://github.com/brawer/kube-shim) control-plane instance via
its own reusable module
(`github.com/brawer/kube-shim//tofu/upcloud`). Originally added by hand
(issue #36); this replaces that hand-provisioned instance with real
infrastructure-as-code. The old instance's credentials (both
`server.api_tokens` bearer tokens and its `[upcloud]` runtime token) are
being treated as compromised and are **not** reused anywhere here — this
module mints entirely fresh ones, tracked as real OpenTofu state instead of
hand-edited file contents over SSH.

| | |
|---|---|
| **Provider** | UpCloud (`de-fra1`) |
| **IaC** | OpenTofu, via `github.com/brawer/kube-shim//tofu/upcloud`, pinned to a release tag (`?ref=v0.5.1`), with the container pinned to the same release (`image_tag`). Bump both together; changes are pushed to the existing host over SSH, keeping the server and its IPs (see [Upgrading kube-shim](#upgrading-kube-shim)) |
| **State** | Local (`kube-shim/terraform.tfstate`, gitignored) — contains the minted bearer tokens and the worker SSH private key in plain text; see Notes |
| **Cost** | Host: `STARTER-1xCPU-1GB` with its included 10 GB standard disk, 0.4464 cents/h ≈ €3.26/month in `de-fra1` (UpCloud price API, 2026-11; it was €8.26/month on the legacy `1xCPU-1GB` plan until 2026-11-08). Worker VMs and scratch volumes are billed per job on top; see kube-shim's FOCUS cost report under [kube-shim jobs](#kube-shim-jobs) |

### Bringing kube-shim back up

The previous hand-provisioned instance's `kube-shim.service` has already been
stopped (2026-10-15) — its credentials were compromised. These are the exact
steps to stand up a fresh instance via this module and cut DNS over to it:

1. **Create the required secrets** (none of these exist yet):
   - `secrets/kube_shim_upcloud_tofu_token` — an API token from your own
     main UpCloud account (**Account → API tokens**). Only OpenTofu uses
     it, on your machine, to create the host itself; it never reaches the
     server.
   - `secrets/kube_shim_upcloud_runtime_token` — a **different** token,
     created by a dedicated sub-account (`brawer_kubeshim`), that
     kube-shim itself uses at runtime to provision worker VMs. This one is
     stored on the server, so it must not carry your main account's
     permissions:
     1. **People** → add user `brawer_kubeshim`, with a random password (keep
        it in a password manager), no access to existing servers or storage,
        and **Allow access to Control Panel** temporarily on.
     2. Log in as that user (private window) → **Account → API tokens** →
        new token, with **Allow token to create tokens** off. Tokens expire
        after at most 365 days, so note the expiry date.
     3. Back as your main account, **People → Permissions → Edit
        permissions**: turn off both Control Panel access and Basic Auth API
        connections. The token keeps working (Basic Auth settings don't
        apply to API tokens), but the password can't log in anywhere.

   ```sh
   printf %s 'main-account-api-token' > secrets/kube_shim_upcloud_tofu_token
   printf %s 'sub-account-api-token' > secrets/kube_shim_upcloud_runtime_token
   ```

2. **Apply.**
   ```sh
   cd kube-shim
   tofu init
   tofu apply
   ```
   This creates a brand-new host with a fresh IPv4/IPv6 address, firewalled
   to just 22/443/80, running kube-shim with `acme_directory = "production"`
   (see `kube-shim.tf`). Until DNS points at the new host (step 3), the
   first certificate request can't succeed: kube-shim gives up after 5
   minutes, exits, and systemd restarts it 10 s later (`Restart=on-failure`
   in `deploy/kube-shim.container`). It just keeps retrying until DNS is
   right, so there's no staging-first step.

   `user_data` only seeds a brand-new host: the module ignores later
   changes to it (the UpCloud provider would otherwise replace the server).
   Later input changes, such as `image_tag`, `acme_directory` or
   `api_tokens`, reach the existing host over SSH instead; see
   [Upgrading kube-shim](#upgrading-kube-shim). The first apply also does
   that push once, so load the deploy key into your SSH agent beforehand
   (see there).

3. **Cut DNS over.**
   ```sh
   tofu output public_ipv4
   tofu output public_ipv6
   ```
   Put these into `bunny/dns.tf`'s `kube_shim_a`/`kube_shim_aaaa` records
   (replacing the old instance's IPs — that file has its own TODO marking
   exactly where), then:
   ```sh
   cd ../bunny
   tofu apply
   ```
   Do this right after step 2. Every failed attempt while DNS still points
   at the old IP counts against Let's Encrypt's failed-validation limit (5
   per hostname per hour). If you're slow, issuance may stall for up to an
   hour, but it recovers on its own.

4. **Wait for the certificate.** Once DNS resolves (`dig kube-shim.brawer.ch
   A AAAA` against a public resolver, not your own machine's cache), the
   next retry should get a certificate. Confirm with
   `curl -D - https://kube-shim.brawer.ch/livez`, *without* `-k`, so curl
   fails unless the certificate is CA-trusted. If it doesn't succeed,
   check `journalctl -u kube-shim.service` on the host.

5. **Save the operator token.**
   ```sh
   tofu output -json api_tokens | jq -r .operator
   ```
   `api_tokens` is a map keyed by the names in `kube-shim.tf`. Save
   `operator` in a password manager (not another file in this repo) for
   your own `kubectl`/`curl`. `kube-shim-jobs` needs no copy: that module
   reads its own token from this state.

6. **Decommission the old instance.** Once the new one is confirmed healthy
   (`curl https://kube-shim.brawer.ch/healthz` — no token needed, Phase
   15 in the kube-shim repo), delete the old UpCloud server (uuid
   `00621c0b-0244-49d5-88c6-8c76fe568aac`, see `bunny/dns.tf`'s own
   comment) via the UpCloud control panel or API. This module never
   touches it — it was never under this repo's management in the first
   place.

### Upgrading kube-shim

The host runs a pinned container release (`image_tag` in `kube-shim.tf`),
so it never upgrades on its own. To move to a new release:

1. In `kube-shim/kube-shim.tf`, bump both the module `source`'s `?ref=`
   and `image_tag` to the new tag (e.g. `v0.5.2`).
2. Load the deploy key into your SSH agent for an hour. The module pushes
   to the host as `admin` over SSH, and `operator_ssh_private_key` is left
   null, so it uses the agent:
   ```sh
   ssh-add -t 3600 ~/src/kube-shim/secrets/kube-shim-deploy_ed25519
   ```
3. Plan, and check the plan:
   ```sh
   cd kube-shim
   tofu init -upgrade
   tofu plan
   ```
   Expect `terraform_data.push_config` to be replaced and nothing else
   (`upcloud_server.kube_shim` stays in place). **If the plan replaces the
   server, stop:** that means new IPs and steps 2–4 of
   [Bringing kube-shim back up](#bringing-kube-shim-back-up) again.
4. `tofu apply`. On the host, this pulls the new image first (so a bad tag
   fails the apply while the old version keeps running), installs
   `config.toml` and the quadlet unit, and restarts `kube-shim.service`
   once. Better done while no job is running.
5. Check the `server:` header reports the new version:
   ```sh
   curl -sS -D - -o /dev/null https://kube-shim.brawer.ch/livez
   ```

**When the plan replaces the server** (for example kube-shim v0.5.0's
switch to `STARTER-1xCPU-1GB`, which changed the boot disk), follow the
module README's "Moving a host created with v0.4.3 or earlier". In short:
1. Make sure no job is running and none is due.
2. Stop kube-shim and `tar` its `kube-shim-data` directory to this machine.
3. Apply.
4. Update `bunny/dns.tf` to the new IPs and apply `bunny/`.
5. On the new host, stop kube-shim and restore `db.sqlite` and
   `acme-cache/` with `tar --numeric-owner`, then start it again. Keep the
   freshly pushed `config.toml`.

That keeps the CronJobs, Secrets and job history, and the cached
certificate means no new Let's Encrypt request. This was done on
2026-11-08, with about 15 minutes of downtime. Delete the local copy
afterwards: it holds the Secrets' values and the ACME account key.

If the push fails (for example, SSH isn't reachable),
`terraform_data.push_config` is left tainted and the next `tofu apply`
retries it. The running service is untouched until the restart.

### Rotating credentials

Each client has its own named bearer token (`api_tokens` in
`kube-shim.tf`), so one can be replaced without touching the others:

1. Add a new name next to the old one, e.g. `kube-shim-jobs-2027 = {}`,
   and apply (pushed in place, see [Upgrading kube-shim](#upgrading-kube-shim)).
   Both tokens now work.
2. Move the client to the new name: for `kube-shim-jobs`, the token key in
   `kube-shim-jobs/main.tf`; for `operator`, your password manager.
3. Remove the old name and apply again. Or, instead, give it
   `expires_at = "2027-01-01T00:00:00Z"` and kube-shim rejects it from then
   on without another apply.

The other two secrets on the host have no such knob, and both are pushed in
place too:
- **Worker SSH key:** `tofu apply -replace=module.kube_shim.tls_private_key.worker_ssh`,
  while no job is running (running workers only accept the old key).
- **UpCloud runtime token** (`brawer_kubeshim`, expires after at most 365
  days): create a new token as that user, write it to
  `secrets/kube_shim_upcloud_runtime_token`, apply, then revoke the old one
  in the UpCloud Hub.

The module's own [Rotating credentials](https://github.com/brawer/kube-shim/tree/main/tofu/upcloud#rotating-credentials)
has the details. Up to module v0.3.x, every one of these secrets was also
written into the server's `user_data` (brawer/kube-shim#103), and this host
still carries those values there. All three were rotated once on the
upgrade to v0.4.0 (2026-11-07), so what's left there no longer works.

Jobs themselves are scheduled from `kube-shim-jobs/`; see
[kube-shim jobs](#kube-shim-jobs).

### Notes

- Local state contains the minted bearer tokens, the worker SSH private
  key, and whatever credentials `main.tf`'s provider block uses, all in
  plain text — same caveat as every other module here (see top-level
  Notes), worth repeating given how sensitive this one specifically is.
- `github.com/brawer/kube-shim//tofu/upcloud`'s own README has a "Verified
  vs. not" section. Starting `kube-shim.service` on first boot failed in
  v0.2.9 (fixed in v0.3.0, kube-shim#83); the host that was set up with
  v0.2.9 had it started by hand. If step 2 above ever seems to hang, check
  `systemctl --user --machine=kube-shim@ status kube-shim.service` on the
  host first.

## kube-shim jobs

One OpenTofu root module (`kube-shim-jobs/`) holding the Kubernetes objects
(CronJobs, Secrets) that run on [kube-shim](#kube-shim). Each job runs on
its own short-lived UpCloud worker VM, billed only while it runs.

| | |
|---|---|
| **Talks to** | `https://kube-shim.brawer.ch`, with the bearer token read from `kube-shim/`'s state (`terraform_remote_state`, no secrets file) |
| **State** | Local (`kube-shim-jobs/terraform.tfstate`, gitignored) — contains the S3 credentials in plain text |
| **Jobs** | `osmdiffs-weekly`: Wednesdays 16:30 UTC, 6 CPU / 8 GB, 300 GB MaxIOPS scratch, `ghcr.io/brawer/osmdiffs:v0.10.0` |

Needs kube-shim v0.4.0 or later: env values (kube-shim#84), worker sizing
(#85), `securityContext`/`mountPath` (#86), the provider's default-valued
fields (#92), `suspend` and CronJob updates (#105), and protobuf request
bodies (#106).

The CronJob runs on schedule (`suspend = false`). The first production run
was started by hand on 2026-11-07, as PRODUCTION.md asks, and published
`data/datapackage.json` as designed. To apply:

```sh
cd kube-shim-jobs
tofu init
tofu apply
```

To pause the schedule, set `suspend = true` in `osmdiffs.tf` and apply.
`starting_deadline_seconds` (1 h) keeps a later unsuspend from starting a
catch-up run for a Sunday that was missed while suspended.

To run it once by hand, `POST` a Job built from the CronJob's
`spec.jobTemplate.spec` to `/apis/batch/v1/namespaces/default/jobs` with the
`operator` token (that's how the 2026-11 runs were started; `kubectl create
job --from=cronjob/...` hasn't been tried against kube-shim). Then check
`https://osmdiffs.brawer.ch/data/datapackage.json`, and the run's
`logs/<job-name>.log` in `osmdiffs-internal`. On success, osmdiffs writes
nothing to stdout or stderr, so `kubectl logs` is empty.

Cost: kube-shim's FOCUS cost report
(`GET /apis/cost.kube-shim.brawer.ch/v1/report?from=YYYY-MM-DD&to=YYYY-MM-DD`)
lists each run's worker VM, boot disk, IPv4 and scratch volume. The
6-CPU run on 2026-11-07 came to €0.93; a 12-CPU test run was slower and
cost €1.23 (see the comment in `osmdiffs.tf`).

To move to a new osmdiffs release, bump the pinned `image` tag in
`osmdiffs.tf` and apply; it takes effect from the next run.

The S3 destinations are the same ones the Infomaniak test run used
(re-checked 2026-11-06): Bunny storage zone `osmdiffs-data-de` (public) and
Infomaniak bucket `osmdiffs-internal` (logs).

## License

MIT — see [LICENSE](LICENSE).
