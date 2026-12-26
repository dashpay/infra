#!/usr/bin/env python3
"""Controller for Platform backup and restore on a console devnet.

Written for the devnet disaster-recovery exercise (dashpay/infra #27); see ../README.md.
Runs on a machine that holds AWS credentials for the devnet's account and a copy of the
console's host-key pins ($DRILL_HOME/known_hosts). Reaches nodes with EC2 Instance Connect
(a throwaway key, pushed per connection) and runs dr-node.sh there as root.

  drill.py hosts
  drill.py node <targets> <dr-node.sh args...>      run dr-node.sh on targets in parallel
  drill.py sh <targets> '<shell>'                   run a root shell command on targets
  drill.py pull <targets> <label>                   fetch /var/tmp/dr/<label>.tar.gz and manifest; they are removed on the node, also when the fetch fails
  drill.py push <targets> <label>                   copy archives and their manifests back to /var/tmp/dr/ on the nodes
  drill.py watch <seconds> [interval]               one summary line per poll of the validators
  drill.py wait-synced <targets> <seconds> [interval]   poll until every target's Core reports masternode sync complete; exit 1 when the time runs out
  drill.py revive <node>                            revive a PoSe-banned validator with one ProUpServTx
  drill.py state <name>                             save a fleet snapshot (info + blocks) as state/<name>.json and print a summary

<targets>: all | validators | wallet | a comma list of node names (validators-003,validators-007)
Environment: DRILL_NET (the devnet, for example devnet-drill), DRILL_HOME (default ~/dr),
AWS credentials and profile as boto3 finds them, AWS_REGION (default us-west-2).

`node <targets> wreck` and `node <targets> restore ...` wipe Platform data. They must end with
--yes <network>, the name in DRILL_NET typed out, and DRILL_NET must start with devnet-.
Labels, node names and state names may hold only A-Z a-z 0-9 . _ -
"""
import concurrent.futures as cf
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time

import boto3

NET = os.environ.get("DRILL_NET") or sys.exit("set DRILL_NET to the devnet's name, for example devnet-drill")
HOME = os.path.expanduser(os.environ.get("DRILL_HOME", "~/dr"))
REGION = os.environ.get("AWS_REGION", "us-west-2")
session = boto3.Session(region_name=REGION)
ACCOUNT = session.client("sts").get_caller_identity()["Account"]
ec2 = session.client("ec2")
KNOWN_HOSTS = os.path.join(HOME, "known_hosts")
NODE_SCRIPT = os.path.join(HOME, "tools", "dr-node.sh")
ARCHIVES = os.path.join(HOME, "archives")


def safe(what, value):
    """Labels and names end up in root shell commands on the nodes and in local paths. A node name
    is an EC2 tag, which anyone with ec2:CreateTags can set."""
    if not re.fullmatch(r"[A-Za-z0-9._-]+", value):
        sys.exit("%s %r: only A-Z a-z 0-9 . _ - are allowed" % (what, value))
    return value


def confirm(args):
    """wreck and restore wipe Platform data: only on a devnet, and only when the command line names it."""
    if not args or args[0] not in ("wreck", "restore"):
        return
    if not NET.startswith("devnet-"):
        sys.exit("refusing %s: DRILL_NET is %s, and its name does not start with devnet-" % (args[0], NET))
    if args[-2:] != ["--yes", NET]:
        sys.exit("%s wipes Platform data on %s: end the command with --yes %s" % (args[0], NET, NET))


def hosts():
    out = []
    pages = ec2.get_paginator("describe_instances").paginate(Filters=[
        {"Name": "tag:dashnet:network", "Values": [NET]}, {"Name": "instance-state-name", "Values": ["running"]}])
    for page in pages:
        for r in page["Reservations"]:
            for i in r["Instances"]:
                t = {x["Key"]: x["Value"] for x in i.get("Tags", [])}
                name = safe("node name of %s" % i["InstanceId"], t.get("dashnet:node") or t["Name"].replace(NET + "-", ""))
                out.append({"name": name, "id": i["InstanceId"],
                            "ip": i.get("PublicIpAddress"), "role": t.get("dashnet:role"), "az": i["Placement"]["AvailabilityZone"]})
    if len({h["name"] for h in out}) != len(out):
        # Results and archive files are kept by node name: two nodes of one name would overwrite each other.
        sys.exit("two running instances of %s carry the same node name" % NET)
    return sorted(out, key=lambda h: h["name"])


