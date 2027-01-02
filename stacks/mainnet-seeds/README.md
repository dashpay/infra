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
| `check-seed.py` | Says from outside whether a seed is in order |
| `files/seed-cert.sh` | Gets and renews the certificate for name and address, every half hour if needed |

There is no secret in the stack and no data on the hosts that cannot be
synced again. There is no SSH; log in with SSM Session Manager.

## Building or replacing a host

A seed's address is on the instance that `local.serving` (`seeds.tf`) names
for it. An apply moves no address until an instance is written there. One
seed at a time:

1. **Build.** For a new seed, apply. To replace a running host, first take
   the instance out of the state, and leave `serving` as it is: the old host
   keeps the address while the new one syncs.

   ```sh
   terraform state rm 'aws_instance.seed["seed-1"]'
   terraform apply
   ```

   The plan must show one host to add and nothing to destroy. Remove the old
   host by hand at the end.

2. **Sync.** Core takes several hours, and Platform, which starts after it,
   several more. On the host:

   ```sh
   sudo -iu dashmate dashmate status
   ```

   When both chains are at the tip, reboot the host once, while nothing
   depends on it. All eight containers must come back, and both chains must
   reach the tip again.

   Then rehearse the certificate, which is otherwise ordered for the first
   time when clients already wait for it: the same order, from Let's
   Encrypt's staging server and for the address the host has now.

   ```sh
   ip=$(curl -s https://checkip.amazonaws.com)
   sudo docker run --rm -p 80:80 goacme/lego:v4.31.0@sha256:9b1cac84ffee7c9117cad9b18bf2a3e527a4eea0e439f852f56f63b351c8cb7b \
     --server https://acme-staging-v02.api.letsencrypt.org/directory --accept-tos \
     --path /tmp/rehearsal --key-type rsa2048 --http --http.port :80 --disable-cn \
     --domains "$ip" run --profile shortlived
   ```

3. **Serve.** Write the new instance's id for the seed into `serving` and
   apply. That takes the address from the old host. Then at once, on the new
   one:

   ```sh
   sudo systemctl start seed-cert; echo "exit status $?"; sudo journalctl -u seed-cert -n 5 --no-pager
   ```

   It must say `exit status 0` and `certificate until`. If it says `nothing to do`, the host does
   not know its new address yet: run it again after a few seconds. Until it
   is done, normally well under a minute, clients get a self-signed
   certificate and turn to another seed.

4. **Check from outside** before the next seed. `./check-seed.py seed-1` must
   end in `OK`: the certificate is trusted for the name and for the address,
   and both chains are at the tip. `--at <address>` asks a host that does not
   have the seed's address yet, without the certificate.

**The way back:** write the old host's instance id into `serving` and apply,
with `-target='aws_eip_association.seed["seed-1"]'` while other seeds named
there have not been moved yet.
Never remove the entry, which would leave the address on no host, and never
move an address by hand without writing the same instance here: the next
apply would move it back.

## Upgrading

On the host, one seed at a time: install the new release's package as root,
then

```sh
sudo -iu dashmate dashmate update
sudo -iu dashmate dashmate restart
```

`seed-setup.sh` has the version and checksum a new host starts with; raise
them too. That does not change running hosts.

**The seeds have to be upgraded before a hard fork activates.** One that is
not stays at the fork's height and goes on answering with an old masternode
list, which looks healthy to a check that only connects.
