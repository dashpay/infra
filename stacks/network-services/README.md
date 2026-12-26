# network-services

Mainnet Insight, the two DNS seeders, the two Platform Explorer hosts and
the Hyphen testnet host.
Insight and the seeders were moved from the old `dashevo` account on
2026-11-20 (#19), built by hand and by script, and adopted here as they run.
The Explorer hosts were built here in December 2026.

Every host is in the account's default VPC and has no SSH. Reach one with
SSM Session Manager: `aws ssm start-session --target <instance id>`.

## What is here

### Mainnet Insight

`insight.dash.org`, `explorer.dash.org`, `api.dash.org` and
`insight.dashevo.org`: the public block explorer and its API for Dash
mainnet. One host, one load balancer.

**Since 2026-12-11 there are two hosts in `insight.tf`, and the first does
not serve.** Insight moved to Core 24 on a second host built beside the
first by hand, `insight-mainnet-2` (`i-094a01e0015e08e2a`, `m7a.2xlarge`, a
200 GB data volume). The load balancer sends to it. It was adopted on
2026-12-26 as `aws_instance.insight_serving`: Terraform holds its
termination protection, its metadata settings and its tags, and could not
build it again. The first host, `insight-mainnet`
(`aws_instance.insight`), is stopped and kept with its disks and its
address. Everything below that says "the host" was written for that first
host, and the rebuild notes further down have not been tried with two
hosts.

| File | What |
|---|---|
| `insight.tf` | The host `insight-mainnet` (stopped; `m7a.large` ordinarily, `us-west-2d`; Terraform does not hold the running host to that size, because it is enlarged when Core runs out of memory), its role `insight-ssm`, its security group, the 150 GB data volume, the Elastic IP `68.67.122.192`, and the image a new host is built from |
| `insight-lb.tf` | The load balancer `insight-mainnet`, its listeners (80 and 443), target group, security group and certificate, and the record `insight.dashevo.org` |
| `files/insight-user-data.yaml` | The host's first-boot instructions |

On the host (Ubuntu 20.04), `/home/ubuntu/docker-compose.yml` runs two
containers: `dashcore` and `insight`. On the serving host they are
`dashpay/dashd:24.0.6` and `dashpay/insight:4.0.11`, pinned by digest; on
the stopped one `dashpay/dashd:22` and `dashpay/insight:4.0.10`. Their
configuration, `dash.conf` and
`dashcore-node.json`, is beside the compose file. The load balancer talks to
Insight on port 3001. nginx on the host's port 80 only serves a 404 and is
not used.

The data volume is mounted at `/mnt` and is Core's data directory: the block
files, the chain state and the address, transaction and spent indexes that
Insight reads through Core. Insight keeps no database of its own. On
2026-11-20 it held 112 GB.

### DNS seeders

`dnsseed.tf`: `dnsseed-mainnet` (`68.67.122.246`) and `dnsseed-testnet`
(`68.67.122.247`), their shared role `dnsseed-ssm` and security group
`dnsseed` (UDP 53 in). Each is a `t4g.micro` running one container,
`nmarley/dnsseed:0.1.6-alpine`, from `/opt/dnsseed/docker-compose.yml`. The
seeder crawls the network and answers DNS with addresses of reachable nodes.
It stores nothing.

`files/dnsseed-user-data.sh.tftpl` is the first-boot script. Rendered, it is
byte for byte what the two running seeders were built with.

To check a seeder: `dig +short dnsseed.dash.org @68.67.122.246` (testnet:
`test-dnsseed.dash.org @68.67.122.247`) returns about 25 addresses.

### Platform Explorer

`explorer.tf`: `explorer-testnet` (`t3.large`, 100 GB) and `explorer-mainnet`
(`t3.xlarge`, 200 GB), a role for each (`platform-explorer-host-testnet`,
`-mainnet`), the security group `platform-explorer` (80 and 443 in, IPv4
and IPv6), one Elastic IP and one IPv6 address each, the four names under
`networks.dash.org`, and the bucket their database dumps are copied to. A
host reaches only its own network's part of that bucket: it writes
`dumps/<network>/` and reads `transfer/<network>/`.

| Network | Site | API |
|---|---|---|
| testnet | `explorer.testnet.networks.dash.org` | `api.explorer.testnet.networks.dash.org` |
| mainnet | `explorer.mainnet.networks.dash.org` | `api.explorer.mainnet.networks.dash.org` |

#### IPv6

The default VPC has an IPv6 block of Amazon's for these two hosts
(`network.tf`): a `/56` on the VPC, a `/64` on the default subnets of
`us-west-2a` and `us-west-2b`, a `::/0` route to the internet gateway, and
two rules (number 101, in and out) in the VPC's default network ACL that
allow IPv6. AWS adds those rules itself only to an ACL nobody has changed,
and this one has a hand-made deny rule, so they are made here; without
them the ACL drops every IPv6 packet. No other host in the VPC has an IPv6 address, and none gets one unless its
resource asks for it.

There is no Elastic IP for IPv6. A host's address belongs to its network
interface and stays through a stop and a start. What keeps it across a
rebuild is `ipv6` in `local.explorers`. It is filled in two steps, because
the provider replaces a running instance whose `ipv6_addresses` is changed
and only adds an address in place through `ipv6_address_count`:

1. With `ipv6 = null` an apply gives the host one address of AWS's choice
   and publishes no AAAA record. The plan must show the instance **updated
   in place**. The address is in the output `explorer`.
2. Check that the host answers on it (below), then write the address into
   `ipv6`, exactly as the output prints it. The plan must then show the
   network's two AAAA records and **no change to the instance**. If it
   shows a replacement, do not apply.

Check, from a machine with IPv6, with the name still resolving to IPv4 only:

```
curl -6 -sS -o /dev/null -w '%{http_code}\n' --resolve explorer.testnet.networks.dash.org:443:[<address>] https://explorer.testnet.networks.dash.org/
```

and on the host that it holds the address (`ip -6 addr show dev ens5`) and
reaches out over it (`curl -6 -sS -o /dev/null -w '%{http_code}\n' https://ipv6.google.com`).
An AAAA record goes out only after that: Let's Encrypt validates over IPv6
when a name has one, so a record for an address that does not answer puts
the certificate at risk.

Never change an address once it is written, the number of a subnet in
`local.ipv6_subnets`, or the VPC's block (`prevent_destroy`): each loses the
addresses, and four AAAA records in a zone that is not ours name them.

Each host (Ubuntu 24.04, x86-64) runs two things:

- a dashmate full node with Platform, as the user `dashmate`. It is not a
  masternode and accepts no connections;
- the Explorer, as the compose project `pe` in `/opt/pe-prod`: Postgres, the
  indexer, the API, the frontend and Caddy. The indexer and the API read the
  node on the same host through dashmate's Docker network. Caddy holds ports
  80 and 443 and gets its certificates from Let's Encrypt.

`files/explorer-user-data.sh` is the first-boot script: Docker, the AWS CLI
and a swap file. The node and the Explorer are set up on the host afterwards,
with the files in `files/explorer/`:

| File | What |
|---|---|
| `node-setup.sh` | Installs dashmate from the release's package and configures and starts the full node. dashmate's own `setup` is an interactive wizard; this does the same with `dashmate config set` |
| `docker-compose.yml`, `Caddyfile` | The Explorer, the same on both hosts |
| `env.testnet`, `env.mainnet` | What differs between the networks: names, ports, the epoch length |
| `pe-db-backup`, `pe-db-backup.service`, `pe-db-backup.timer`, `pe-db-restore-test` | The nightly dump of the Explorer's database (03:40 UTC), kept on the host and copied to the bucket, and a test that restores a dump into a throwaway container |
| `install.sh` | Puts all of the above in place on a host. It starts and restarts nothing |

Each site answers on two names with no redirect between them: ours and the
`dashhq.org` one (`SITE_HOSTS` and `API_HOSTS` in the env files).

The Explorer's images are local tags on the host (`pe-api:local`,
`pe-indexer:local`, `pe-frontend:<network>-prod`). How the Explorer is
updated with a network upgrade is in the operators' runbook, not here.

