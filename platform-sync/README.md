# platform-sync

Replays Dash Platform from genesis on testnet and on mainnet, every night a
new Drive version exists, and reports whether the node reached the network's
tip. It answers one question before a release does: *can this version still
sync the real chains from block 1?*

It runs on one machine we already own (`ubuntu-server-2`), not on AWS
([#26](https://github.com/dashpay/infra/issues/26)).

## How it fits together

```
release watcher  (release_watch.py: a new dev or rc release) ──┐
nightly timer    (platform-sync-nightly.timer, 00:30 UTC) ─────┼─ write ─▶ /srv/platform-sync/spool/requests/<id>.json
root's command line  (platform_sync.py request) ───────────────┘           (root only)
                                        │
                 platform-sync@testnet ─┤  one daemon per network (platform_sync.py)
                 platform-sync@mainnet ─┘  ── writes ──▶ /srv/platform-sync/spool/status/…
                                        │ docker compose
                                        ▼
        per network: core (kept) + drive_abci + drive_tenderdash (wiped each run)
```

- **A replay is asked for with a request file**, and three things on the host
  write one, all of them as root: the release watcher, the nightly timer and
  root's command line. Nothing outside the host can ask. There is no GitHub
  workflow and no runner (see "Who may ask for a replay").
- **Core is long-lived.** Each network has its own Core container that stays
  synced. A run never touches it.
- **A run** stops Drive and Tenderdash, deletes their data, starts them with
  the requested Drive image and watches until the node is at the tip.
- **Between runs** the node keeps following the tip, and the daemon keeps
  `spool/status/<network>.json` current (height, image, last result).
- The containers are dashmate's own compose services. dashmate (a release
  tarball in `/srv/platform-sync/dashmate`, with its own home directory)
  renders the configuration; `compose.override.yml` moves the data (Core to a
  fixed-size disk filesystem, Platform state to memory), removes the
  published ports and caps logs, CPU and memory.

## The nightly, and what "auto" runs

`platform-sync-nightly.timer` starts `platform-sync-nightly.service` at 00:30
UTC. The service files one request for each network, the one
`platform_sync.py request --network <network> --nightly` files: image `auto`,
not forced (`nightly-<time>-<network>`). A night on which the host is down at
00:30 is missed.

`auto` is the newest published tag of `dashpay/drive` that looks like a release,
prereleases included (`5.1.0-dev.2`, `5.1.0-rc.1`, `5.1.0`), with the
Tenderdash image dashmate ships for that same tag. If that image already
passed and the node is still following, the night is skipped.

Newest means the highest version, not the tag that was pushed last, so a tag
that is pushed again does not become what every night runs. On 2026-12-26
that is `5.2.0-dev.1`, although `5.1.3` was pushed after it. A patch release
of an older line is therefore not what the nightly runs, and the release
watcher only announces stable releases: ask for such a replay by hand.

Every run notes what it pulled: the image id, and under `image.repoDigests`
and `tenderdashImageRepoDigests` the registry digests Docker knows the images
by (`dashpay/drive@sha256:…`). A tag that is pushed again later does not
change what a result says was replayed.

The per-commit images that Platform CI builds are **not** usable: they are
dev-profile builds that write SDK test data into the genesis state
(`SDK_TEST_DATA=true`), so their state never matches a real network. A true
per-commit nightly needs Platform CI to publish a release-profile Drive image
without test data. Once it exists, add its repository to `IMAGE_REPOSITORIES`
and pass the image as `image`.

## Releases: replayed without being asked

`release_watch.py` (started by `platform-sync-release-watch.path` when GitHub's
release webhook arrives, and by `platform-sync-release-watch.timer` every two
minutes) replays every **dev and rc release** of `dashpay/platform` on both
networks:

1. A new tag `vX.Y.Z-dev.N` or `vX.Y.Z-rc.N` appears in the releases feed. It
   says so in Slack; everything later about that release goes in the same
   thread.
2. It waits for CI: the `Release Drive image` jobs of the `Release Platform`
   run for that tag must all have succeeded, and `dashpay/drive:X.Y.Z-…` must
   be on Docker Hub for amd64. The rest of that workflow (NPM, SDKs, dashmate
   packages) takes hours longer and is not waited for.
3. It writes one request per network, naming that Drive image and the
   Tenderdash image dashmate ships at the same tag
   (`release-<version>-<network>`). A network that is replaying, or on hold,
   gets its request when it is free.
4. It posts each network's result when the daemon has written it.

A result file is found by the request's id, and ids repeat: a release that is
followed a second time gets the id it had the first time, and results are kept
for a week. So a result is taken only if it is that request's answer: it names
the id and the network, it was asked for the same Drive and Tenderdash images,
and it did not end before the request was made. A file that is not is left
where it is and the journal says why; if nothing else arrives within 26 hours
the thread says that no result arrived. A replay that was asked for by hand
and handed over with `add --request` may have ended already, so only its
image is compared.

What it does not do:

- **Stable releases** (`v5.1.0`, `v5.1.1`) are announced in Slack (`announce_pattern`)
  without starting a replay: change `tag_pattern` to replay them too.
- **Nothing published before its first run** is replayed. To follow one that
  is already out: `release_watch.py add --tag v5.1.0-rc.1`.
- A release that is still waiting when a newer one of the same `X.Y` line is
  published is dropped in favour of the newer one. A replay that has started
  is never interrupted; the next release waits for it.
- If CI ends without the image, it says so once and keeps looking for 72
  hours, so a rerun that publishes the image still starts the replay.

### Tenderdash releases

The same watcher follows `dashpay/tenderdash` (`release_watch.tenderdash` in the
configuration; `"repository": null` switches it off). **Every** release is
replayed there, `vX.Y.Z` as well as `-dev.N` and `-rc.N`: a stable Tenderdash
is not known to be the build of an earlier rc.

1. A new tag appears in that repository's releases feed. It says so in Slack,
   in a thread of its own.
2. It waits until `dashpay/tenderdash:X.Y.Z…` is on Docker Hub for amd64 (the
   repository's `Docker` workflow pushes it about half an hour after the
   release). CI is not read.
3. It writes one request per network (`tenderdash-<version>-<network>`): that
   Tenderdash image with **the Drive of the last replay that passed on that
   network** (`lastPassed.image.ref` in the network's status), so that whatever
   fails is Tenderdash's. A network where nothing has passed yet gets no
   request, and neither does one whose last replay failed (a new run would
   delete the data that one left to be looked at); the thread says so, and
   the request can be made by hand.
4. Results, waiting for a busy network, the 72 hours and the rule about a newer
   release of the same `X.Y` line are as for Platform.

**Neither repository's release cuts the other's short, and the new pair is
replayed in the end.** A replay that was asked for always runs to its end.

- *Platform first, Tenderdash shortly after:* the Tenderdash release waits
  while a Platform release is on its way (waiting for its image, or for a free
  network), even if its own image is there first. Platform is replayed as it
  ships; the Tenderdash release then runs with that release's Drive, because
  that is now the last replay that passed. A Platform release whose CI ended
  without the image is not waited for.
- *Tenderdash first, Platform while its replay runs:* the Tenderdash replay
  finishes with the Drive it started with, Platform is replayed as it ships,
  and when that has passed on a network the Tenderdash release is replayed
  there **once more** with the new Drive
  (`tenderdash-<version>-with-<drive version>-<network>`, announced in the
  Tenderdash release's thread). Only a Tenderdash replay that had not ended
  when the Platform release was published gets this second run; one that was
  over before does not, and a Platform release that failed starts none.

What such a replay shows: the new Tenderdash syncs the real chain from genesis
from peers that run the released one (testnet: public peers; mainnet: the
observer), and Drive computes the same state under it. The stacks do not vote,
so it says nothing about the new version as a validator.

No webhook wakes the watcher for Tenderdash: its feed is read together with
Platform's (on a Platform wake and every fifteen minutes), and the image takes
longer than that to build. To follow a release that is already out:
`release_watch.py add --line tenderdash --tag v2.1.0-dev.1`.

### How it hears of a release

How it hears of a Platform release: the host has no public address, so a GitHub webhook
cannot reach it directly. The repository's `release` webhook goes to the status
console, which is public, and a listener on this host is told that something
happened (the wake hook `platform-release`; `deploy/WAKE-HOOKS.md` in
`dashpay/status`). The listener creates `/run/infraclaw-wake/platform-release/wake`,
on which the `.path` unit starts a pass. A wake carries nothing, so the pass
reads `releases.atom` itself; if the tag is not in the feed yet it reads once
more twenty seconds later. Without a wake the feed is read every fifteen
minutes (`feed_seconds`), which is what is left of the polling: until 2026-11-26
it was read every two minutes. The two-minute timer stays, for releases that are
under way; a pass with none of those and a fresh feed asks nobody anything. If
the listener is not installed, nothing breaks: releases are noticed up to
fifteen minutes late.

The image comes from Docker Hub's API, and the state of CI from the GitHub API without a token
(two calls every five to ten minutes while a release waits, none otherwise). If GitHub
does not answer for 45 minutes while the image is already on Docker Hub, the
replay starts anyway and the message says that CI could not be read.

It runs as root but only writes its state (`state/release-watch.json`) and
request files, which pass the same checks as anybody's. The release title
and notes are never read. Slack goes through an MCP server with a
`post_message` tool; set it in `/etc/platform-sync/config.json`, and until
then the watcher only logs:

```json
{"release_watch": {"notify": {"mcp_url": "http://127.0.0.1:8787/mcp",
                              "bearer_file": "/etc/…/mcp-bearer", "channel": "C…"}}}
```

A message Slack did not take is sent on a later pass; it never holds up a
replay.

## Pass and fail

A run **passes** when Tenderdash reports it is no longer catching up, its
height is within 2 blocks of the reference, and it then follows 3 more blocks.
Tenderdash refuses a block whose AppHash differs from what Drive computed, so
reaching the tip from genesis means every block's state matched.

- Reference for testnet: the highest Platform height on the status console's
  public API. Reference for mainnet: the local mainnet observer's Tenderdash,
  and there one block's hash and AppHash are compared as well.

A run **fails** on: an AppHash mismatch or consensus failure in the logs, a
container that is gone, out of memory or restarted 5 times, no new block for
30 minutes, 20 hours without reaching the tip, or running out of its disk or
memory allowance.
On failure Drive and Tenderdash are stopped and **their data is left in
place** until the next run starts or the host reboots; the last 3,000 log
lines of each are saved under `runs/<network>/<id>/`.

The `reason` of a result is published (status file, Slack, status
console), so it never carries a container's log lines or `docker compose`
output. The log line or error behind it is in
`runs/<network>/<id>/detail.txt` and in the daemon's journal, both readable
by root only. The one exception is an image that cannot be pulled: that is
reported with Docker's own error message.

Things the daemon does not give up on: a result file it could not write is
written again on every tick until it succeeds, services that did not stop
are stopped again before any new request is taken, and a request the daemon
had claimed when it died gets a `failed` result when it comes back.

## Disk and memory

Everything the sync keeps on disk lives in `/srv/platform-sync`, a fixed
120 GiB ext4 image (`/srv/platform-sync.img`, mounted through `/etc/fstab`).
It cannot grow into the root disk, and the daemons refuse to run if it is not
mounted.

| What | Where | Size (2026-11) | Grows |
|---|---|---|---|
| mainnet Core, full with txindex | disk | about 50 GB | about 0.5 GB a month |
| testnet Core | disk | about 5 GB | slowly |
| dashmate, logs of failed runs | disk | about 1 GB | bounded |
| testnet Platform state (Tenderdash + Drive) | memory, 16 GiB at most | about 5 GB | with the chain; rewritten each run |
| mainnet Platform state | memory, 8 GiB at most | about 2.5 GB | with the chain; rewritten each run |

**The Platform state is held in memory**, in one tmpfs per network
(`/srv/platform-sync/ram/<network>`, sized in `/etc/fstab`). A replay syncs to
disk several times for every block, and this host's NVMe takes 8 to 30 ms for
each: on disk the replay ran at 12 blocks a second, in memory at 58. The state
is rebuilt by every run, so nothing of value is at risk. What it costs:

- A reboot empties it. The daemon notices the node restarting from block 1,
  stops it, and the next run rebuilds it.
- The memory is charged to the Drive and Tenderdash containers, which is why
  their limits are 20 GiB each.
- When a chain outgrows its tmpfs the run fails and says so; raise `size=` in
  `/etc/fstab` and `mount -o remount`.

A run needs 15 GiB of disk free to start and is stopped below 5 GiB. Outside
these filesystems the sync leaves only Docker images (a few hundred MB each;
the daemon removes the ones it pulled once no container uses them, after a
replay and after a request that ended before one started) and container logs
(capped at 200 MB per container). The price of the second: when the Drive
image arrives and the Tenderdash pull then fails, the Drive image is removed,
and asking again downloads it again.

To grow the disk image: `truncate -s <new>G /srv/platform-sync.img`,
`losetup -c` on its loop device, `resize2fs` the device. Online, no restart.

## Network data

The host is on a satellite link, so the stacks are set up to move as
little as possible, and every run records what it moved (`bytes` in the
result and in `following`):

| Field | What it counts |
|---|---|
| `internetRx`, `internetTx` | Everything the stack exchanged with the internet, Core and Platform together, counted by the kernel. This is the figure to trust |
| `image` | Compressed size of the Drive image, if this run downloaded it |
| `platformRx`, `platformTx` | Tenderdash p2p message sizes from its metrics. Smaller than the wire traffic (see below), and on mainnet they are traffic with the local observer |
| `coreRx`, `coreTx` | Core p2p from `getnettotals`. On mainnet this is traffic with the local observer |

The internet figure comes from two counting rules per network that the
daemon keeps in Docker's `DOCKER-USER` chain (comment
`platform-sync-<network>-in` / `-out`, no target): bytes forwarded between
the stack's subnet and anything outside `172.16.0.0/12`. Tenderdash's own
byte metrics are not used for it. They count message sizes: on 2026-11-21
a node following the tip moved 3 times (up) and 15 times (down) what the
metrics said, measured per TCP socket (the likely reason is the encrypted
connection's fixed 1 kB frames; not confirmed). They also book each
received message a second time as "sent" under an empty `peer_id`.

- **mainnet**: both chains come from the mainnet observer that already runs
  on this host, and from nowhere else. Core is started with `-connect=`, and
  Tenderdash has the observer as its persistent peer. Tenderdash 2.0.0-dev.3
  still dials the other peers it learns about, `allowlist-only` or not, so
  `platform-sync-firewall.service` adds one rule to Docker's `DOCKER-USER`
  chain: nothing from the mainnet stack's subnet is forwarded outside Docker's
  private range. A mainnet replay uses no internet data beyond the image, and
  none starts without that rule (next section).
- **testnet**: there is no local source, so the blocks come from the public
  network. Two costs:
  - **A replay**: 1.6 GB of block messages at height 719,000 (first run,
    2026-11-20), growing with the chain. That run predates the internet
    counters; its wire total was below 2.9 GB. `internetRx` of the next
    run is the exact figure.
  - **Following the tip between runs** costs more over a month than the
    replays do, and it grows with the number of Tenderdash peers. With
    dashmate's default of 30 outgoing peers the stack moved about 3.0 GB
    up and 1.0 GB down a day, a third of the upload being answers to
    peer-exchange requests. `install.sh` therefore sets
    `maxOutgoingConnections` to 4 (`maxConnections` 8): measured right
    after, 0.32 GB up and 0.19 GB down a day for the whole stack, Core
    included (five-minute samples on 2026-11-21, a quiet hour on testnet).
    Whether four peers slow a replay down has not been measured yet; the
    first one ran at 85 blocks a second with 30.

## What the stacks can reach

Drive and Tenderdash run images that a request names, so what the two stacks
can reach is limited at the network level, with REJECT rules in Docker's
`DOCKER-USER` chain:

| Stack | Subnet | Forwarded traffic that is rejected |
|---|---|---|
| mainnet | `172.30.25.0/24` | everything outside `172.16.0.0/12`, Docker's private range |
| testnet | `172.30.24.0/24` | TCP, UDP and ICMP to `10.0.0.0/8`, `100.64.0.0/10` (the tailnet), `169.254.0.0/16`, `192.168.0.0/16` (the LAN), except to port 53 |

Testnet keeps the internet, which it syncs from, and `172.16.0.0/12`.

**Port 53 is left open on purpose.** Docker's resolver in a container sends a
lookup on to the host's upstream server from the container's own network,
unless that server is a loopback address of the host. On a host behind a
router that server is on the LAN, which is fenced: with one reject for
everything, the testnet stack could not look up a single name from the moment
the rules went in. So a testnet container can still reach port 53 on a host of
those ranges, and nothing else there. The exception is made inside each rule
(three per range, none of which matches DNS) and not as an accept in front of
a reject, because the daemon inserts a missing rule at the top of the chain
and an accept would then stand below it.

`platform-sync-firewall.service` adds the rules when Docker starts. A firewall
reload empties the chain, and a boot at which that unit fails leaves it
without them, so each daemon looks for its stack's rules every 30 seconds and
puts back what is missing (`isolation_rules` in `platform_sync.py`; the
journal says when). **No replay starts unless its stack's rules are in
place**: if they cannot be put back the request fails and says so. Because
the daemons put them back, stopping the unit does not lift the fence while
they run.

**What these rules do not cover: the host itself.** `DOCKER-USER` sees
forwarded packets only. A packet from a container to one of the host's own
addresses is not forwarded but delivered to the host, so no rule above
applies to it, on either network. A container of either stack can open a
connection to whatever listens on the host on an address other than loopback:
on the gateway of its own network (`172.30.24.1`, `172.30.25.1`), on the
host's LAN address, on its tailnet address. The mainnet stack needs two such
services, the observer's Core P2P and Tenderdash P2P (`172.30.25.1:9999` and
`:26656`); by the files in this directory neither stack needs any other. The
host's firewall for the CI runners' bridges does not cover these two networks.

What would close it: rules in the host's input path that reject new
connections arriving from `172.30.24.0/24` and `172.30.25.0/24`, except TCP
9999 and 26656 to `172.30.25.1` from the mainnet subnet. They are not in this
directory, because they could not be tried from here: which services listen
on the host, and whether anything on it is reached from those two bridges
that these files do not show, has to be read on the host first. The table
that already does this for the CI bridges is the natural place.

Also left as it is: traffic inside `172.16.0.0/12`. Other Docker networks on
the host are in that range, and what separates a stack from them is Docker's
own isolation between bridge networks, not these rules.

**After the testnet rules go on a host, check that the stack still resolves
names**: `sudo /srv/platform-sync/bin/pscompose testnet exec core getent hosts github.com`.
The rules were written for a resolver that is asked on port 53; this was not
tried on a host. A rule added to the chain by hand does not help if it does
not: the daemon inserts a missing reject at the top, above it. A change has to
be made in the unit and in `isolation_rules` both.

## Operating it

```sh
# where things are
sudo python3 /opt/platform-sync/platform_sync.py status --network testnet
journalctl -u platform-sync@testnet -f
sudo /srv/platform-sync/bin/pscompose testnet ps          # docker compose for one stack
sudo /srv/platform-sync/bin/pscompose testnet logs --tail 100 drive_tenderdash

# ask for a replay by hand
sudo python3 /opt/platform-sync/platform_sync.py request --network testnet --image dashpay/drive:5.1.0-dev.2 --force

# the nightly: when it runs next, ask now instead of at 00:30, switch it off
systemctl list-timers platform-sync-nightly.timer
sudo systemctl start platform-sync-nightly.service
sudo systemctl disable --now platform-sync-nightly.timer

# keep the next run from wiping a failed node while somebody looks at it
sudo python3 /opt/platform-sync/platform_sync.py hold --network testnet "Ivan is reading the stores"
sudo python3 /opt/platform-sync/platform_sync.py release --network testnet

# the release watcher: what it follows, what it would do now, its log
sudo python3 /opt/platform-sync/release_watch.py status
sudo python3 /opt/platform-sync/release_watch.py tick --dry-run
journalctl -u platform-sync-release-watch -n 50
sudo systemctl disable --now platform-sync-release-watch.timer   # switch it off
```

A request may name `dashpay/drive:<tag>` or `dashpay/drive@sha256:…` as the
Drive image and `dashpay/tenderdash:<tag>` or `dashpay/tenderdash@sha256:…`
as the Tenderdash image, both on Docker Hub. Everything else is refused: the
repositories are listed to the letter in `IMAGE_REPOSITORIES`
(`platform_sync.py`), and an image from anywhere else needs its repository
added there first.

Settings are the `DEFAULTS` at the top of `platform_sync.py`; put overrides
in `/etc/platform-sync/config.json` (same shape) and restart the daemon.

### Moving to a newer dashmate

The configuration templates come from the dashmate tarball, and the daemons
only take the Tenderdash *image* from the release being tested. When a
release changes the templates, install its tarball: rerun `install.sh` with
`DASHMATE_URL` and `DASHMATE_SHA256` set. The sum is the `sha256:` GitHub
shows beside the asset on the release page; the installer unpacks nothing
that does not have it, and refuses a URL other than its own pinned one
without a sum. It keeps the dashmate home, re-renders both configurations
and rewrites `state/<network>.env`. Nothing restarts until the next run.

Run without `DASHMATE_URL`, `install.sh` installs the tarball it pins. On a
host that was moved to another one, look at `/srv/platform-sync/dl/url` first
and pass that URL, or the installer puts its own back.

## Who may ask for a replay

Root on the host, and nobody else. A request is a file `<id>.json` in
`/srv/platform-sync/spool/requests`, and three things write one:

| Who | When | Request id |
|---|---|---|
| The release watcher (`release_watch.py`) | a new dev or rc release of Platform, any release of Tenderdash | `release-<version>-<network>`, `tenderdash-<version>-<network>` |
| The nightly timer (`platform-sync-nightly.timer`) | 00:30 UTC | `nightly-<time>-<network>` |
| Root's command line (`platform_sync.py request`) | when somebody asks | `manual-<time>-<network>` |

The spool is root's alone (owner root, mode 0700). It is a tmpfs of 1 MiB and
64 files, so it cannot fill a disk; a reboot empties it, and a request waiting
at that moment is lost.

Root is not taken at its word either. `platform_sync.py` reads a request with
`O_NOFOLLOW`, takes only a small regular JSON file written by the user it runs
as, and checks the network and the image references against a fixed list
before Docker sees them (`test_platform_sync.py`). The worst a request can do
is start a replay of an image from `dashpay/drive` with one from
`dashpay/tenderdash`. Those two containers run with `no-new-privileges`
(`compose.override.yml`); their capabilities are Docker's defaults, because
dashmate's compose files are not in this repository and what the services
need could not be shown from here. Whoever writes a request creates the
temporary file exclusively under a random name and never follows a link
there.

Until 2026-12-26 a GitHub Actions runner in a container on this host could
write requests too, for a scheduled workflow in this repository. It was
registered on a public repository, where a workflow in anybody's pull request
can name a self-hosted runner, and all it did for the sync was start it at
00:30. The timer does that without the door. The workflow never ran.

### Moving a host that still has the runner

A host built before 2026-12-26 has the container `platform-sync-runner`, its
compose project in `/opt/platform-sync-runner`, its registration under
`/srv/platform-sync/runner` (a 3 GiB filesystem of its own) and a request
spool owned by the runner's uid 1001. Take the runner away first, then install
this directory's code:

```sh
# 1. stop and remove the container, then its compose project
sudo docker compose -f /opt/platform-sync-runner/compose.yaml down   # or: sudo docker rm -f platform-sync-runner
sudo rm -rf /opt/platform-sync-runner

# 2. its registration and work directories, and the filesystem they are on
sudo rm -rf /srv/platform-sync/runner/registration /srv/platform-sync/runner/work
sudo umount /srv/platform-sync/runner
sudo sed -i '\|^/srv/platform-sync-runner.img |d' /etc/fstab
sudo systemctl daemon-reload
sudo rm /srv/platform-sync-runner.img
sudo rmdir /srv/platform-sync/runner

# 3. the client the workflow was to run in it
sudo rm -f /opt/platform-sync/request.py

# 4. the spool back to root. install.sh does both of these.
sudo chown root:root /srv/platform-sync/spool/requests
sudo chmod 700 /srv/platform-sync/spool/requests
#    and in /etc/fstab, on the line of /srv/platform-sync/spool/requests:
#    uid=1001,gid=0,mode=0730  becomes  uid=0,gid=0,mode=0700
```

5. In the repository's settings (*Settings → Actions → Runners*), remove the
   runner `<hostname>-platform-sync` (label `platform-sync`). Stopping the
   container only leaves it listed as offline; removing it there is what ends
   its registration.
6. The testnet rules are new on such a host. After step 7, check that the
   testnet stack still resolves names ("What the stacks can reach").
7. Install the code (`install.sh`, or copy the Python files, the units and
   `compose.override.yml` by hand), then
   `sudo systemctl enable --now platform-sync-nightly.timer` and
   `sudo systemctl restart platform-sync-firewall platform-sync@testnet platform-sync@mainnet`:
   units that were running keep the code they started with. Restarting a
   daemon does not stop a replay; it fails a request that was claimed but not
   yet started.
8. Look: `sudo iptables -S DOCKER-USER` has the thirteen REJECT rules (one
   for mainnet, three for each of testnet's four ranges),
   `systemctl list-timers platform-sync-nightly.timer` names the next 00:30
   UTC, and `sudo python3 /opt/platform-sync/platform_sync.py resolve --network testnet`
   prints what `auto` comes to.

A daemon of this code drops a request file that root did not write, so a
runner that is still there can no longer ask for anything once the daemons
are restarted. While it owns the spool it can still delete the requests root
files there, so re-own the spool all the same.

## Limits worth knowing

- One host. If it is down, the night is missed and the status goes stale.
- The mainnet stack depends on the local mainnet observer for both chains. If
  the observer is reset, its Tenderdash node id changes and
  `platform.drive.tenderdash.p2p.persistentPeers` must be set again.
- Testnet has no independent AppHash comparison at the tip; mainnet has.

## Files

| File | What |
|---|---|
| `platform_sync.py` | The daemon and its command line |
| `release_watch.py` | Asks for a replay of every new dev and rc release, and reports it |
| `systemd/platform-sync-release-watch.{service,path,timer}` | Runs it on a wake from GitHub's release webhook, and every two minutes |
| `systemd/platform-sync-nightly.{service,timer}` | Asks for a replay of the newest release on both networks at 00:30 UTC |
| `compose.override.yml` | Data location, ports, log and resource caps |
| `pscompose` | `docker compose` for one stack, for people |
| `systemd/platform-sync@.service` | One daemon per network |
| `systemd/platform-sync-firewall.service` | Keeps the mainnet stack off the internet and the testnet stack off the networks around the host |
| `install.sh` | Builds the host side from nothing |
| `test_platform_sync.py`, `test_release_watch.py` | `python3 -m unittest platform-sync/test_platform_sync.py platform-sync/test_release_watch.py` |
