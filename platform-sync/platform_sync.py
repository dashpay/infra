#!/usr/bin/env python3
"""platform-sync: replay Dash Platform from genesis on one host, every night.

One daemon per network. It waits for a request file, wipes the Platform state
of its stack (Core is kept), starts Drive and Tenderdash with the requested
Drive image and watches the replay until the node is at the network's tip or
has failed. Between runs it keeps publishing where the node is.

Python standard library only.
The operating guide is README.md in this directory.
"""
import argparse
import collections
import datetime as dt
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

DEFAULTS = {
    "root": "/srv/platform-sync",
    "tick_seconds": 30,
    "limits": {
        "min_free_gib_start": 15,   # refuse to start a replay below this
        "min_free_gib_abort": 5,    # stop a running replay below this
        "min_free_state_gib": 0.5,  # same, for the memory filesystem that holds the Platform state
        "timeout_hours": 20,
        "stall_minutes": 30,        # no new block for this long while behind
        "max_restarts": 5,          # of Drive or Tenderdash during one replay
        "tip_blocks": 3,            # blocks to follow at the tip before passing
        "tip_lag_blocks": 2,
        "core_wait_minutes": 3,     # for a Core that was just restarted, not for a first sync
    },
    # What "auto" means: the highest version among the published tags of the
    # Drive image that look like a release, prereleases included. The images
    # Platform CI builds for each commit cannot be used: they are dev-profile
    # builds that write SDK test data into the genesis state, so they never
    # match a real network.
    "auto": {
        "image": "dashpay/drive",
        "tag_pattern": r"^\d+\.\d+\.\d+(-(dev|alpha|beta|rc)\.\d+)?$",
        # Tenderdash is taken from dashmate's defaults at the same release tag.
        "source": "https://raw.githubusercontent.com/dashpay/platform/v{tag}"
                  "/packages/dashmate/configs/defaults/getBaseConfigFactory.js",
    },
    # The status console shows one tile per network. Nothing is sent while the token file is absent.
    "report": {
        "url": "https://status.testnet.networks.dash.org/api/platform-sync/report",
        "token_file": "/etc/platform-sync/report-token",
        "every_seconds": 120,
    },
    "networks": {
        "testnet": {
            "td_rpc": "http://127.0.0.1:36657",
            "td_metrics": "http://127.0.0.1:36660/metrics",
            "reference": {"type": "status-api",
                          "url": "https://status.testnet.networks.dash.org/api/nodes"},
        },
        "mainnet": {
            "td_rpc": "http://127.0.0.1:46657",
            "td_metrics": "http://127.0.0.1:46660/metrics",
            "reference": {"type": "tenderdash-rpc", "url": "http://127.0.0.1:26657"},
        },
    },
}

# What a request may ask for. Anything else is refused before Docker sees it.
# Both patterns are used with fullmatch: "$" alone would let a trailing newline through.
ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
# The image repositories a request may name, exactly: the Drive and the Tenderdash image
# that releases publish on Docker Hub. "auto", the release watcher and the README use these
# and no others. An image from anywhere else needs its repository added here first.
IMAGE_REPOSITORIES = {"image": ("dashpay/drive",), "tenderdash_image": ("dashpay/tenderdash",)}
# What follows the repository: a tag or a digest.
IMAGE_REF_RE = re.compile(r"^(?::[A-Za-z0-9_][A-Za-z0-9._-]{0,127}|@sha256:[0-9a-f]{64})$")
FATAL_LOG = [
    (re.compile(r"wrong Block\.Header\.AppHash"), "AppHash mismatch"),
    (re.compile(r"CONSENSUS FAILURE"), "Tenderdash consensus failure"),
]
PLATFORM_SERVICES = ("drive_abci", "drive_tenderdash")
RUNNING = ("starting", "syncing", "verifying")


def now():
    return dt.datetime.now(dt.timezone.utc)


def iso(t=None):
    return (t or now()).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(s):
    return dt.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)


def log(*a):
    print(iso(), *a, flush=True)


def merge(base, over):
    out = dict(base)
    for k, v in (over or {}).items():
        out[k] = merge(out[k], v) if isinstance(v, dict) and isinstance(out.get(k), dict) else v
    return out


def load_config(path):
    over = {}
    if path and os.path.exists(path):
        with open(path) as f:
            over = json.load(f)
    return merge(DEFAULTS, over)


def read_json(path, default=None):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def write_json(path, obj, mode=0o600):
    """Writes the whole file or nothing. The temporary name cannot be guessed and is
    created exclusively, so a symlink planted in the directory is never followed.
    Only root writes where this is used; that is not relied on."""
    tmp = f"{path}.{secrets.token_hex(8)}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(obj, f, indent=1, sort_keys=True)
            f.write("\n")
            os.fchmod(f.fileno(), mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def parse_env(path):
    env = {}
    with open(path) as f:
        for line in f:
            line = line.rstrip("\n")
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                env[k] = v
    return env


def http(url, headers=None, timeout=15, method="GET"):
    req = urllib.request.Request(url, headers=headers or {}, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status, dict(r.headers), r.read()


def http_json(url, headers=None, timeout=15):
    return json.loads(http(url, headers, timeout)[2])


def sh(cmd, check=True, timeout=600, **kw):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, **kw)
    except subprocess.TimeoutExpired:
        # With check=False a timeout is one more way to fail, reported like the others.
        if check:
            raise RuntimeError(f"{' '.join(cmd[:4])}… timed out after {timeout} s") from None
        return subprocess.CompletedProcess(cmd, 124, "", f"timed out after {timeout} s")
    if check and r.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd[:4])}… exited {r.returncode}: {(r.stderr or r.stdout).strip()[-400:]}")
    return r


def validate_request(req, network):
    """Returns the cleaned request or raises ValueError. Pure: easy to test."""
    if not isinstance(req, dict):
        raise ValueError("request is not an object")
    rid = req.get("id")
    if not isinstance(rid, str) or not ID_RE.fullmatch(rid):
        raise ValueError("bad id")
    if req.get("network") != network:
        raise ValueError("wrong network")
    out = {"id": rid, "network": network, "force": req.get("force") is True}
    for key in ("image", "tenderdash_image"):
        v = req.get(key, "auto" if key == "image" else None)
        if v in (None, "", "auto"):
            out[key] = "auto" if key == "image" else None
            continue
        if not isinstance(v, str) or not any(v.startswith(repo) and IMAGE_REF_RE.fullmatch(v[len(repo):])
                                             for repo in IMAGE_REPOSITORIES[key]):
            raise ValueError(f"{key} is not an allowed image reference")
        out[key] = v
    return out