### Platform Explorer images

`explorer-images.tf`: the CodeBuild project `platform-explorer-images`, its
role and log group, and three ECR repositories, `platform-explorer/api`,
`platform-explorer/indexer` and `platform-explorer/frontend`. The hosts' role
may pull from them.

The build's code is `explorer-images/`:

| File | What |
|---|---|
| `images.env` | The refs of `pshenmic/platform-explorer` each image is built from |
| `patches/<image>/*.patch` | Our changes on top of that ref, applied in name order. Every patch here should also be a pull request upstream |
| `Dockerfile.indexer`, `Dockerfile.frontend` | Ours, each a copy of upstream's with the differences named at its top. The API is built with upstream's own Dockerfile |
| `frontend/env`, `frontend/package-lock.json` | The frontend's settings (our site names) and the dependency versions it is built with |
| `build.sh` | Clones upstream, applies the patches, builds, pushes |

A tag is made from the ref and from everything of ours that goes into the
image: `platform-explorer/api:277cbc7c`,
`platform-explorer/indexer:277cbc7c-<hash>`,
`platform-explorer/frontend:2.6.2-<hash>-mainnet`. Tags never move, and a tag
that exists is not built again.

To build: change `images.env` or the patches, `terraform apply` (which uploads
the code), then

```sh
aws codebuild start-build --project-name platform-explorer-images
```