def select(spec, all_hosts):
    if spec == "all":
        chosen = all_hosts
    elif spec == "validators":
        chosen = [h for h in all_hosts if h["name"].startswith("validators-")]
    elif spec == "wallet":
        chosen = [h for h in all_hosts if h["name"].startswith("wallet-")]
    else:
        names = spec.split(",")
        chosen = [h for h in all_hosts if h["name"] in names]
        if len(chosen) != len(names):
            sys.exit("unknown target in %s" % spec)
    if not chosen:
        # A step that ran on no node is not a step that worked: the calling script must stop.
        sys.exit("no running node of %s matches %s" % (NET, spec))
    return chosen


class Key:
    def __init__(self):
        self.dir = tempfile.mkdtemp(prefix="dr-key-")
        self.path = os.path.join(self.dir, "k")
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "dr", "-f", self.path], check=True)
        self.pub = open(self.path + ".pub").read()
        self.eic = session.client("ec2-instance-connect")

    def opts(self, h):
        self.eic.send_ssh_public_key(InstanceId=h["id"], InstanceOSUser="ubuntu", SSHPublicKey=self.pub)
        return ["-i", self.path, "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "UserKnownHostsFile=" + KNOWN_HOSTS, "-o", "HostKeyAlias=%s.%s.%s.dashnet" % (h["id"], REGION, ACCOUNT),
                "-o", "ConnectTimeout=20", "-o", "ServerAliveInterval=15", "-o", "LogLevel=ERROR"]

    def close(self):
        subprocess.run(["rm", "-rf", self.dir])


def ssh(key, h, command, stdin=None, timeout=900):
    r = subprocess.run(["ssh"] + key.opts(h) + ["ubuntu@" + h["ip"], command], input=stdin, capture_output=True, timeout=timeout)
    return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")


def scp(key, h, src, dst, timeout=900):
    r = subprocess.run(["scp", "-q"] + key.opts(h) + [src, dst], capture_output=True, timeout=timeout)
    return r.returncode, "", r.stderr.decode("utf-8", "replace")