def sum_p2p_bytes(metrics_text):
    """(received, sent) message bytes summed over peers from a Prometheus metrics page.

    Series with an empty peer_id are left out: Tenderdash 2.0.0-dev.3 books every
    received message a second time there as "sent" (to its own reactor). These are
    message sizes, not bytes on the wire; see internet_counters for the latter.
    """
    rx = tx = 0.0
    for line in metrics_text.splitlines():
        if line.startswith("#") or " " not in line or 'peer_id=""' in line:
            continue
        name, value = line.rsplit(" ", 1)
        name = name.split("{", 1)[0]
        try:
            if name.endswith("p2p_peer_receive_bytes_total"):
                rx += float(value)
            elif name.endswith("p2p_peer_send_bytes_total"):
                tx += float(value)
        except ValueError:
            pass
    return int(rx), int(tx)


# Docker's private range on this host. Traffic that stays inside it (other containers,
# the mainnet observer) is not internet traffic.
LOCAL_RANGE = "172.16.0.0/12"
# Where a stack that syncs from the internet still has no business: the other private
# ranges (the LAN among them), the tailnet's range and link-local.
FENCED_RANGES = ("10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "192.168.0.0/16")


def isolation_rules(network, subnet):
    """The REJECT rules that fence a stack's forwarded traffic, as they stand in DOCKER-USER.

    platform-sync-firewall.service adds them when Docker starts, and the daemon looks for
    them with `iptables -C` and puts back what is missing. The two must say the same to the
    letter, or the daemon adds a second copy (test_platform_sync.py runs the unit's command).

    mainnet takes both chains from the observer on this host: nothing of it goes outside
    Docker's private range. testnet syncs from the internet and keeps it, and is kept off
    the ranges around the host. Neither covers traffic to the host's own addresses, which is
    not forwarded (README, "What the stacks can reach").
    """
    reject = ["-j", "REJECT", "--reject-with", "icmp-net-prohibited"]
    if network == "mainnet":
        return [["-s", subnet, "!", "-d", LOCAL_RANGE, *reject]]
    # Name lookups stay open: Docker's resolver sends a container's lookup on to the host's
    # upstream server from the stack's own network, and that server is usually in one of
    # these ranges (a router on the LAN, the tailnet's resolver). So each range gets three
    # rules, none of which matches port 53, where one rule for everything would have cut
    # the stack off from every name. Written as rules that do not match DNS, not as an
    # accept in front of a reject: the daemon inserts a missing rule at the top of the
    # chain, so nothing here may depend on the order the rules stand in.
    rules = []
    for fenced in FENCED_RANGES:
        to = ["-s", subnet, "-d", fenced]
        rules += [[*to, "-p", "tcp", "!", "--dport", "53", *reject],
                  [*to, "-p", "udp", "!", "--dport", "53", *reject],
                  [*to, "-p", "icmp", *reject]]
    return rules


def counting_rules(subnet, tag):
    """The two rules without a target that count a stack's internet traffic."""
    return {"internetTx": ["-s", subnet, "!", "-d", LOCAL_RANGE, "-m", "comment", "--comment", f"{tag}-out"],
            "internetRx": ["-d", subnet, "!", "-s", LOCAL_RANGE, "-m", "comment", "--comment", f"{tag}-in"]}


def parse_rule_bytes(listing, tag):
    """Byte counters of the counting rules, from `iptables -v -S DOCKER-USER`."""
    out = {}
    for line in listing.splitlines():
        which = re.search(r'--comment "?%s-(in|out)"?(\s|$)' % re.escape(tag), line)
        count = re.search(r"\s-c \d+ (\d+)(\s|$)", line)
        if which and count:
            out["internetRx" if which.group(1) == "in" else "internetTx"] = int(count.group(1))
    return out


def find_fatal(text):
    """(label, the matching log line) for the first fatal marker in a log, or None."""
    for rx, label in FATAL_LOG:
        m = rx.search(text)
        if m:
            end = text.find("\n", m.end())
            return label, text[text.rfind("\n", 0, m.start()) + 1:end if end != -1 else len(text)].strip()[:400]
    return None


def rate(samples, window=600):
    """Blocks a second over the last `window` seconds of (time, height) samples."""
    if len(samples) < 2:
        return None
    t1, h1 = samples[-1]
    old = [s for s in samples if t1 - s[0] <= window]
    t0, h0 = old[0]
    return (h1 - h0) / (t1 - t0) if t1 > t0 and h1 >= h0 else None


VERSION_RE = re.compile(r"^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z]+)\.(\d+))?$")


def version_key(tag):
    """Orders the releases of one line. None for a tag that is not a version."""
    m = VERSION_RE.fullmatch(tag) if isinstance(tag, str) else None  # fullmatch: no trailing newline
    if not m:
        return None
    major, minor, patch, label, n = m.groups()
    # A release without a label is newer than any prerelease of the same number.
    return (int(major), int(minor), int(patch), 1 if label is None else 0, label or "", int(n or 0))


class Registry:
    """Just enough of the registry API to list the tags, ask whether one exists and how big it is."""
    ACCEPT = ("application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, "
              "application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json")

    def __init__(self, image):
        self.host, self.repo = image.split("/", 1) if "." in image.split("/")[0] else ("registry-1.docker.io", image)
        self._token = None

    def tags(self, pages=20):
        """The name of every tag. A registry may hand them out in pages and name the next one
        in a Link header; it is followed only within this registry, and not for ever."""
        out, url = [], f"https://{self.host}/v2/{self.repo}/tags/list"
        for _ in range(pages):
            _, headers, body = http(url, self._headers())
            out += [t for t in json.loads(body).get("tags") or [] if isinstance(t, str)]
            link = next((v for k, v in headers.items() if k.lower() == "link"), "")
            more = re.search(r'<([^>]+)>\s*;\s*rel="?next"?', link)
            if not more:
                return out
            url = urllib.parse.urljoin(url, more.group(1))
            if not url.startswith(f"https://{self.host}/v2/"):
                raise RuntimeError(f"the tag list of {self.repo} continues outside {self.host}")
        # Choosing the newest from part of the list would be a wrong answer, not a slow one.
        raise RuntimeError(f"the tag list of {self.repo} has more than {pages} pages")

    def _headers(self):
        if self._token is None:
            realm = ("https://ghcr.io/token?service=ghcr.io" if self.host == "ghcr.io"
                     else "https://auth.docker.io/token?service=registry.docker.io")
            self._token = http_json(f"{realm}&scope=repository:{self.repo}:pull")["token"]
        return {"Authorization": f"Bearer {self._token}", "Accept": self.ACCEPT}

    def manifest(self, ref):
        try:
            return json.loads(http(f"https://{self.host}/v2/{self.repo}/manifests/{ref}", self._headers())[2])
        except urllib.error.HTTPError as e:
            if e.code in (401, 403, 404):
                return None
            raise

    def compressed_size(self, ref, arch="amd64"):
        m = self.manifest(ref)
        if m and "manifests" in m:
            pick = [x for x in m["manifests"] if x.get("platform", {}).get("architecture") == arch]
            m = self.manifest(pick[0]["digest"]) if pick else None
        if not m:
            return None
        return sum(l.get("size", 0) for l in m.get("layers", [])) + m.get("config", {}).get("size", 0)


class Sync:
    def __init__(self, cfg, network):
        self.cfg, self.net = cfg, network
        self.n = cfg["networks"][network]
        self.lim = cfg["limits"]
        self.root = cfg["root"]
        self.env_file = f"{self.root}/state/{network}.env"
        self.sync_env_file = f"{self.root}/state/{network}.sync.env"
        self.state_file = f"{self.root}/state/{network}.json"
        self.requests = f"{self.root}/spool/requests"
        self.status_dir = f"{self.root}/spool/status"
        self.project = parse_env(self.env_file)["COMPOSE_PROJECT_NAME"]
        self.hold_file = f"{self.root}/state/{network}.hold"
        # Drive and Tenderdash state lives in memory (a tmpfs of fixed size): a replay
        # syncs to disk several times per block, and this host's disk takes 8 to 30 ms
        # for each. The state is rebuilt by every run, so nothing of value is at risk.
        self.pdata = f"{self.root}/ram/{network}"
        self.state = read_json(self.state_file) or {"phase": "idle", "run": None, "last_passed": None,
                                                     "last_request": None, "pulled": []}
        self.samples = collections.deque(maxlen=400)
        self.isolated = None  # whether the stack's REJECT rules were in place at the last look
        self.last_counters = None
        self.reported = (0, None, None)  # when, which phase, last error

    def hold(self):
        """A hold keeps the next run from wiping a failed node somebody is looking at."""
        try:
            with open(self.hold_file) as f:
                return f.read().strip() or "no reason given"
        except OSError:
            return None

    # ---- docker ---------------------------------------------------------
    def container(self, service):
        return f"{self.project}-{service}-1"

    def compose(self, *args, timeout=900, check=True):
        env = dict(os.environ)
        env.update(parse_env(self.env_file))
        env.update(parse_env(self.sync_env_file))
        env["COMPOSE_FILE"] = (env["COMPOSE_FILE"] + env.get("COMPOSE_PATH_SEPARATOR", ":")
                               + f"{self.root}/compose.override.yml")
        return sh(["docker", "compose", *args], env=env, cwd=f"{self.root}/dashmate", timeout=timeout, check=check)

    def set_sync_env(self, **kv):
        env = parse_env(self.sync_env_file)
        for k, v in kv.items():
            if v is None:
                env.pop(k, None)
            else:
                env[k] = v
        tmp = self.sync_env_file + ".tmp"
        with open(tmp, "w") as f:
            f.write("".join(f"{k}={v}\n" for k, v in env.items()))
        os.replace(tmp, self.sync_env_file)

    def inspect(self, service):
        r = sh(["docker", "inspect", self.container(service)], check=False)
        if r.returncode != 0:
            return None
        c = json.loads(r.stdout)[0]
        s = c["State"]
        return {"status": s["Status"], "restarts": c["RestartCount"], "oom": s.get("OOMKilled", False),
                "started": s.get("StartedAt"), "image": c["Config"]["Image"], "image_id": c["Image"],
                "exit": s.get("ExitCode")}

    def core_cli(self, *args):
        r = sh(["docker", "exec", self.container("core"), "dash-cli", *args], check=False, timeout=60)
        if r.returncode != 0:
            return None
        try:
            return json.loads(r.stdout)
        except ValueError:
            return r.stdout.strip()

    def core_ready(self):
        info = self.core_cli("getblockchaininfo")
        mn = self.core_cli("mnsync", "status")
        if not isinstance(info, dict) or not isinstance(mn, dict):
            return False, "Core does not answer"
        if info.get("initialblockdownload") or info.get("blocks") != info.get("headers"):
            return False, f"Core is still syncing ({info.get('blocks')}/{info.get('headers')})"
        if not mn.get("IsSynced"):
            return False, f"Core masternode sync not finished ({mn.get('AssetName')})"
        return True, info.get("blocks")

    # ---- observation ----------------------------------------------------
    def td_status(self, base=None):
        try:
            r = http_json((base or self.n["td_rpc"]) + "/status", timeout=8)
        except (OSError, ValueError):
            return None
        r = r.get("result", r)
        s = r.get("sync_info", {})
        return {"height": int(s.get("latest_block_height") or 0), "catching_up": s.get("catching_up"),
                "time": s.get("latest_block_time"), "version": r.get("node_info", {}).get("version")}

    def td_block(self, base, height):
        r = http_json(f"{base}/block?height={height}", timeout=10)
        r = r.get("result", r)
        return r["block_id"]["hash"].upper(), r["block"]["header"]["app_hash"].upper()

    def reference_height(self):
        ref = self.n["reference"]
        try:
            if ref["type"] == "tenderdash-rpc":
                s = self.td_status(ref["url"])
                return s["height"] if s else None
            nodes = http_json(ref["url"], timeout=20)
            hs = [n["status"].get("platformBlockHeight") for n in nodes
                  if isinstance(n.get("status"), dict) and n["status"].get("platformStatus") == "up"]
            return max(h for h in hs if isinstance(h, int)) if hs else None
        except (OSError, ValueError, KeyError, TypeError):
            return None

    def disk(self):
        u = shutil.disk_usage(self.root)
        g = 2 ** 30
        out = {"sizeGiB": round(u.total / g, 1), "usedGiB": round(u.used / g, 1), "freeGiB": round(u.free / g, 1)}
        if os.path.ismount(self.pdata):
            m = shutil.disk_usage(self.pdata)
            out.update(stateSizeGiB=round(m.total / g, 1), stateUsedGiB=round(m.used / g, 2),
                       stateFreeGiB=round(m.free / g, 2))
        return out

    def isolate(self):
        """Puts back the stack's REJECT rules that are missing. True when all are in place.

        platform-sync-firewall.service adds them once, when Docker starts. A firewall
        reload, or that unit losing a race at boot, leaves DOCKER-USER without them, and
        nothing else would notice: the stack would just reach more than it should. They are
        inserted, not appended: they go before the counting rules and before whatever
        accepts further down.
        """
        ok = False
        try:
            subnet = parse_env(self.env_file).get("DOCKER_NETWORK_SUBNET")
            rules = isolation_rules(self.net, subnet) if subnet else []
            ok = bool(rules)
            for rule in rules:
                if sh(["iptables", "-w", "5", "-C", "DOCKER-USER", *rule], check=False, timeout=30).returncode == 0:
                    continue
                sh(["iptables", "-w", "5", "-I", "DOCKER-USER", *rule], check=False, timeout=30)
                back = sh(["iptables", "-w", "5", "-C", "DOCKER-USER", *rule], check=False, timeout=30).returncode == 0
                if back:
                    log("DOCKER-USER had lost a rule that fences this stack; put back:", " ".join(rule))
                ok = ok and back
        except OSError as e:  # no iptables to run
            ok = False
            if self.isolated is not False:
                log("iptables cannot be run:", e)
        if not ok and self.isolated is not False:  # said when it starts, not on every tick
            log("the rules that fence this stack are not all in DOCKER-USER and could not be put back; "
                "no replay starts until they are (systemctl restart platform-sync-firewall)")
        self.isolated = ok
        return ok

    def internet_counters(self):
        """Bytes the whole stack exchanged with the internet, counted by the kernel.

        Two rules in Docker's DOCKER-USER chain count what is forwarded between the
        stack's subnet and anything outside Docker's private range. They are appended,
        so on mainnet they sit behind the REJECT rule and stay at zero. The rules are
        put back when missing (a reboot or a firewall reload empties the chain), and so
        are the REJECT rules, first, so that they stay in front.
        """
        self.isolate()
        subnet = parse_env(self.env_file).get("DOCKER_NETWORK_SUBNET")
        if not subnet:
            return {}
        tag = f"platform-sync-{self.net}"
        for rule in counting_rules(subnet, tag).values():
            if sh(["iptables", "-w", "5", "-C", "DOCKER-USER", *rule], check=False, timeout=30).returncode != 0:
                sh(["iptables", "-w", "5", "-A", "DOCKER-USER", *rule], check=False, timeout=30)
        r = sh(["iptables", "-w", "5", "-v", "-S", "DOCKER-USER"], check=False, timeout=30)
        return parse_rule_bytes(r.stdout or "", tag) if r.returncode == 0 else {}

    def counters(self):
        """Cumulative bytes: the stack's internet traffic from the firewall counters,
        Tenderdash p2p messages from its metrics, Core p2p from getnettotals."""
        out = {}
        try:
            out.update(self.internet_counters())
        except (OSError, subprocess.SubprocessError):
            pass
        try:
            out["platformRx"], out["platformTx"] = sum_p2p_bytes(
                http(self.n["td_metrics"], timeout=8)[2].decode("utf-8", "replace"))
        except (OSError, ValueError):
            pass
        t = self.core_cli("getnettotals")
        if isinstance(t, dict):
            out["coreRx"], out["coreTx"] = t.get("totalbytesrecv", 0), t.get("totalbytessent", 0)
        return out

    def add_bytes(self, b):
        """Counters restart from zero with their container, so add up the increases."""
        cur = self.counters()
        prev = self.last_counters or {}
        for k, v in cur.items():
            if k in prev:
                b[k] = b.get(k, 0) + (v - prev[k] if v >= prev[k] else v)
            else:
                b.setdefault(k, 0)
        # A counter that could not be read this time keeps its last value as the baseline.
        self.last_counters = {**prev, **cur}

    def scan_logs(self, since):
        """(label, log line, complete). `complete` is False when a log could not be read:
        the caller then keeps its cursor and does not pass the run on this look."""
        complete = True
        for service in PLATFORM_SERVICES:
            r = sh(["docker", "logs", "--since", since, self.container(service)], check=False, timeout=60)
            if r.returncode != 0:
                complete = False
                continue
            text = (r.stdout or "") + (r.stderr or "")
            hit = find_fatal(text)
            if hit:
                return hit[0], hit[1], complete
        return None, None, complete

    def platform_stopped(self):
        """True when no Platform container is running (absent counts as stopped)."""
        return all(c is None or c["status"] in ("exited", "created", "dead")
                   for c in (self.inspect(s) for s in PLATFORM_SERVICES))

    def stop_platform(self):
        self.compose("stop", *PLATFORM_SERVICES, check=False)
        return self.platform_stopped()

    # ---- image resolution -----------------------------------------------
    def resolve_auto(self):
        """The newest release tag of Drive, and the Tenderdash that release ships with.

        Newest by version, not by date: the tag that was pushed last may be an old one
        pushed again, and that must not become what every night runs. The registry's own
        list has every tag in one answer of a few kB.
        """
        a = self.cfg["auto"]
        registry = Registry(a["image"])
        tags = [t for t in registry.tags() if re.match(a["tag_pattern"], t) and version_key(t)]
        if not tags:
            raise RuntimeError(f"no tag of {a['image']} matches {a['tag_pattern']}")
        tag = max(tags, key=version_key)
        out = {"ref": f"{a['image']}:{tag}", "source": "release", "tag": tag, "notes": [],
               "compressedBytes": registry.compressed_size(tag), "tenderdash": None}
        try:
            js = http(a["source"].format(tag=tag))[2].decode("utf-8", "replace")
            m = re.search(r"image:\s*'(dashpay/tenderdash:[A-Za-z0-9._-]+)'", js)
            if m:
                out["tenderdash"] = m.group(1)
            else:
                out["notes"].append("no Tenderdash image found in dashmate's defaults for this tag")
        except OSError as e:
            out["notes"].append(f"dashmate defaults for v{tag} not readable ({e}); using the installed default")
        return out

    def pull(self, image):
        """Pulls unless present. Returns (image id, labels, True if it was downloaded, digests).

        What was downloaded is written down here, at once, so that it is removed again when
        nothing uses it, whatever becomes of the request: a caller that noted it only after
        its last pull left the first image behind when the second pull failed.

        The digests are the registry digests Docker knows the image by after the pull
        (RepoDigests, "dashpay/drive@sha256:…"). A tag can be pushed again; these say what
        the tag was when this run pulled it, and can be pulled again by that name.
        """
        def look():
            r = sh(["docker", "image", "inspect", image], check=False)
            return json.loads(r.stdout)[0] if r.returncode == 0 else None
        before = look()
        # A tag can move (5-dev), a digest or commit tag cannot.
        if before is None or "@sha256:" not in image:
            sh(["docker", "pull", "--quiet", image], timeout=1800)
        after = look()
        if after is None:
            raise RuntimeError(f"{image} is not present after pull")
        downloaded = before is None or before["Id"] != after["Id"]
        if downloaded and after["Id"] not in self.state.setdefault("pulled", []):
            self.state["pulled"].append(after["Id"])
            try:
                write_json(self.state_file, self.state)  # a daemon that dies now still knows of it
            except OSError as e:
                log("state not written after a pull; it is written with the next status:", e)
        digests = sorted(d for d in after.get("RepoDigests") or [] if isinstance(d, str))
        return after["Id"], after["Config"].get("Labels") or {}, downloaded, digests

    def cleanup_images(self):
        try:
            self.prune_images()
        except Exception as e:
            log("image cleanup failed:", e)

    def prune_images(self):
        used = set()
        for line in sh(["docker", "ps", "-a", "--no-trunc", "--format", "{{.Image}} {{.ID}}"]).stdout.split("\n"):
            if line.strip():
                r = sh(["docker", "inspect", "-f", "{{.Image}}", line.split()[1]], check=False)
                used.add(r.stdout.strip())
        keep = []
        for image_id in self.state.get("pulled", []):
            if image_id in used:
                keep.append(image_id)
            elif sh(["docker", "image", "inspect", image_id], check=False).returncode == 0:
                r = sh(["docker", "rmi", "--force", image_id], check=False)
                log("removed image" if r.returncode == 0 else "could not remove image", image_id[:19])
                if r.returncode != 0:
                    keep.append(image_id)
        self.state["pulled"] = keep

    # ---- a run ----------------------------------------------------------
    @staticmethod
    def read_request(path):
        """What one entry of the spool holds. Raises for anything but a small regular file
        of JSON that this daemon's user wrote.

        The descriptor is closed here whatever happens. os.fdopen would not do that: it
        refuses a directory and leaves the descriptor open, one more on every tick."""
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode) or st.st_size > 4096:
                raise ValueError("not a small regular file")
            # The spool is root's alone. A file somebody else got in there (a host
            # still in the layout that had the GitHub runner) is not a request.
            if st.st_uid != os.geteuid():
                raise ValueError("not written by the user this daemon runs as")
            return json.loads(os.read(fd, 4097))
        finally:
            os.close(fd)

    def next_request(self):
        try:
            names = sorted(os.listdir(self.requests))
        except OSError:
            return None
        for name in names:
            path = os.path.join(self.requests, name)
            if not name.endswith(".json"):
                continue
            try:
                raw = self.read_request(path)
            except Exception as e:  # any: JSON nested deeply enough raises RecursionError, not ValueError
                log("dropping unreadable request", repr(name)[:80], repr(e)[:200])
                self._remove(path)
                continue
            if not isinstance(raw, dict) or raw.get("network") != self.net:
                continue  # the other network's daemon takes it; junk ages out below
            try:
                req = validate_request(raw, self.net)
            except Exception as e:  # ValueError is what it raises; anything else must not wedge the spool either
                log("refusing request", repr(name)[:80], repr(e)[:200])
                self._unlink(path)
                # The reason is published: a ValueError's text is ours, any other error's is not.
                reason = str(e) if isinstance(e, ValueError) else "the request could not be checked"
                if isinstance(raw.get("id"), str) and ID_RE.fullmatch(raw["id"]):
                    self.write_result({"id": raw["id"], "network": self.net, "result": "refused", "reason": reason,
                                       "finishedAt": iso()})
                continue
            # The file is removed by start_run, after the claim is written to the state file.
            req["_path"] = path
            return req
        return None

    def sweep_spool(self):
        """Requests nobody claimed, results older than a week, and whatever else got in.

        Only regular files belong in these two directories. Anything else goes at once: a
        directory would stay for good and use up the spool's 64 files. A date further
        ahead than the age allowed counts as old, or such a file would never go. An entry
        that cannot be looked at does not end the sweep.
        """
        for d, age in ((self.requests, 86400), (f"{self.status_dir}/results", 7 * 86400)):
            try:
                names = os.listdir(d)
            except OSError:
                continue
            for name in names:
                p = os.path.join(d, name)
                try:
                    st = os.lstat(p)
                    if not stat.S_ISREG(st.st_mode) or abs(time.time() - st.st_mtime) > age:
                        self._remove(p)
                except FileNotFoundError:
                    pass  # taken or renamed since it was listed
                except Exception as e:
                    log("spool entry not swept:", repr(name)[:80], repr(e)[:200])

    @staticmethod
    def _unlink(path):
        try:
            os.unlink(path)
        except OSError:
            pass

    @staticmethod
    def _remove(path):
        """Removes a spool entry whatever it is: a file, a link (never what it points at),
        a directory with all that is in it."""
        try:
            if stat.S_ISDIR(os.lstat(path).st_mode):
                shutil.rmtree(path, ignore_errors=True)
            else:
                os.unlink(path)
        except OSError:
            pass

    def write_result(self, run):
        os.makedirs(f"{self.status_dir}/results", exist_ok=True)
        write_json(f"{self.status_dir}/results/{run['id']}.json", run, 0o644)

    def record(self, run):
        self.state["last_request"] = {k: run.get(k) for k in ("id", "result", "reason", "finishedAt")}
        self.state.pop("claim", None)
        try:
            self.write_result(run)
        except OSError as e:
            # The release watcher waits for this file. Keep the result and try again on every tick.
            log(f"result of {run['id']} not written yet:", e)
            self.state["unpublished"] = (self.state.get("unpublished") or [])[-19:] + [dict(run)]
        try:
            with open(f"{self.root}/state/history-{self.net}.jsonl", "a") as f:
                f.write(json.dumps(run, sort_keys=True) + "\n")
        except OSError as e:
            log("history not written:", e)

    def retry_pending(self):
        """What an earlier tick could not finish: results not yet written, services not yet stopped."""
        left = []
        for run in self.state.get("unpublished") or []:
            try:
                self.write_result(run)
            except OSError:
                left.append(run)
        if left:
            self.state["unpublished"] = left
        else:
            self.state.pop("unpublished", None)
        if self.state.get("stop_pending"):
            if self.stop_platform():
                self.state.pop("stop_pending", None)
                log("Platform services are stopped now")
            else:
                log("Platform services are still not stopped; no request is taken until they are")
        return not self.state.get("stop_pending")

    def reject(self, run, result, reason):
        """Ends a request before anything on the node was touched. The node stays as it is.
        An image that was pulled for it and that no container uses is removed, as after a replay."""
        run.update(result=result, reason=reason, finishedAt=iso())
        log(f"run {run['id']}: {result} ({reason})")
        self.record(run)
        self.cleanup_images()

    def finish(self, result, reason=None, detail=None):
        """Ends a replay that was started.

        `reason` is published (status file, Slack, status console), so it
        carries no raw log or command output. That goes in `detail`, which stays in the
        journal and in the run's evidence directory, both readable by root only.
        """
        run = self.state["run"]
        run.update(result=result, reason=reason, finishedAt=iso())
        if run.get("startedAt"):
            run["durationSeconds"] = int((parse_iso(run["finishedAt"]) - parse_iso(run["startedAt"])).total_seconds())
        log(f"run {run['id']}: {result}" + (f" ({reason})" if reason else "") + (f" [{detail}]" if detail else ""))
        if result == "failed":
            try:
                self.save_evidence(run, detail)
            except Exception as e:  # a full disk must not keep the services running
                log("evidence not saved:", repr(e)[:300])
            # Stop the Platform services and leave their data where it is,
            # so the failure can be looked at until the next run starts.
            if not self.stop_platform():
                self.state["stop_pending"] = True
                log("Platform services did not stop; retrying on every tick")
            self.state["phase"] = "failed"
        elif result == "passed":
            self.state["phase"] = "following"
            self.state["last_passed"] = {k: run.get(k) for k in
                                         ("id", "image", "tenderdashImage", "tenderdashImageId",
                                          "tenderdashImageRepoDigests", "finishedAt", "durationSeconds", "height",
                                          "bytes")}
            self.state["following"] = {"since": run["finishedAt"], "bytes": {}}
            self.state["following_healthy"] = True
        self.record(run)
        self.cleanup_images()

    def save_evidence(self, run, detail=None):
        d = f"{self.root}/runs/{self.net}/{run['id']}"
        os.makedirs(d, exist_ok=True)
        if detail:
            with open(f"{d}/detail.txt", "w") as f:
                f.write(detail + "\n")
        for service in PLATFORM_SERVICES:
            r = sh(["docker", "logs", "--tail", "3000", self.container(service)], check=False, timeout=120)
            with open(f"{d}/{service}.log", "w") as f:
                f.write((r.stdout or "") + (r.stderr or ""))
        write_json(f"{d}/run.json", run)
        # Keep the evidence of the last ten runs that failed.
        base = f"{self.root}/runs/{self.net}"
        for old in sorted(os.listdir(base), key=lambda x: os.path.getmtime(os.path.join(base, x)))[:-10]:
            shutil.rmtree(os.path.join(base, old), ignore_errors=True)

    def start_run(self, req):
        # A result says what was asked for: whoever waits for it checks that it is the answer
        # to their request and not an earlier one's of the same id (release_watch.answers).
        run = {"id": req["id"], "network": self.net, "requestedImage": req["image"],
               "requestedTenderdashImage": req.get("tenderdash_image"), "requestedAt": iso(),
               "result": None, "reason": None, "bytes": {}}
        log(f"run {run['id']}: requested image {req['image']}")
        # Claim it on disk before the request file goes: a daemon that dies from here on
        # still owes this id a result, and writes one when it comes back (see daemon()).
        self.state["claim"] = dict(run)
        write_json(self.state_file, self.state)
        if req.get("_path"):
            self._unlink(req["_path"])
        if self.hold():
            return self.reject(run, "refused", f"on hold: {self.hold()}")
        for mount in (self.root, self.pdata):
            if not os.path.ismount(mount):
                return self.reject(run, "failed", f"{mount} is not mounted")
        free = self.disk()["freeGiB"]
        if free < self.lim["min_free_gib_start"]:
            return self.reject(run, "failed",
                               f"only {free} GiB free in {self.root}, need {self.lim['min_free_gib_start']}")
        # No replay without the fence. Without it the mainnet stack syncs from the internet,
        # over the satellite link, and the testnet stack reaches the networks around the host.
        # isolate() puts a missing rule back, so what is absent here could not be put back.
        if not self.isolate():
            return self.reject(run, "failed", "the firewall rules that fence this stack are not in DOCKER-USER "
                                              "and could not be put back (platform-sync-firewall.service)")
        if not self.inspect("core") or self.inspect("core")["status"] != "running":
            self.compose("up", "-d", "--no-deps", "core")
        deadline = time.time() + self.lim["core_wait_minutes"] * 60
        while True:
            ok, why = self.core_ready()
            if ok or time.time() > deadline:
                break
            time.sleep(20)
        if not ok:
            return self.reject(run, "failed", why)
        try:
            img = ({"ref": req["image"], "source": "request", "notes": []}
                   if req["image"] != "auto" else self.resolve_auto())
            image_id, labels, downloaded, digests = self.pull(img["ref"])
            tenderdash = req.get("tenderdash_image") or img.get("tenderdash")
            if req["image"] == "auto" and not tenderdash:
                # Without it the run would test this Drive with whatever Tenderdash is installed.
                raise RuntimeError("the Tenderdash image this release ships with could not be determined ("
                                   + "; ".join(img.get("notes") or ["no reason recorded"])
                                   + "); try again or pass tenderdash_image")
            td_id = td_digests = None
            if tenderdash:
                td_id, _, _, td_digests = self.pull(tenderdash)
        except Exception as e:
            # Whatever was pulled before this is on the list already, and reject() removes it.
            return self.reject(run, "failed", f"image: {str(e)[:300]}")
        run["image"] = {"ref": img["ref"], "id": image_id, "repoDigests": digests, "source": img["source"],
                        "revision": labels.get("org.opencontainers.image.revision"),
                        "version": labels.get("org.opencontainers.image.version") or img.get("tag"),
                        "notes": img.get("notes") or []}
        run["bytes"]["image"] = (img.get("compressedBytes") or 0) if downloaded else 0
        run["tenderdashImageId"], run["tenderdashImageRepoDigests"] = td_id, td_digests
        last = self.state.get("last_passed") or {}
        # Skip only when the same pair is what runs right now: the Drive that passed, and the
        # Tenderdash of the container that is following (older passes did not record its id).
        running_td = (self.inspect("drive_tenderdash") or {}).get("image_id")
        if (req["image"] == "auto" and not req["force"] and self.state["phase"] == "following"
                and self.state.get("following_healthy") and (last.get("image") or {}).get("id") == image_id
                and td_id and running_td == td_id):
            return self.reject(run, "skipped", "this image already passed and the node is still following the tip")
        # Resolving and pulling took time; somebody may have put a hold on the node meanwhile.
        if self.hold():
            return self.reject(run, "refused", f"on hold: {self.hold()}")
        # From here the old Platform state goes. The phase is on disk first, so a daemon
        # that dies in the middle fails this id when it comes back instead of forgetting it.
        self.state["run"] = run
        self.state["phase"] = "starting"
        self.state.pop("following", None)
        self.state.pop("claim", None)
        write_json(self.state_file, self.state)
        core_before = {k: v for k, v in self.counters().items() if k.startswith(("core", "internet"))}
        self.compose("rm", "--stop", "--force", *PLATFORM_SERVICES, check=False)
        if not self.platform_stopped():
            # Their data is still mounted by a running service: leave it alone.
            return self.finish("failed", "the Platform services could not be stopped; their data was not touched")
        sh(["docker", "volume", "rm", "--force", f"{self.project}_drive_abci_data",
            f"{self.project}_drive_tenderdash"], check=False)
        for d in ("drive", "tenderdash"):
            path = f"{self.pdata}/{d}"
            os.makedirs(path, exist_ok=True)
            for entry in os.listdir(path):
                p = os.path.join(path, entry)
                shutil.rmtree(p) if os.path.isdir(p) and not os.path.islink(p) else os.unlink(p)
        self.set_sync_env(PLATFORM_DRIVE_ABCI_DOCKER_IMAGE=img["ref"],
                          PLATFORM_DRIVE_TENDERDASH_DOCKER_IMAGE=tenderdash)
        # The log scan starts before the containers do, so their first lines are read too.
        self.state["log_scanned"] = iso()
        try:
            self.compose("up", "-d", "--no-deps", *PLATFORM_SERVICES)
        except Exception as e:
            return self.finish("failed", "the Platform services did not start", detail=str(e)[:600])
        run["startedAt"] = iso()
        run["tenderdashImage"] = (self.inspect("drive_tenderdash") or {}).get("image")
        self.samples.clear()
        # Fresh containers count from zero; Core and the firewall counters carry on.
        self.last_counters = {**core_before, "platformRx": 0, "platformTx": 0}
        self.state["phase"] = "syncing"
        self.state["progress_at"] = time.time()
        self.state["progress_height"] = 0

    def watch(self):
        """One look at a running replay. Decides pass or fail."""
        run = self.state["run"]
        age = (now() - parse_iso(run["startedAt"])).total_seconds()
        self.add_bytes(run["bytes"])
        states = {s: self.inspect(s) for s in PLATFORM_SERVICES}
        run["restarts"] = {s: (c or {}).get("restarts") for s, c in states.items()}
        scan_from, scan_at = self.state.get("log_scanned") or run["startedAt"], iso()
        fatal, line, scanned = self.scan_logs(scan_from)
        if fatal:
            return self.finish("failed", fatal, detail=line)
        if scanned:
            self.state["log_scanned"] = scan_at  # otherwise the next look reads the same stretch again
        for s, c in states.items():
            if c is None:
                return self.finish("failed", f"{s} container is gone")
            if c["oom"]:
                return self.finish("failed", f"{s} was killed for memory")
            if c["restarts"] >= self.lim["max_restarts"]:
                return self.finish("failed", f"{s} restarted {c['restarts']} times")
            if c["status"] not in ("running", "restarting"):
                return self.finish("failed", f"{s} is {c['status']} (exit {c['exit']})")
        disk = self.disk()
        if disk["freeGiB"] < self.lim["min_free_gib_abort"]:
            return self.finish("failed", f"stopped: only {disk['freeGiB']} GiB free in {self.root}")
        if disk.get("stateFreeGiB", 0) < self.lim["min_free_state_gib"]:
            return self.finish("failed", f"stopped: the Platform state has outgrown its {disk.get('stateSizeGiB')} GiB "
                                         f"memory filesystem; raise its size in /etc/fstab")
        if age > self.lim["timeout_hours"] * 3600:
            return self.finish("failed", f"not at the tip after {self.lim['timeout_hours']} hours")
        td = self.td_status()
        ref = self.reference_height()
        height = td["height"] if td else 0
        run.update(height=height, referenceHeight=ref, tenderdash=(td or {}).get("version") or run.get("tenderdash"))
        if height > self.state.get("progress_height", 0):
            self.state["progress_height"], self.state["progress_at"] = height, time.time()
        self.samples.append((time.time(), height))
        behind = ref is None or height < ref - self.lim["tip_lag_blocks"]
        if behind or not td or td["catching_up"]:
            self.state["phase"] = "syncing"
            run.pop("tipHeight", None)
            if time.time() - self.state["progress_at"] > self.lim["stall_minutes"] * 60:
                return self.finish("failed", f"no new block for {self.lim['stall_minutes']} minutes at height {height}"
                                             + ("" if ref else "; the reference height is not readable"))
            return
        # At the tip: follow it for a few blocks, then compare with the reference where there is one.
        self.state["phase"] = "verifying"
        run.setdefault("tipHeight", height)
        run.setdefault("tipReachedAt", iso())
        if height < run["tipHeight"] + self.lim["tip_blocks"]:
            # A quiet chain makes a block every few minutes; that is not a stall.
            if time.time() - self.state["progress_at"] > max(self.lim["stall_minutes"], 60) * 60:
                return self.finish("failed", f"reached the tip at {run['tipHeight']} and then stopped following")
            return
        refc = self.n["reference"]
        if refc["type"] == "tenderdash-rpc":
            try:
                h = min(height, ref) - 1
                mine, theirs = self.td_block(self.n["td_rpc"], h), self.td_block(refc["url"], h)
            except (OSError, ValueError, KeyError) as e:
                log("comparison not possible yet:", e)
                return
            if mine != theirs:
                return self.finish("failed", f"block {h} differs from the reference: {mine} vs {theirs}")
            run["compared"] = {"height": h, "blockHash": mine[0], "appHash": mine[1]}
        if not scanned:
            log("not passing yet: the logs could not be read on this look")
            return
        self.finish("passed")

    def follow(self):
        """After a pass: keep the picture current, nothing is decided here."""
        td = self.td_status()
        run = self.state["run"]
        passed_at = (self.state.get("last_passed") or {}).get("height") or 0
        if td and td["height"] < passed_at - 100:
            # The state is in memory, so a reboot empties it and the containers start
            # again from block 1. That would be a replay nobody asked for: stop it.
            log(f"the node is at {td['height']}, below the {passed_at} it passed at: state lost, stopping it")
            if not self.stop_platform():
                self.state["stop_pending"] = True
            self.state["phase"] = "idle"
            self.state["last_request"] = {"id": None, "result": "stopped", "finishedAt": iso(),
                                          "reason": "Platform state was lost (reboot); the next run rebuilds it"}
            return
        ref = self.reference_height() if td else None
        if run and td:
            run.update(height=td["height"], referenceHeight=ref)
        states = {s: self.inspect(s) for s in PLATFORM_SERVICES}
        # Healthy is what lets a night be skipped, so it means "at the tip", not "running".
        # A reference that cannot be read right now does not count against the node.
        self.state["following_healthy"] = (
            bool(td) and td["catching_up"] is False
            and all(c and c["status"] == "running" for c in states.values())
            and (ref is None or td["height"] >= ref - self.lim["tip_lag_blocks"]))
        f = self.state.setdefault("following", {"since": iso(), "bytes": {}})
        if self.last_counters is None:
            self.last_counters = self.counters()  # the daemon was restarted: count from here
        else:
            self.add_bytes(f["bytes"])

    def publish(self):
        run = self.state.get("run") or {}
        speed = rate(list(self.samples)) if self.state["phase"] in RUNNING else None
        ref, h = run.get("referenceHeight"), run.get("height")
        core = self.core_cli("getblockchaininfo")
        out = {
            "schema": 1, "network": self.net, "updatedAt": iso(), "phase": self.state["phase"],
            "hold": self.hold(), "height": h, "referenceHeight": ref,
            "progress": round(min(1.0, h / ref), 4) if h and ref else None,
            "blocksPerSecond": round(speed, 2) if speed else None,
            "etaSeconds": int((ref - h) / speed) if speed and ref and h is not None and ref > h else None,
            "healthy": self.state.get("following_healthy") if self.state["phase"] == "following" else None,
            "core": {"height": core.get("blocks"), "headers": core.get("headers"),
                     "syncing": bool(core.get("initialblockdownload"))} if isinstance(core, dict) else None,
            "run": run or None, "lastRequest": self.state.get("last_request"),
            "lastPassed": self.state.get("last_passed"), "following": self.state.get("following"),
            "disk": self.disk(),
        }
        os.makedirs(self.status_dir, exist_ok=True)
        write_json(f"{self.status_dir}/{self.net}.json", out, 0o644)
        write_json(self.state_file, self.state)
        self.report(out)

    def report(self, out):
        """Posts the status to the status console, on a change of phase and every few minutes."""
        r = self.cfg["report"]
        when, phase, last_error = self.reported
        if not r.get("url") or (phase == out["phase"] and time.time() - when < r["every_seconds"]):
            return
        try:
            with open(r["token_file"]) as f:
                token = f.read().strip()
        except OSError:
            return
        error = None
        try:
            req = urllib.request.Request(r["url"], data=json.dumps(out).encode(), method="POST", headers={
                "Authorization": f"Bearer {token}", "Content-Type": "application/json", "User-Agent": "platform-sync"})
            urllib.request.urlopen(req, timeout=15).close()
        except urllib.error.HTTPError as e:
            error = f"HTTP {e.code}"
        except OSError as e:
            error = str(e)[:120]
        if error != last_error:
            log("status console report:", error or "accepted")
        self.reported = (time.time(), out["phase"], error)

    def tick(self):
        phase = self.state["phase"]
        if phase in RUNNING and (self.state.get("run") or {}).get("startedAt"):
            self.watch()
        elif phase == "starting":
            # The daemon died between wiping and starting. The data is gone either way.
            self.finish("failed", "interrupted while starting")
        else:
            if phase == "following":
                self.follow()
            else:
                # Idle or failed: nothing reads the counters, which is where the fence is
                # looked after otherwise. Core runs in every phase.
                self.isolate()
            if self.retry_pending():
                req = self.next_request()
                if req:
                    self.start_run(req)
        self.publish()

    def daemon(self):
        log(f"platform-sync {self.net}: phase {self.state['phase']}, project {self.project}")
        claim = self.state.get("claim")
        if claim:
            self.reject(claim, "failed", "the daemon restarted before this replay started; the node was not "
                                         "touched, request it again")
        n = 0
        while True:
            try:
                self.tick()
            except Exception as e:  # one bad tick must not end the daemon
                log("tick failed:", repr(e)[:500])
            n += 1
            if n % 120 == 0:
                self.sweep_spool()
            time.sleep(self.cfg["tick_seconds"])


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--config", default="/etc/platform-sync/config.json")
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("daemon", "status", "release", "resolve"):
        sub.add_parser(name).add_argument("--network", required=True, choices=("testnet", "mainnet"))
    h = sub.add_parser("hold")
    h.add_argument("--network", required=True, choices=("testnet", "mainnet"))
    h.add_argument("reason")
    r = sub.add_parser("request", help="queue a run from the host itself")
    r.add_argument("--network", required=True, choices=("testnet", "mainnet"))
    r.add_argument("--image", default="auto")
    r.add_argument("--tenderdash-image")
    r.add_argument("--force", action="store_true")
    r.add_argument("--nightly", action="store_true", help="what the nightly timer passes: the id then says so")
    a = p.parse_args(argv)
    cfg = load_config(a.config)
    s = Sync(cfg, a.network)
    if a.cmd == "daemon":
        s.daemon()
    elif a.cmd == "status":
        print(json.dumps(read_json(f"{s.status_dir}/{a.network}.json"), indent=1))
    elif a.cmd == "resolve":
        print(json.dumps(s.resolve_auto(), indent=1))
    elif a.cmd == "hold":
        with open(s.hold_file, "w") as f:
            f.write(a.reason + "\n")
        print(f"{a.network}: on hold, requests are refused until 'release'")
    elif a.cmd == "release":
        Sync._unlink(s.hold_file)
        print(f"{a.network}: hold cleared")
    elif a.cmd == "request":
        rid = f"{'nightly' if a.nightly else 'manual'}-{now().strftime('%Y%m%dT%H%M%SZ')}-{a.network}"
        req = validate_request({"id": rid, "network": a.network, "image": a.image,
                                "tenderdash_image": a.tenderdash_image, "force": a.force}, a.network)
        write_json(f"{s.requests}/{rid}.json", req, 0o644)
        print(rid)


if __name__ == "__main__":
    sys.exit(main())