Add `--environment-variables-override name=IMAGES,value=frontend` to build one
image only. The log is in CloudWatch, `/aws/codebuild/platform-explorer-images`,
and ends with the tags and digests of what was built. A build of all four
images took nine minutes on 2026-12-09.

Nothing starts a build by itself and nothing moves a host to a new image.
On the host, as root:

```sh
pe-set-image api 277cbc7c --try-only     # pull it, run it beside the live one, change nothing
pe-set-image api 277cbc7c                # the same, then swap it in
pe-set-image api --rollback              # back to the image before
```

and likewise for `indexer` and `frontend` (whose tag is given without the
network). The script (`files/explorer/pe-set-image`) keeps the image it
replaces as `<local name>-prev` and recreates that one service only. It does
not run database migrations.

Both hosts run the pipeline's images since 2026-12-09. Compared with the
hand-built ones they replaced: the API's files are the same byte for byte,
the indexer binary differs by 5 KB in 24 MB with the same 84 migrations, and
each site's API gave the same answers as before on the same requests.

Two secrets exist on each host and nowhere else: the database password and
the Explorer's Core RPC password, in `/opt/pe-prod/.secrets` (root only),
made by `node-setup.sh`.

Until December 2026 these were two DigitalOcean droplets under `dashhq.org`.

### Hyphen

`hyphen.tf`: `hyphen-testnet` (`m7a.large`, 100 GB), its role `hyphen-host`
(SSM only), the security group `hyphen` (80 and 443 in), one Elastic IP and
the name `hyphen.testnet.networks.dash.org`.

Hyphen (`dashpay/hyphen`) is the block explorer that is to replace Insight.
The host runs that repository's Docker Compose deployment kit from a
checkout in `/opt/hyphen`: a Core node with `txindex`, PostgreSQL, `hyphend`,
the web UI and the kit's proxy, which gets its certificate from Let's
Encrypt. `hyphend` serves Hyphen's own API under `/api/v1` and its
Insight-compatible API under `/insight-api` and `/socket.io`.

The testnet host is a test bench: it exists to compare the
Insight-compatible API with Insight itself. Nothing on it is unique. It has
no termination protection, and the chain and the index are rebuilt from the
network.

## What is not here