def fetch(key, h, remote, local, timeout=900):
    """Copy a root-only file from a node with sudo cat over ssh, so that nothing on the node has to
    be made readable by the login user. The local copy is created mode 600."""
    with open(os.open(local, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as f:
        r = subprocess.run(["ssh"] + key.opts(h) + ["ubuntu@" + h["ip"], "sudo cat " + shlex.quote(remote)],
                           stdout=f, stderr=subprocess.PIPE, timeout=timeout)
    return r.returncode, "", r.stderr.decode("utf-8", "replace")


def sha256(path):
    d = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            d.update(block)
    return d.hexdigest()


def manifest_sha256(path):
    """The archive's checksum as dr-node.sh recorded it when it made the archive, or None."""
    found = [line.split("=", 1)[1] for line in open(path).read().splitlines() if line.startswith("sha256=")]
    return found[-1] if found else None


def fan(targets, fn):
    def one(h):
        # An exception on one node (a timeout, say) is that node's result: the others' lines still print.
        try:
            return fn(h)
        except Exception as e:
            return 1, "", "%s: %s" % (type(e).__name__, e)

    with cf.ThreadPoolExecutor(max_workers=16) as pool:
        return dict(zip([h["name"] for h in targets], pool.map(one, targets)))


def node(key, targets, args, timeout=900):
    script = open(NODE_SCRIPT, "rb").read()
    quoted = " ".join("'%s'" % a.replace("'", "'\\''") for a in args)
    return fan(targets, lambda h: ssh(key, h, "sudo bash -s -- " + quoted, stdin=script, timeout=timeout))


def show(results):
    bad = 0
    for name, (rc, out, err) in results.items():
        tag = "" if rc == 0 else "  [rc %d]" % rc
        bad += rc != 0
        for line in (out.strip().splitlines() or [""]):
            print("%-15s %s%s" % (name, line, tag))
        if rc != 0 and err.strip():
            print("%-15s STDERR %s" % (name, err.strip()[-600:]))
    return bad


def kv(text):
    d = {}
    for line in text.splitlines():
        if line.startswith("c_"):
            parts = line.split(" ")
            head, val = parts[0].split("=", 1)
            d[head] = val
            for p in parts[1:]:
                if "=" in p:
                    k, v = p.split("=", 1)
                    d[head + "_" + k] = v
        elif line.startswith("du_"):
            for p in line.split(" "):
                if "=" in p:
                    k, v = p.split("=", 1)
                    d[k] = v
        elif "=" in line:
            k, v = line.split("=", 1)
            d[k] = v
    return d


def state(key, all_hosts, name):
    safe("state name", name)
    vals = select("validators", all_hosts)
    infos = {n: kv(out) for n, (rc, out, err) in node(key, vals, ["info"]).items()}
    heights = sorted(int(i["td_height"]) for i in infos.values() if i.get("td_height", "").isdigit())
    blocks = {}
    if heights:
        low = heights[0]
        for h in sorted({1, max(1, low - 1), low}):
            res = node(key, vals, ["block", str(h)])
            blocks[str(h)] = {n: out.split() for n, (rc, out, err) in res.items()}
    snap = {"name": name, "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "info": infos, "blocks": blocks}
    os.makedirs(os.path.join(HOME, "state"), exist_ok=True)
    json.dump(snap, open(os.path.join(HOME, "state", name + ".json"), "w"), indent=1)
    print("state %s at %s" % (name, snap["at"]))
    for n, i in infos.items():
        print("%-15s td=%s catching_up=%s peers=%s q=%s app=%s core=%s cl=%s mn=%s  td:%s/%s drive:%s/%s core:%s/%s" % (
            n, i.get("td_height", "-"), i.get("td_catching_up", "-"), i.get("td_peers", "-"), i.get("td_quorum", "-")[:8], i.get("td_app_hash", "-")[:12],
            i.get("core_height", "-"), i.get("core_chainlock", "-"), i.get("mn_state", "-"),
            i.get("c_drive_tenderdash", "-"), i.get("c_drive_tenderdash_restarts", "-"), i.get("c_drive_abci", "-"), i.get("c_drive_abci_restarts", "-"),
            i.get("c_core", "-"), i.get("c_core_restarts", "-")))
    for h, per in blocks.items():
        distinct = {tuple(v[1:]) for v in per.values()}
        print("height %s: %d distinct (block hash, app hash) across %d nodes: %s" % (h, len(distinct), len(per), sorted(x[0][:16] + "/" + x[1][:16] for x in distinct if len(x) == 2)))
    return snap


def watch(key, all_hosts, seconds, interval):
    """One line per poll: enough to time recovery and to see a stall or a restart loop."""
    vals = select("validators", all_hosts)
    end = time.time() + seconds
    while True:
        t0 = time.time()
        infos = [kv(out) for rc, out, err in node(key, vals, ["info"]).values()]
        td = sorted(int(i["td_height"]) for i in infos if i.get("td_height", "").isdigit())
        core = sorted(int(i["core_height"]) for i in infos if i.get("core_height", "").isdigit())
        cl = sorted(int(i["core_chainlock"]) for i in infos if i.get("core_chainlock", "").isdigit())
        tip_hashes = {i.get("td_app_hash") for i in infos if i.get("td_height") == str(td[-1])} if td else set()
        print("%s td=%s reporting=%d/%d at_tip=%d catching_up=%d app_hashes_at_tip=%d quorum=%s peers_min=%s | containers td %s drive %s | restarts td=%d drive=%d | core=%s chainlock=%s ready=%d synced=%d core_peers_min=%s" % (
            time.strftime("%H:%M:%S", time.gmtime()), "%d..%d" % (td[0], td[-1]) if td else "-", len(td), len(vals),
            sum(1 for h in td if h == td[-1]) if td else 0, sum(1 for i in infos if i.get("td_catching_up") == "True"), len(tip_hashes),
            ",".join(sorted({i.get("td_quorum", "-")[:8] for i in infos})), min([int(i["td_peers"]) for i in infos if i.get("td_peers", "").isdigit()] or [-1]),
            ",".join("%s:%d" % (k, v) for k, v in sorted(count(i.get("c_drive_tenderdash") for i in infos).items())),
            ",".join("%s:%d" % (k, v) for k, v in sorted(count(i.get("c_drive_abci") for i in infos).items())),
            sum(int(i.get("c_drive_tenderdash_restarts", 0) or 0) for i in infos), sum(int(i.get("c_drive_abci_restarts", 0) or 0) for i in infos),
            "%d..%d" % (core[0], core[-1]) if core else "-", "%d..%d" % (cl[0], cl[-1]) if cl else "-", sum(1 for i in infos if i.get("mn_state") == "READY"), sum(1 for i in infos if i.get("core_synced") == "true"),
            min([int(i["core_peers"]) for i in infos if i.get("core_peers", "").isdigit()] or [-1])), flush=True)
        if time.time() >= end:
            return
        time.sleep(max(0, interval - (time.time() - t0)))


def wait_synced(key, targets, seconds, interval):
    """Poll until the Core of every target reports masternode sync complete (rule 6 in the README).
    The count to reach is the number of targets found, not a fixed fleet size. False when the time
    runs out: the caller must then leave the miner and Platform stopped."""
    end = time.time() + seconds
    while True:
        t0 = time.time()
        infos = {n: kv(out) for n, (rc, out, err) in node(key, targets, ["info"]).items()}
        behind = sorted(n for n, i in infos.items() if i.get("core_synced") != "true")
        print("%s core synced=%d/%d ready=%d core_peers_min=%s" % (
            time.strftime("%H:%M:%S", time.gmtime()), len(targets) - len(behind), len(targets), sum(1 for i in infos.values() if i.get("mn_state") == "READY"),
            min([int(i["core_peers"]) for i in infos.values() if i.get("core_peers", "").isdigit()] or [-1])), flush=True)
        if not behind:
            return True
        if time.time() >= end:
            print("masternode sync is not complete after %d s on: %s" % (seconds, " ".join(behind)), file=sys.stderr)
            return False
        time.sleep(max(0, interval - (time.time() - t0)))


def revive(key, all_hosts, name):
    """Revive a PoSe-banned validator: one ProUpServTx from the devnet wallet, as the console does it
    during creation. The operator key goes from the node to the wallet node's dash-cli -stdin; it is
    never printed, logged or put on a command line."""
    h = select(name, all_hosts)[0]
    w = select("wallet", all_hosts)[0]
    core = "docker exec -i $(docker ps --format '{{.Names}}' | grep -- '-core$' | head -1) dash-cli -conf=/etc/dash/dash.conf"
    rc, out, err = ssh(key, w, "sudo bash -s", stdin=("%s protx list registered true < /dev/null" % core).encode())
    mn = [m for m in json.loads(out) if str(m["state"].get("service", "")).startswith(h["ip"] + ":")][0]
    st = mn["state"]
    print("%s proTx %s penalty %s banHeight %s" % (name, mn["proTxHash"][:16], st["PoSePenalty"], st["PoSeBanHeight"]))
    if st["PoSeBanHeight"] <= 0:
        return print("not banned; nothing sent")
    rc, out, err = ssh(key, w, "sudo bash -s", stdin=("%s -rpcwallet=dashnet listlockunspent < /dev/null; echo ===; %s -rpcwallet=dashnet listunspent 1 9999999 '[]' true '{\"minimumAmount\":1,\"maximumAmount\":900,\"maximumCount\":40}' < /dev/null" % (core, core)).encode())
    locked, unspent = [json.loads(x) for x in out.split("===")]
    locked = {(u["txid"], u["vout"]) for u in locked}
    fee = [u for u in unspent if u["amount"] >= 1 and (u["txid"], u["vout"]) not in locked and u.get("address")][0]["address"]
    rc, secret, err = ssh(key, h, "sudo python3 -c 'import json;print(json.load(open(\"/var/lib/dashnet/secrets.json\"))[\"operatorPrivateKey\"])'")
    secret = secret.strip()
    if rc or len(secret) != 64:
        sys.exit("could not read the operator key on %s" % name)
    nl = chr(10)
    body = nl.join([secret, str(st["platformNodeID"]), str(st["platformP2PPort"]), str(st["platformHTTPPort"]), "", fee]) + nl
    script = "%s -rpcwallet=dashnet -stdin protx update_service_evo %s %s <<'DRILL_EOF'%s%sDRILL_EOF%s" % (core, shlex.quote(str(mn["proTxHash"])), shlex.quote(str(st["service"])), nl, body, nl)
    rc, out, err = ssh(key, w, "sudo bash -s", stdin=script.encode())
    print("ProUpServTx %s rc %d %s" % (out.strip(), rc, err.strip()[-300:].replace(secret, "<redacted>")))


def count(items):
    out = {}
    for x in items:
        out[str(x)] = out.get(str(x), 0) + 1
    return out


def quoted(paths):
    return " ".join(shlex.quote(p) for p in paths)


def pull(key, h, label):
    """Fetch one node's archive and manifest into archives/. The archive holds the node's keys, so
    it is removed from the node as soon as the copy here is known to be whole. After a failed pull
    it stays where it is, readable by root only, so that the pull can be run again: a backup taken
    later would be of another moment than the rest of the fleet's."""
    remote = "/var/tmp/dr/" + label
    local = os.path.join(ARCHIVES, "%s.%s" % (label, h["name"]))
    exts = (".tar.gz", ".manifest")

    def copy():
        # Into .part files first, so that a pull that fails cannot damage an archive pulled earlier.
        for ext in exts:
            rc, out, err = fetch(key, h, remote + ext, local + ext + ".part")
            if rc:
                for e in exts:
                    if os.path.exists(local + e + ".part"):
                        os.remove(local + e + ".part")
                return rc, "", "fetching %s%s: %s" % (remote, ext, err.strip()[-300:])
        digest = sha256(local + ".tar.gz.part")
        if digest != manifest_sha256(local + ".manifest.part"):
            return 1, "", "checksum mismatch: %s.tar.gz.part is not the archive its manifest describes" % local
        for ext in exts:
            os.replace(local + ext + ".part", local + ext)
        return 0, "pulled %d bytes sha256 %s" % (os.path.getsize(local + ".tar.gz"), digest[:16]), ""

    rc, out, err = copy()
    if rc:
        return rc, out, err + "; %s.* is still on the node, root-only: pull again" % remote
    gone, _, rm_err = ssh(key, h, "sudo rm -f " + quoted(remote + ext for ext in exts + (".tar.err",)))
    if gone:
        return gone, out, "pulled, but could not remove %s.* on the node: %s" % (remote, rm_err.strip()[-300:])
    return 0, out, ""


def push(key, h, label):
    """Copy one node's archive and manifest to /var/tmp/dr/ on it, root-only. Nothing is sent unless
    the local archive is the one its manifest describes, and the node's copy is checked the same way
    before any restore stops Platform."""
    local = os.path.join(ARCHIVES, "%s.%s" % (label, h["name"]))
    exts = (".tar.gz", ".manifest")
    if not all(os.path.isfile(local + ext) for ext in exts):
        return 1, "", "%s.tar.gz or its .manifest is missing; nothing was sent" % local
    want = manifest_sha256(local + ".manifest")
    if sha256(local + ".tar.gz") != want:
        return 1, "", "checksum mismatch: %s.tar.gz is not the archive its manifest describes; nothing was sent" % local
    staged = ["/tmp/dr-in/%s%s" % (label, ext) for ext in exts]
    final = ["/var/tmp/dr/%s%s" % (label, ext) for ext in exts]

    def copy():
        rc, out, err = ssh(key, h, "sudo install -d -m 700 /var/tmp/dr && install -d -m 700 /tmp/dr-in")
        if rc:
            return rc, out, err
        for ext, dst in zip(exts, staged):
            rc, out, err = scp(key, h, local + ext, "ubuntu@%s:%s" % (h["ip"], dst))
            if rc:
                return rc, out, err
        rc, out, err = ssh(key, h, "sudo mv %s /var/tmp/dr/ && sudo chown root:root %s && sudo chmod 600 %s && sudo sha256sum %s" % (
            quoted(staged), quoted(final), quoted(final), shlex.quote(final[0])))
        if rc:
            return rc, out, err
        if out.split()[:1] != [want]:
            return 1, "", "checksum mismatch on the node after the copy"
        return 0, "pushed sha256 %s" % want[:16], ""

    rc, out, err = 1, "", ""
    try:
        rc, out, err = copy()
    finally:
        if rc:
            # A push that fails leaves nothing of the archive on the node, staged or moved.
            ssh(key, h, "rm -f %s; sudo rm -f %s" % (quoted(staged), quoted(final)))
    return rc, out, err


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    cmd, all_hosts = sys.argv[1], hosts()
    if cmd == "hosts":
        for h in all_hosts:
            print(h["name"], h["id"], h["ip"], h["role"], h["az"])
        return
    key = Key()
    try:
        if cmd == "state":
            state(key, all_hosts, sys.argv[2])
            return
        if cmd == "revive":
            revive(key, all_hosts, sys.argv[2])
            return
        if cmd == "watch":
            watch(key, all_hosts, int(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 30)
            return
        targets = select(sys.argv[2], all_hosts)
        if cmd == "wait-synced":
            sys.exit(0 if wait_synced(key, targets, int(sys.argv[3]), int(sys.argv[4]) if len(sys.argv) > 4 else 5) else 1)
        if cmd == "node":
            confirm(sys.argv[3:])
            sys.exit(1 if show(node(key, targets, sys.argv[3:])) else 0)
        if cmd == "sh":
            sys.exit(1 if show(fan(targets, lambda h: ssh(key, h, "sudo bash -s", stdin=sys.argv[3].encode()))) else 0)
        if cmd in ("pull", "push"):
            label = safe("label", sys.argv[3])
            os.makedirs(ARCHIVES, mode=0o700, exist_ok=True)
            move = pull if cmd == "pull" else push
            sys.exit(1 if show(fan(targets, lambda h: move(key, h, label))) else 0)
        sys.exit(__doc__)
    finally:
        key.close()


if __name__ == "__main__":
    main()
