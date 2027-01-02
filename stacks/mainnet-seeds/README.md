# mainnet-seeds

`seed-1`, `seed-2` and `seed-3.mainnet.networks.dash.org`: the nodes the Dash
SDKs have built in and take their first masternode list from.

| Seed | Region | Address |
|---|---|---|
| `seed-1` | `us-west-2` | `34.211.174.194` |
| `seed-2` | `eu-central-1` | `3.76.148.150` |
| `seed-3` | `ap-southeast-1` | `3.0.60.103` |

`seed-4` is not here: it is not in this AWS account.

Each host is a dashmate full node with Platform, not a masternode. The hosts
before these were made by hand, ran Core 22 and Platform 1.7.1, and stopped
at block 2,588,543 when Core v24 activated on 2026-12-14.

## What is here

| File | What |
|---|---|
| `seeds.tf` | Hosts, role (SSM only), firewall, the three addresses and names |
| `imports.tf` | The addresses and names, which existed before |
| `files/seed-setup.sh` | Sets up the node on first boot; tried again until it succeeds |
| `files/seed-cert.sh` | Gets and renews the certificate for name and address, every half hour if needed |

There is no secret in the stack and no data on the hosts that cannot be
synced again. There is no SSH; log in with SSM Session Manager.

## Building or replacing a host

**A plain `terraform apply` moves the seed's address to the new host at
once, before it has synced.** So apply in two steps, and for a replacement
one seed at a time.

1. The hosts, without their addresses. Nothing that serves is touched:

   ```sh
   terraform apply -target='aws_instance.seed' \
     -target='aws_vpc_security_group_ingress_rule.seed' \
     -target='aws_vpc_security_group_egress_rule.seed' \
     -target='aws_route53_record.seed'
   ```

   To replace a running host, first take its instance out of the state
   (`terraform state rm 'aws_instance.seed["seed-1"]'` and the same for its
   `aws_eip_association`), so that it goes on serving while the new one
   syncs. Remove the old host by hand afterwards.

2. Wait until the node is at the tip of both chains. Core takes several
   hours, and Platform, which starts after it, several more:

   ```sh
   cd /home/dashmate && sudo -u dashmate -H dashmate status
   ```

   Then reboot the host once and see that all eight containers come back,
   while nothing depends on it yet.

3. Move one address, which takes it from the old host:

   ```sh
   terraform apply -target='aws_eip_association.seed["seed-1"]'
   ```

   Then run `systemctl start seed-cert` on the host. Until it has finished,
   well under a minute, the seed answers with a self-signed certificate.
   Check the seed from outside before the next one. The way back is to
   associate the address with the old host again.

4. `terraform plan` says "No changes".

## Upgrading

On the host, as for any dashmate node: install the new release's package,
then `dashmate update` and `dashmate restart`, one seed at a time. The
version in `seed-setup.sh` is what a new host starts with; raise it too. It
does not change running hosts.

**The seeds have to be upgraded before a hard fork activates.** One that is
not stays at the fork's height and goes on answering with an old masternode
list, which looks healthy to a check that only connects.