- **The `dashhq.org` names** (`pe.dashhq.org`, `api.pe.dashhq.org`,
  `testnet.pe.dashhq.org`, `api.testnet.pe.dashhq.org`). The zone is not
  ours. They must be A records for the Explorer hosts' addresses (output
  `explorer`, `public_ip`); Caddy on the hosts answers for them beside our
  own names. Once a host's IPv6 address is written into `local.explorers`
  they may have AAAA records for it as well (`ipv6` in the same output),
  and must not have any other.
- **The `dash.org` names.** `dash.org` is a Cloudflare zone, changed by
  hand. It must say:

  | Name | Record |
  |---|---|
  | `insight.dash.org`, `explorer.dash.org` | CNAME to the load balancer (output `insight.load_balancer`), proxied |
  | `api.dash.org` | CNAME to the load balancer, not proxied |
  | Three `_<hash>.<name>.dash.org` names | CNAMEs that keep the certificate renewing (output `insight.certificate_validation`) |
  | `seed.dash.org` | A `68.67.122.246` |
  | `dnsseed.dash.org` | NS `seed.dash.org` |
  | `test-seed.dash.org` | A `68.67.122.247` |
  | `test-dnsseed.dash.org` | NS `test-seed.dash.org` |

- **The zone `dashevo.org`**: the `dns` stack. This stack owns two records
  in it: `insight.dashevo.org` and the certificate's validation record for
  that name.
- **The default VPC and its subnets**: nobody's. They are looked up. The
  exceptions are the VPC's IPv6 block and the two default subnets that carry
  IPv6, which are adopted here (`network.tf`); the stack changes nothing
  else about them. The VPC's network ACL is looked up too: this stack owns
  the two IPv6 rules numbered 101 in it and no other rule.
- **The address pool**: the `account` stack.
- **What runs on the hosts.** Terraform makes a host and hands it a
  first-boot script. The containers, their versions and their configuration
  on the Insight host are changed on the host. Nothing here deploys to it.
- **The two snapshots behind the image** (`snap-0f482eefe10834fb3`, the
  root disk; `snap-03b031047841d6bbf`, the chain data). The image names
  them, and AWS refuses to delete a snapshot while its image exists.

## Rebuild from nothing

Needs the `account` stack (address pool) and the `dns` stack (zone
`dashevo.org`). Delete `imports.tf`, then `terraform apply`.

### The seeders

Terraform recreates everything. A new seeder needs nothing but its address:
it installs Docker, starts the container and has a full list of nodes within
minutes (under three on 2026-11-20). To replace one that misbehaves, take
termination protection off first, in an apply of its own. AWS refuses to
terminate a protected instance and the provider does not lift the protection
itself; a `-replace` alone can remove the address association and then fail
on the termination, leaving the address with no seeder behind it.

1. In `dnsseed.tf` set `disable_api_termination = false`, then `terraform
   apply` and check that the plan changes only that attribute.
2. ```sh
   terraform apply -replace='aws_instance.dnsseed["testnet"]'
   ```
3. Set `disable_api_termination = true` again and apply.

The address stays, so nothing at Cloudflare changes.

What would be lost: nothing, as long as the two addresses are kept. If an
Elastic IP itself is released, Terraform allocates another from the pool and
the A record at Cloudflare has to be changed to it.

### Platform Explorer

Terraform recreates the host, its address association and the names. Then,
through SSM, as root:

1. Copy `files/explorer/` to the host (the bucket's `transfer/` prefix is
   there for that: the host's role reads it).
2. `node-setup.sh <network>`. The node syncs from the network: Core first,
   then Platform from its first block.
3. `install.sh <network>`.
4. Pull the three images from the registry and give them their local names
   (`pe-set-image` does both once a service runs; for the first start, `docker
   pull` and `docker tag` by hand), restore the newest dump from
   `s3://dash-platform-explorer-backups-854439639386/dumps/<network>/` into
   Postgres (`cd /opt/pe-prod && docker compose up -d postgres`, then
   `pg_restore`), and start the rest once the node is at the tip:
   `docker compose up -d`.

What would be lost with a host: nothing that cannot be had again. The chain
comes from the network, the database from the dump (or, slowly, from the
indexer reading the chain from the first block), the certificates from Let's
Encrypt, the images from the registry (and the registry from a build:
"Platform Explorer images" above).

The addresses stay (`prevent_destroy`), so nothing in `dashhq.org` changes.

### Insight

These notes rebuild the host in `insight.tf` from the image of 2026-11-20,
which is Core 22. They were written before the move to a second host on
2026-12-11 and do not cover that host (`aws_instance.insight_serving`), of
which no image exists. Its data
volume was made from `snap-0d2afcbe6ed8e2e1d`, a snapshot of the first
host's volume taken that day: Core 22's data, before Core 24 migrated its
indexes. Nothing here holds a snapshot of the volume as it is now.

How much has to be restored depends on what is lost.

**The host is lost, the data volume is not.** `terraform apply` launches a
new host from the image, attaches the data volume, moves the address and
registers the host with the load balancer. No chain data has to be copied or
synced. Then:

- The root disk is the old host as it was on **2026-11-20 13:32 UTC**.
  Anything changed on the host after that (a Core or Insight upgrade,
  `dash.conf`, the compose file) is gone and has to be done again. **After
  changing the host, make a new image of it** and put its id and snapshot
  ids in `insight.tf`; nothing makes one automatically.
- The first boot waits 60 seconds for the data volume. Terraform attaches it
  only once the instance runs, which can be later. If `/mnt` is empty and
  Docker is not running, start them through SSM: `sudo mount /mnt && sudo
  systemctl start docker`.
- This path has not been tried.

**The data volume is lost too.** Terraform makes a new volume from the
image's snapshot: the chain as Core had it on 2026-11-20 13:32 UTC.

**The zone is unavailable** (change `local.insight_zone`). That is two cases:

- *AWS has already deleted the host and the volume.* Same as above: change
  the zone and apply.
- *They still exist, in a zone that does not work.* Changing the zone means
  replacing the instance and the volume, and both are `prevent_destroy`, so
  Terraform refuses the plan. Keep the old ones (they may come back, and the
  volume holds the chain), but fence the old host first:
  1. Deregister it from `insight-mainnet` by hand (`aws elbv2
     deregister-targets`) and check with `describe-target-health` that it is
     no longer listed. If the zone comes back, the old host must not start
     serving again on its own. Stop it as soon as AWS lets you.
  2. Delete the import blocks for `aws_instance.insight`,
     `aws_ebs_volume.insight_data` and `aws_volume_attachment.insight_data`
     from `imports.tf`. Otherwise the next plan imports the old resources
     back by their ids.
  3. Take them out of the state: `terraform state rm aws_instance.insight
     aws_ebs_volume.insight_data aws_volume_attachment.insight_data`, and
     tag them `retained-zone-outage` in AWS.
  4. Change `local.insight_zone` and follow the two-stage restore below.
     `prevent_destroy` protects the new resources exactly as before; it is
     never taken off.

  Delete the old instance and volume by hand once the new host serves.

Two things then take time, and both were measured when the host was moved on
2026-11-20:

1. *A volume made from a snapshot is slow until every block of it has been
   read once.* Until then Core answers too slowly for Insight and most
   requests fail, while the load balancer still shows the host as healthy.
   Read the whole device through SSM, in parallel. With 24 readers, 150 GB
   took 101 minutes; one reader manages 7 MB/s, which would be about six
   hours. For example, after checking the device name with `lsblk`:

   ```sh
   for i in $(seq 0 23); do
     sudo dd if=/dev/nvme1n1 of=/dev/null bs=1M iflag=direct skip=$((i * 6400)) count=6400 &
   done; wait
   ```

2. *Core catches up.* It first replays what it had not flushed when the
   image was taken (490 blocks, 78 minutes on the still-loading volume),
   then downloads every block made since. On 2026-11-20 that was four hours
   of blocks. For an older image it is longer, and how much longer has not
   been measured.

On 2026-11-20 the new host was launched at 16:10 UTC and answered like the
old one at 18:01: **about two hours**, with an image under three hours old.

**Keep clients off a rebuilt host until it is ready**, and do that before the
apply, not after. The same apply that launches the host registers it with
the existing load balancer (`aws_lb_target_group_attachment.insight` in
`insight-lb.tf`). Its health check passes long before the host answers
properly, and a load balancer whose only target is unhealthy sends traffic
to it anyway, so neither the health check nor a later DNS change keeps
clients away. In two stages:

1. Apply with the attachment held back:
   `terraform apply -target=aws_instance.insight -target=aws_volume_attachment.insight_data -target=aws_eip_association.insight`
   (add the volume when it is new). Nothing is registered with the load
   balancer.
2. Warm the volume and wait until `/insight-api/sync` on the host itself
   (through SSM, `curl localhost:3001/insight-api/sync`) reports the current
   height and a few address and block requests answer in about a second.
   Then run a plain `terraform apply`, which registers the host.

**The image and its snapshots are lost as well.** Then nothing restores the
host. It has to be built by hand (Ubuntu, Docker, the compose file and
configuration described above) and Core has to sync mainnet from the first
block with its indexes on. Expect days; it has not been measured.
The compose file and `dash.conf` exist only on the host and in the image.

**The certificate.** A new certificate is issued only after its validation
records exist. Terraform creates the one in `dashevo.org`. The three for the
`dash.org` names have to be put into Cloudflare by hand (output
`insight.certificate_validation`), and the first `terraform apply` fails at
the HTTPS listener until that is done and the certificate is issued. Run it
again then. A new load balancer has a new name: update the three CNAMEs at
Cloudflare.

## What an operator must know

- **Insight is one serving host in one zone.** The stopped first host
  still holds Core 22. There is no scheduled snapshot of either host's
  disks and no image of the serving host.
- **The data volume is still marked "delete on termination"** on both
  hosts, because each was created with its instance and not on its own.
  Terminating an instance in the console or the API deletes its chain data
  with it. Termination protection is on on both (on the serving host since
  2026-12-26) and must stay on. The flag can be cleared without stopping
  anything, for the serving host and for the stopped one:

  ```sh
  aws ec2 modify-instance-attribute --instance-id i-094a01e0015e08e2a \
    --block-device-mappings '[{"DeviceName":"/dev/sdf","Ebs":{"DeleteOnTermination":false}}]'
  aws ec2 modify-instance-attribute --instance-id i-073cce4ac3c49b6f6 \
    --block-device-mappings '[{"DeviceName":"/dev/sdf","Ebs":{"DeleteOnTermination":false}}]'
  ```

- **A container on Docker's own network does not reach its host's role**:
  the metadata hop limit is 1 on every host of this stack since December
  2026. What uses a role runs on the host itself. A container started with
  the host's network would still reach it; none of the compose files in
  this repository does that, and those of Insight, Hyphen and dashmate are
  not here.
- **The Explorer hosts changed role in December 2026**, from the shared
  `platform-explorer-host` to one each. The shared role still exists,
  unused, as the way back (`explorer.tf` says when it goes).
- **The Explorer image build's code is in its own bucket**
  (`dash-platform-explorer-build-…`, versioned), which only Terraform
  writes, and the build runs the exact version Terraform uploaded.

- **The health check accepts any status from 200 to 499.** It shows whether
  Insight's port answers, not whether Insight works. Use
  `https://insight.dash.org/insight-api/sync` to see that.
- **The load balancer has deletion protection** since December 2026.
- The load balancer's addresses are Amazon's, not from the owned pool. No
  DNS record names them directly.
- Port 80 forwards to Insight like port 443. It does not redirect to HTTPS.
- The seeders answer on UDP only.
