"""python3 -m unittest platform-sync/test_platform_sync.py"""
import contextlib
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import platform_sync as ps  # noqa: E402

SHA = "a" * 40
# The daemon is for Linux: it opens files with O_NOFOLLOW and reads owners.
POSIX = hasattr(os, "O_NOFOLLOW") and hasattr(os, "fchmod") and hasattr(os, "geteuid")


def make_sync(root, network="testnet", subnet="172.30.24.0/24"):
    """A daemon over an empty tree laid out as install.sh lays it out. Nothing is started."""
    for d in ("state", "spool/requests", "spool/status/results", f"ram/{network}"):
        os.makedirs(os.path.join(root, d), exist_ok=True)
    with open(os.path.join(root, "state", f"{network}.env"), "w") as f:
        f.write(f"COMPOSE_PROJECT_NAME=ps_{network}\nDOCKER_NETWORK_SUBNET={subnet}\nCOMPOSE_FILE=x.yml\n")
    with open(os.path.join(root, "state", f"{network}.sync.env"), "w") as f:
        f.write("SYNC_TD_RPC_HOSTPORT=36657\n")
    return ps.Sync(ps.merge(ps.DEFAULTS, {"root": root, "report": {"url": None}}), network)


class Host:
    """Docker as the daemon drives it through ps.sh: what is in the registry, what is on the
    host, which containers there are. Every command is kept in `calls`."""

    def __init__(self):
        self.registry = {}    # reference -> image id: what a pull can get
        self.images = {}      # reference -> image id: what is on the host
        self.digests = {}     # image id -> the registry digests Docker knows it by
        self.containers = {}  # container id -> image id
        self.rules = []       # the DOCKER-USER chain, first rule first
        self.iptables = True  # False: every iptables command fails
        self.calls = []

    def __call__(self, cmd, check=True, timeout=600, **kw):
        self.calls.append(list(cmd))
        code, out, err = self.run(list(cmd))
        if check and code:
            raise RuntimeError(f"{' '.join(cmd[:4])}… exited {code}: {err}")
        return subprocess.CompletedProcess(cmd, code, out, err)

    def run(self, cmd):
        if cmd[:3] == ["docker", "image", "inspect"]:
            image_id = self.images.get(cmd[3]) or (cmd[3] if cmd[3] in self.images.values() else None)
            if not image_id:
                return 1, "", f"Error: No such image: {cmd[3]}"
            return 0, json.dumps([{"Id": image_id, "Config": {"Labels": {}},
                                   "RepoDigests": self.digests.get(image_id, [])}]), ""
        if cmd[:2] == ["docker", "pull"]:
            if cmd[-1] not in self.registry:
                return 1, "", f"Error response from daemon: manifest for {cmd[-1]} not found"
            self.images[cmd[-1]] = self.registry[cmd[-1]]
            return 0, cmd[-1] + "\n", ""
        if cmd[:3] == ["docker", "ps", "-a"]:
            return 0, "".join(f"some/image {cid}\n" for cid in self.containers), ""
        if cmd[:3] == ["docker", "inspect", "-f"]:
            return 0, self.containers[cmd[-1]] + "\n", ""
        if cmd[:2] == ["docker", "rmi"]:
            self.images = {ref: i for ref, i in self.images.items() if i != cmd[-1]}
            return 0, "", ""
        if cmd[:2] == ["docker", "inspect"]:
            return 1, "", "Error: No such object"   # no container of the stack exists
        if cmd[0] == "iptables":
            return self.firewall(cmd[3:] if cmd[1:3] == ["-w", "5"] else cmd[1:])
        return 0, "", ""

    def firewall(self, args):
        if not self.iptables:
            return 4, "", "iptables: Permission denied (you must be root)"
        if args[:2] == ["-v", "-S"]:
            return 0, "".join(f"-A {args[2]} {' '.join(rule)} -c 1 100\n" for rule in self.rules), ""
        op, rule = args[0], args[2:]
        if op == "-C":
            return (0 if rule in self.rules else 1), "", ""
        if op == "-A":
            self.rules.append(rule)
        elif op == "-I":
            self.rules.insert(0, rule)
        elif op == "-D" and rule in self.rules:
            self.rules.remove(rule)
        return 0, "", ""

    def ran(self, *start):
        return [c for c in self.calls if c[:len(start)] == list(start)]


class ValidateRequest(unittest.TestCase):
    def ok(self, **kw):
        return ps.validate_request({"id": "manual-1-testnet", "network": "testnet", **kw}, "testnet")

    def test_defaults_to_auto(self):
        self.assertEqual(self.ok(), {"id": "manual-1-testnet", "network": "testnet", "force": False,
                                     "image": "auto", "tenderdash_image": None})

    def test_allowed_images(self):
        for image in ("dashpay/drive:5.1.0-dev.2", "dashpay/drive:sha-" + SHA, "dashpay/drive@sha256:" + "0" * 64):
            self.assertEqual(self.ok(image=image)["image"], image)
        for image in ("dashpay/tenderdash:2.0.0-dev.3", "dashpay/tenderdash@sha256:" + "0" * 64):
            self.assertEqual(self.ok(tenderdash_image=image)["tenderdash_image"], image)

    def test_refused_images(self):
        for image in ("evil/drive:1", "docker.io/evil/drive:1", "dashpay/drive", "dashpay/drive:1 --privileged",
                      "dashpay/drive:$(id)", "ghcr.io/other/drive:1", "dashpay/dashd:24", "-v/:/host",
                      "dashpay/tenderdash:1.8", "123456789012.dkr.ecr.eu-west-1.amazonaws.com/drive:x", 7, ["x"],
                      "dashpay/drive:", "dashpay/drive@sha256:" + "0" * 63, " dashpay/drive:1"):
            with self.assertRaises(ValueError, msg=repr(image)):
                self.ok(image=image)
        with self.assertRaises(ValueError):
            self.ok(tenderdash_image="dashpay/drive:5")

    def test_only_the_listed_repositories_are_allowed(self):
        # Not "anything dashpay publishes": the repository is one of the list, to the letter.
        self.assertEqual(ps.IMAGE_REPOSITORIES, {"image": ("dashpay/drive",), "tenderdash_image": ("dashpay/tenderdash",)})
        for image in (f"ghcr.io/dashpay/platform/nightly/drive:sha-{SHA}", "ghcr.io/dashpay/drive:1",
                      "ghcr.io/dashpay/anything/at/all:1", "docker.io/dashpay/drive:1", "dashpay/drive-debug:1",
                      "dashpay/drivex:1", "dashpay/drive/x:1", "dashpay/dapi:1", "DASHPAY/drive:1"):
            with self.assertRaises(ValueError, msg=repr(image)):
                self.ok(image=image)
        for image in ("ghcr.io/dashpay/tenderdash:1", "dashpay/tenderdash-debug:1", "dashpay/tenderdashx:1",
                      "dashpay/drive:1", "dashpay/drive-tenderdash:1"):
            with self.assertRaises(ValueError, msg=repr(image)):
                self.ok(tenderdash_image=image)

    def test_refused_envelopes(self):
        for req in ("x", None, {"id": "../x", "network": "testnet"}, {"id": "", "network": "testnet"},
                    {"id": "a" * 65, "network": "testnet"}, {"id": "ok", "network": "mainnet"},
                    {"id": "ok"}, {"id": 5, "network": "testnet"}):
            with self.assertRaises(ValueError, msg=repr(req)):
                ps.validate_request(req, "testnet")

    def test_a_trailing_newline_is_not_let_through(self):
        # "$" matches before a final newline; fullmatch does not.
        for rid in ("abc\n", "abc\r\n", "\nabc", "abc\n\n"):
            with self.assertRaises(ValueError, msg=repr(rid)):
                ps.validate_request({"id": rid, "network": "testnet"}, "testnet")
        for image in ("dashpay/drive:5.1.0\n", "dashpay/drive@sha256:" + "0" * 64 + "\n"):
            with self.assertRaises(ValueError, msg=repr(image)):
                self.ok(image=image)
        with self.assertRaises(ValueError):
            self.ok(tenderdash_image="dashpay/tenderdash:2.0.0\n")
        self.assertEqual(self.ok(image="dashpay/drive:5.1.0")["image"], "dashpay/drive:5.1.0")

    def test_force_must_be_true(self):
        self.assertTrue(self.ok(force=True)["force"])
        self.assertFalse(self.ok(force="yes")["force"])


class Helpers(unittest.TestCase):
    def test_sum_p2p_bytes(self):
        page = "\n".join([
            "# HELP tenderdash_p2p_peer_receive_bytes_total bytes",
            'tenderdash_p2p_peer_receive_bytes_total{chain_id="x",peer_id="a",message_type="b"} 1000',
            'tenderdash_p2p_peer_receive_bytes_total{chain_id="x",peer_id="c",message_type="b"} 2.5e+03',
            'tenderdash_p2p_peer_send_bytes_total{chain_id="x",peer_id="a",message_type="b"} 40',
            # Tenderdash books received messages again as "sent" with no peer: not traffic.
            'tenderdash_p2p_peer_send_bytes_total{chain_id="x",peer_id="",message_type="b"} 3500',
            "tenderdash_p2p_peers 2", "garbage"])
        self.assertEqual(ps.sum_p2p_bytes(page), (3500, 40))

    def test_parse_rule_bytes(self):
        tag = "platform-sync-testnet"
        listing = "\n".join([
            "-N DOCKER-USER",
            "-A DOCKER-USER -s 172.30.25.0/24 ! -d 172.16.0.0/12 -c 454651 27531554 -j REJECT --reject-with icmp-net-prohibited",
            "-A DOCKER-USER -s 172.30.24.0/24 ! -d 172.16.0.0/12 -m comment --comment platform-sync-testnet-out -c 12 3456",
            '-A DOCKER-USER ! -s 172.16.0.0/12 -d 172.30.24.0/24 -m comment --comment "platform-sync-testnet-in" -c 9 7890',
            "-A DOCKER-USER -s 172.30.25.0/24 ! -d 172.16.0.0/12 -m comment --comment platform-sync-mainnet-out -c 1 1"])
        self.assertEqual(ps.parse_rule_bytes(listing, tag), {"internetTx": 3456, "internetRx": 7890})
        self.assertEqual(ps.parse_rule_bytes("-N DOCKER-USER", tag), {})
        rules = ps.counting_rules("172.30.24.0/24", tag)
        self.assertEqual(rules["internetTx"][:4], ["-s", "172.30.24.0/24", "!", "-d"])
        self.assertEqual(rules["internetRx"][-1], tag + "-in")

    def test_rate(self):
        self.assertIsNone(ps.rate([(0, 10)]))
        self.assertEqual(ps.rate([(0, 0), (100, 2000)]), 20)
        # Only the window counts.
        self.assertEqual(ps.rate([(0, 0), (1000, 100), (1300, 3100)], window=600), 10)

    def test_find_fatal(self):
        log = "ok\nE[1] wrong Block.Header.AppHash. Expected AA, got BB module=consensus\nmore"
        self.assertEqual(ps.find_fatal(log),
                         ("AppHash mismatch", "E[1] wrong Block.Header.AppHash. Expected AA, got BB module=consensus"))
        self.assertEqual(ps.find_fatal("CONSENSUS FAILURE")[0], "Tenderdash consensus failure")
        self.assertIsNone(ps.find_fatal("all good\n"))

    def test_sh_timeout_is_a_failure_not_an_exception(self):
        slow = [sys.executable, "-c", "import time; time.sleep(5)"]
        self.assertEqual(ps.sh(slow, check=False, timeout=0.2).returncode, 124)
        with self.assertRaises(RuntimeError):
            ps.sh(slow, timeout=0.2)

    @unittest.skipUnless(hasattr(os, "O_NOFOLLOW") and hasattr(os, "fchmod"), "POSIX only")
    def test_write_json_never_follows_a_planted_link(self):
        with tempfile.TemporaryDirectory() as d:
            victim = os.path.join(d, "victim")
            with open(victim, "w") as f:
                f.write("keep")
            target = os.path.join(d, "spool", "r.json")
            os.mkdir(os.path.dirname(target))
            os.symlink(victim, target)  # the final name is a link: it is replaced, not followed
            ps.write_json(target, {"a": 1}, 0o644)
            self.assertFalse(os.path.islink(target))
            self.assertEqual(ps.read_json(target), {"a": 1})
            with open(victim) as f:
                self.assertEqual(f.read(), "keep")
            self.assertEqual(os.listdir(os.path.dirname(target)), ["r.json"])  # no temporary file left

    def test_merge(self):
        self.assertEqual(ps.merge({"a": {"b": 1, "c": 2}, "d": 3}, {"a": {"b": 9}}), {"a": {"b": 9, "c": 2}, "d": 3})

    def test_registry_host(self):
        self.assertEqual((ps.Registry("dashpay/drive").host, ps.Registry("dashpay/drive").repo),
                         ("registry-1.docker.io", "dashpay/drive"))
        r = ps.Registry("ghcr.io/dashpay/platform/ci/drive")
        self.assertEqual((r.host, r.repo), ("ghcr.io", "dashpay/platform/ci/drive"))


class Auto(unittest.TestCase):
    """What "auto" comes to: the registry's answers are replaced, nothing is asked."""

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.s = make_sync(self.dir.name)
        self.pages, self.asked = {}, []
        self._http, ps.http = ps.http, self.http

    def tearDown(self):
        ps.http = self._http
        self.dir.cleanup()

    def http(self, url, headers=None, timeout=15, method="GET"):
        self.asked.append(url)
        if "/token?" in url:
            return 200, {}, b'{"token": "t"}'
        if "/tags/list" in url:
            tags, link = self.pages[url]
            return 200, ({"Link": link} if link else {}), json.dumps({"name": "dashpay/drive", "tags": tags}).encode()
        if "/manifests/" in url:
            return 200, {}, b'{"layers": [{"size": 100}], "config": {"size": 5}}'
        return 200, {}, b"image: 'dashpay/tenderdash:2.0.0-dev.3',"

    def tags(self, *tags):
        self.pages = {"https://registry-1.docker.io/v2/dashpay/drive/tags/list": (list(tags), None)}

    def test_the_newest_is_the_highest_version_not_the_tag_pushed_last(self):
        # As on 2026-12-26: 5.1.3 was pushed after 5.2.0-dev.1. Nothing in the list says so, and it does not matter.
        self.tags("5.1.2", "5.2.0-dev.1", "5.1.3", "5-dev", "5.2-dev", "latest", "5.2.0-dev.1-debug",
                  "sha-" + SHA, "5.3.0-dev.1\n", "v5.4.0", 7)
        out = self.s.resolve_auto()
        self.assertEqual((out["ref"], out["tag"], out["tenderdash"], out["compressedBytes"]),
                         ("dashpay/drive:5.2.0-dev.1", "5.2.0-dev.1", "dashpay/tenderdash:2.0.0-dev.3", 105))
        self.assertFalse(any("hub.docker.com" in url for url in self.asked))
        for tags, newest in ((("5.1.0-dev.9", "5.1.0-dev.10", "5.1.0-dev.2"), "5.1.0-dev.10"),
                             (("5.1.0-rc.1", "5.1.0-dev.12"), "5.1.0-rc.1"),
                             (("5.1.0", "5.1.0-rc.2", "5.0.9"), "5.1.0"),
                             (("5.9.0", "5.10.0-dev.1"), "5.10.0-dev.1")):
            self.tags(*tags)
            self.assertEqual(self.s.resolve_auto()["tag"], newest)

    def test_no_release_among_the_tags_is_an_error(self):
        self.tags("latest", "5-dev")
        with self.assertRaises(RuntimeError):
            self.s.resolve_auto()

    def test_a_tag_list_in_pages_is_read_to_its_end_and_only_from_its_registry(self):
        first = "https://registry-1.docker.io/v2/dashpay/drive/tags/list"
        second = first + "?last=5.1.0&n=2"
        self.pages = {first: (["5.0.0", "5.1.0"], '</v2/dashpay/drive/tags/list?last=5.1.0&n=2>; rel="next"'),
                      second: (["5.2.0"], None)}
        self.assertEqual(ps.Registry("dashpay/drive").tags(), ["5.0.0", "5.1.0", "5.2.0"])
        self.assertEqual(self.s.resolve_auto()["tag"], "5.2.0")
        self.pages[first] = (["5.0.0"], '<https://elsewhere.example/v2/dashpay/drive/tags/list>; rel="next"')
        with self.assertRaises(RuntimeError):
            ps.Registry("dashpay/drive").tags()
        self.pages[first] = (["5.0.0"], '</v2/dashpay/drive/tags/list>; rel="next"')   # a list that never ends
        with self.assertRaises(RuntimeError):
            ps.Registry("dashpay/drive").tags(pages=3)


@unittest.skipUnless(POSIX, "POSIX only")
class Spool(unittest.TestCase):
    """The request spool as the daemon reads it."""

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.root = self.dir.name
        self.s = make_sync(self.root)
        self.spool = os.path.join(self.root, "spool", "requests")

    def tearDown(self):
        self.dir.cleanup()

    def put(self, name, content):
        path = os.path.join(self.spool, name)
        with open(path, "w") as f:
            f.write(content if isinstance(content, str) else json.dumps(content))
        return path

    def test_the_nightly_files_what_the_command_line_files(self):
        config = os.path.join(self.root, "config.json")
        with open(config, "w") as f:
            json.dump({"root": self.root}, f)
        ids = []
        for extra in ([], ["--nightly"]):
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                ps.main(["--config", config, "request", "--network", "testnet", *extra])
            ids.append(out.getvalue().strip())
        self.assertRegex(ids[0], r"^manual-\d{8}T\d{6}Z-testnet$")
        self.assertRegex(ids[1], r"^nightly-\d{8}T\d{6}Z-testnet$")
        by_hand, nightly = (ps.read_json(os.path.join(self.spool, f"{rid}.json")) for rid in ids)
        self.assertEqual(nightly, {"id": ids[1], "network": "testnet", "force": False, "image": "auto",
                                   "tenderdash_image": None})
        self.assertEqual({**by_hand, "id": None}, {**nightly, "id": None})
        req = self.s.next_request()   # and the daemon takes it
        self.assertEqual((req["id"], req["image"]), (ids[0], "auto"))

    def test_a_request_somebody_else_wrote_is_dropped(self):
        path = self.put("x.json", {"id": "x", "network": "testnet"})
        mine, ps.os.geteuid = ps.os.geteuid, lambda: os.stat(path).st_uid + 1
        try:
            self.assertIsNone(self.s.next_request())
        finally:
            ps.os.geteuid = mine
        self.assertEqual(os.listdir(self.spool), [])
        self.put("x.json", {"id": "x", "network": "testnet"})
        self.assertEqual(self.s.next_request()["id"], "x")

    def test_a_refused_request_gets_a_result_only_under_a_clean_id(self):
        self.put("a.json", {"id": "abc\n", "network": "testnet"})
        self.put("b.json", {"id": "b", "network": "testnet", "image": "ghcr.io/dashpay/platform/drive:1"})
        self.assertIsNone(self.s.next_request())
        self.assertEqual(os.listdir(self.spool), [])
        results = os.path.join(self.root, "spool", "status", "results")
        self.assertEqual(os.listdir(results), ["b.json"])
        self.assertEqual(ps.read_json(os.path.join(results, "b.json"))["result"], "refused")

    # ---- the spool survives whatever is put in it -------------------------
    def age(self, path, days):
        t = time.time() - days * 86400
        os.utime(path, (t, t), follow_symlinks=False)

    @unittest.skipUnless(os.path.isdir("/proc/self/fd"), "needs /proc")
    def test_a_directory_named_like_a_request_is_removed_and_no_descriptor_is_left_open(self):
        for i in range(20):
            os.makedirs(os.path.join(self.spool, f"d{i}.json", "sub"))
        self.put("z.json", {"id": "z", "network": "testnet"})
        before = len(os.listdir("/proc/self/fd"))
        self.assertEqual(self.s.next_request()["id"], "z")   # the request behind them is still found
        self.assertEqual(len(os.listdir("/proc/self/fd")), before)
        self.assertEqual(os.listdir(self.spool), ["z.json"])

    def test_json_nested_too_deep_is_dropped_whatever_its_date(self):
        deep = self.put("a.json", "[" * 4096)
        self.age(deep, -3650)                                 # dated ten years ahead: age alone would never remove it
        self.put("b.json", {"id": "b", "network": "testnet"})
        self.assertEqual(self.s.next_request()["id"], "b")    # no RecursionError out of it
        self.assertEqual(os.listdir(self.spool), ["b.json"])

    def test_an_error_of_any_kind_costs_one_entry_not_the_tick(self):
        self.put("a.json", {"id": "a", "network": "testnet"})
        self.put("b.json", {"id": "b", "network": "testnet"})
        real = ps.json.loads

        def loads(raw, **kw):
            if b'"a"' in (raw if isinstance(raw, bytes) else raw.encode()):
                raise RecursionError("maximum recursion depth exceeded")
            return real(raw, **kw)
        ps.json.loads = loads
        try:
            self.assertEqual(self.s.next_request()["id"], "b")
        finally:
            ps.json.loads = real
        self.assertEqual(os.listdir(self.spool), ["b.json"])
        # The same for the check of what a request asks for.
        self.put("c.json", {"id": "c", "network": "testnet"})
        real_validate, ps.validate_request = ps.validate_request, lambda req, net: 1 / 0
        try:
            self.assertIsNone(self.s.next_request())
        finally:
            ps.validate_request = real_validate
        self.assertEqual(os.listdir(self.spool), [])
        refused = ps.read_json(os.path.join(self.root, "spool", "status", "results", "c.json"))
        self.assertEqual((refused["result"], refused["reason"]), ("refused", "the request could not be checked"))

    def test_a_fifo_and_a_link_are_removed_without_reading_them(self):
        os.mkfifo(os.path.join(self.spool, "fifo.json"))      # opening one for reading would block
        victim = os.path.join(self.root, "victim.json")
        with open(victim, "w") as f:
            json.dump({"id": "v", "network": "testnet"}, f)
        os.symlink(victim, os.path.join(self.spool, "link.json"))
        self.assertIsNone(self.s.next_request())
        self.assertEqual(os.listdir(self.spool), [])
        self.assertTrue(os.path.exists(victim))

    def test_the_sweep_removes_what_is_old_and_what_is_not_a_file(self):
        for i in range(63):                                   # all but one of the spool's 64 files
            os.makedirs(os.path.join(self.spool, f"dir{i}", "sub") if i % 2 else os.path.join(self.spool, f"dir{i}"))
        os.mkfifo(os.path.join(self.spool, "fifo"))
        victim = os.path.join(self.root, "victim")
        os.mkdir(victim)
        os.symlink(victim, os.path.join(self.spool, "link"))
        self.age(self.put("old.json", "{}"), 2)
        self.age(self.put("ahead.json", "{}"), -2)
        self.age(self.put("ahead-a-little.json", "{}"), -0.5)
        self.put("fresh.json", "{}")
        self.put("fresh.json.0123456789abcdef.tmp", "{")      # a request that is being written
        results = os.path.join(self.root, "spool", "status", "results")
        for name, days in (("week.json", 8), ("yesterday.json", 1)):
            with open(os.path.join(results, name), "w") as f:
                f.write("{}")
            self.age(os.path.join(results, name), days)
        os.mkdir(os.path.join(results, "dir"))
        self.s.sweep_spool()
        self.assertEqual(sorted(os.listdir(self.spool)),
                         ["ahead-a-little.json", "fresh.json", "fresh.json.0123456789abcdef.tmp"])
        self.assertEqual(os.listdir(results), ["yesterday.json"])
        self.assertTrue(os.path.isdir(victim))                # the link went, not what it pointed at

    def test_the_sweep_goes_on_past_an_entry_it_cannot_look_at(self):
        for name in ("a-bad", "b-gone", "c-old.json"):
            self.age(self.put(name, "{}"), 2)
        real = os.lstat

        def lstat(path, *a, **kw):
            if os.path.basename(str(path)) == "a-bad":
                raise RuntimeError("not an OSError")
            if os.path.basename(str(path)) == "b-gone":
                raise FileNotFoundError(path)
            return real(path, *a, **kw)
        ps.os.lstat = lstat
        try:
            self.s.sweep_spool()
        finally:
            ps.os.lstat = real
        self.assertEqual(sorted(os.listdir(self.spool)), ["a-bad", "b-gone"])
        self.s.requests = os.path.join(self.root, "no-such-directory")
        self.s.sweep_spool()                                  # a missing directory is not an error either


@unittest.skipUnless(POSIX, "POSIX only")
class OnHost(unittest.TestCase):
    """A daemon whose Docker is a Host, on a node that is ready for a replay."""

    SUBNETS = {"testnet": "172.30.24.0/24", "mainnet": "172.30.25.0/24"}

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.host = Host()
        self._sh, ps.sh = ps.sh, self.host
        self.host.registry = {"dashpay/drive:1": "sha256:" + "d" * 64, "dashpay/tenderdash:1": "sha256:" + "e" * 64}
        # The fence as platform-sync-firewall.service leaves it.
        self.host.rules = [r for net, subnet in self.SUBNETS.items() for r in ps.isolation_rules(net, subnet)]
        self._ismount, ps.os.path.ismount = os.path.ismount, lambda path: True
        self.s = self.node("testnet")

    def node(self, network):
        """A daemon with what start_run wants before it looks at images: the filesystems mounted, room, Core synced."""
        s = make_sync(self.dir.name, network, self.SUBNETS[network])
        s.disk = lambda: {"freeGiB": 100}
        s.inspect = lambda service: {"status": "running", "image_id": None} if service == "core" else None
        s.core_ready = lambda: (True, 1)
        s.counters = lambda: {}   # no Tenderdash to ask for its metrics
        return s

    def tearDown(self):
        ps.sh, ps.os.path.ismount = self._sh, self._ismount
        self.dir.cleanup()

    def ask(self, rid, image="dashpay/drive:1", tenderdash="dashpay/tenderdash:1", s=None):
        s = s or self.s
        s.start_run(ps.validate_request({"id": rid, "network": s.net, "image": image,
                                         "tenderdash_image": tenderdash}, s.net))
        return ps.read_json(os.path.join(self.dir.name, "spool", "status", "results", f"{rid}.json"))


class Images(OnHost):
    """What a request leaves behind in Docker."""

    def test_an_image_is_written_down_as_soon_as_it_is_pulled(self):
        image_id, _, downloaded, _ = self.s.pull("dashpay/drive:1")
        self.assertTrue(downloaded)
        self.assertEqual(self.s.state["pulled"], [image_id])
        self.assertEqual(ps.read_json(self.s.state_file)["pulled"], [image_id])   # on disk too, before anything else
        self.assertEqual(self.s.pull("dashpay/drive:1"), (image_id, {}, False, []))
        self.assertEqual(self.s.state["pulled"], [image_id])

    def test_a_run_records_the_digests_it_pulled(self):
        drive, td = "dashpay/drive@sha256:" + "1" * 64, "dashpay/tenderdash@sha256:" + "2" * 64
        self.host.digests = {self.host.registry["dashpay/drive:1"]: [drive],
                             self.host.registry["dashpay/tenderdash:1"]: [td]}
        self.assertIsNone(self.ask("r7"))                 # no result yet: the replay has started
        run = self.s.state["run"]
        self.assertEqual((self.s.state["phase"], run["image"]["ref"], run["image"]["repoDigests"]),
                         ("syncing", "dashpay/drive:1", [drive]))
        self.assertEqual(run["tenderdashImageRepoDigests"], [td])
        self.s.finish("passed")
        self.assertEqual(self.s.state["last_passed"]["image"]["repoDigests"], [drive])
        self.assertEqual(self.s.state["last_passed"]["tenderdashImageRepoDigests"], [td])

    def test_a_failed_second_pull_leaves_no_image_behind(self):
        res = self.ask("r1", tenderdash="dashpay/tenderdash:absent")
        self.assertEqual(res["result"], "failed")
        self.assertIn("dashpay/tenderdash:absent", res["reason"])
        self.assertEqual(len(self.host.ran("docker", "pull")), 2)
        self.assertEqual(self.host.images, {})            # the Drive image that was pulled is gone again
        self.assertEqual(self.s.state["pulled"], [])
        self.assertEqual(self.s.state["phase"], "idle")   # and the node was not touched
        self.assertEqual(self.host.ran("docker", "compose"), [])

    def test_asking_again_and_again_does_not_pile_images_up(self):
        for i in range(5):
            self.host.registry[f"dashpay/drive:{i}"] = "sha256:" + str(i) * 64
            self.ask(f"r{i}", image=f"dashpay/drive:{i}", tenderdash="dashpay/tenderdash:absent")
        self.assertEqual(self.host.images, {})

    def test_an_image_a_container_uses_is_kept_until_nothing_uses_it(self):
        image_id = self.s.pull("dashpay/drive:1")[0]
        self.host.containers["c1"] = image_id
        self.s.reject({"id": "r2", "network": "testnet"}, "refused", "on hold: looking")
        self.assertEqual((self.host.images, self.s.state["pulled"]), ({"dashpay/drive:1": image_id}, [image_id]))
        del self.host.containers["c1"]
        self.s.reject({"id": "r3", "network": "testnet"}, "refused", "on hold: looking")
        self.assertEqual((self.host.images, self.s.state["pulled"]), ({}, []))

    def test_an_image_that_was_on_the_host_before_is_not_removed(self):
        self.host.images["dashpay/drive:1"] = self.host.registry["dashpay/drive:1"]
        self.assertEqual(self.ask("r4", tenderdash="dashpay/tenderdash:absent")["result"], "failed")
        self.assertEqual(self.host.images, {"dashpay/drive:1": self.host.registry["dashpay/drive:1"]})

    def test_a_docker_that_does_not_answer_does_not_keep_the_result_back(self):
        def gone(cmd, check=True, timeout=600, **kw):
            raise RuntimeError("Cannot connect to the Docker daemon")
        ps.sh = gone
        self.s.reject({"id": "r5", "network": "testnet"}, "failed", "x")
        self.assertEqual(self.s.state["last_request"]["id"], "r5")

    def test_a_result_says_what_was_asked_for(self):
        # release_watch.answers compares these with what it asked for.
        res = self.ask("r6", tenderdash="dashpay/tenderdash:absent")
        self.assertEqual((res["id"], res["network"], res["requestedImage"], res["requestedTenderdashImage"]),
                         ("r6", "testnet", "dashpay/drive:1", "dashpay/tenderdash:absent"))
        self.assertGreaterEqual(ps.parse_iso(res["finishedAt"]), ps.parse_iso(res["requestedAt"]))


def firewall_unit():
    """The firewall unit: beside the tests in the repository, where systemd has it on a host."""
    for path in (os.path.join(HERE, "systemd", "platform-sync-firewall.service"),
                 "/etc/systemd/system/platform-sync-firewall.service"):
        if os.path.exists(path):
            return path
    return None


def unit_rules(which):
    """What the firewall unit has iptables do on start (ExecStart) or stop (ExecStop).

    Its own shell command is run, with the subnets of its Environment line and with an
    iptables that only writes down how it was called and finds no rule already there.
    Returns (the unit's environment, the operations, the rules they were for).
    """
    with open(firewall_unit()) as f:
        text = f.read()
    env = dict(kv.split("=", 1) for kv in re.search(r"^Environment=(.*)$", text, re.M).group(1).split())
    script = re.search(r"^%s=/bin/sh -c '(.*)'$" % which, text, re.M).group(1)
    stub = 'iptables() { printf "%s\\n" "$*"; case " $* " in *" -C "*) return 1;; esac; }; '
    out = subprocess.run(["/bin/sh", "-c", stub + script], env={**env, "PATH": os.environ.get("PATH", "/usr/bin:/bin")},
                         capture_output=True, text=True, check=True).stdout
    calls = [line.split() for line in out.splitlines()]
    assert all(c[:2] == ["-w", "5"] and c[3] == "DOCKER-USER" for c in calls), calls
    return env, [c[2] for c in calls], [c[4:] for c in calls if c[2] != "-C"]


class Fence(OnHost):
    """The REJECT rules around a stack: the unit's and the daemon's are the same, they are
    kept in place, and no replay starts without them."""

    def every_rule(self, env):
        return ps.isolation_rules("mainnet", env["MAINNET_SUBNET"]) + ps.isolation_rules("testnet", env["TESTNET_SUBNET"])

    def test_what_fences_which_stack(self):
        reject = ["-j", "REJECT", "--reject-with", "icmp-net-prohibited"]
        self.assertEqual(ps.isolation_rules("mainnet", "172.30.25.0/24"),
                         [["-s", "172.30.25.0/24", "!", "-d", "172.16.0.0/12", *reject]])
        # testnet keeps the internet and Docker's range; these four it does not get to,
        # except on port 53, where the host's resolver is asked.
        fenced = ps.isolation_rules("testnet", "172.30.24.0/24")
        self.assertEqual(fenced,
                         [["-s", "172.30.24.0/24", "-d", d, *match, *reject]
                          for d in ("10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "192.168.0.0/16")
                          for match in (["-p", "tcp", "!", "--dport", "53"], ["-p", "udp", "!", "--dport", "53"], ["-p", "icmp"])])
        # No rule of the fence matches a lookup, whatever order the rules stand in.
        self.assertFalse([r for r in fenced if "--dport" not in r and r[r.index("-p") + 1] in ("tcp", "udp")])

    @unittest.skipUnless(os.path.exists("/bin/sh") and firewall_unit(), "needs /bin/sh and the unit file")
    def test_the_unit_adds_the_very_rules_the_daemon_looks_for(self):
        env, ops, added = unit_rules("ExecStart")
        self.assertEqual(sorted(added), sorted(self.every_rule(env)))
        self.assertEqual(ops, ["-C", "-I"] * len(added))          # looked for first, inserted when absent
        env, ops, removed = unit_rules("ExecStop")
        self.assertEqual((sorted(removed), set(ops)), (sorted(self.every_rule(env)), {"-D"}))
        self.assertEqual(env, {"TESTNET_SUBNET": self.SUBNETS["testnet"], "MAINNET_SUBNET": self.SUBNETS["mainnet"]})
        # And the subnets are the ones install.sh gives the two stacks (it is not copied to a host).
        if os.path.exists(os.path.join(HERE, "install.sh")):
            with open(os.path.join(HERE, "install.sh")) as f:
                self.assertEqual(dict(re.findall(r"^(TESTNET_SUBNET|MAINNET_SUBNET)=(\S+)$", f.read(), re.M)), env)

    def test_an_emptied_chain_gets_the_rejects_back_in_front_of_the_counting_rules(self):
        for network in ("testnet", "mainnet"):
            s, rejects = self.node(network), ps.isolation_rules(network, self.SUBNETS[network])
            self.host.rules = []                              # a firewall reload, or a boot at which the unit lost
            s.internet_counters()
            self.assertEqual(sorted(self.host.rules[:len(rejects)]), sorted(rejects), network)
            self.assertEqual(len(self.host.rules), len(rejects) + 2, network)   # then the two counting rules
            self.assertTrue(s.isolated)
            s.internet_counters()
            self.assertEqual(len(self.host.rules), len(rejects) + 2, network)   # nothing is added twice

    def test_a_mainnet_replay_starts_only_with_its_reject_in_place(self):
        m = self.node("mainnet")
        reject = ps.isolation_rules("mainnet", self.SUBNETS["mainnet"])[0]
        self.host.rules = []
        self.assertIsNone(self.ask("m1", s=m))                # no result: it has started
        self.assertEqual(m.state["phase"], "syncing")
        self.assertIn(reject, self.host.rules)
        put_back = self.host.calls.index(["iptables", "-w", "5", "-I", "DOCKER-USER", *reject])
        first_touch = min(i for i, c in enumerate(self.host.calls) if c[:2] in (["docker", "pull"], ["docker", "compose"]))
        self.assertLess(put_back, first_touch)                # before an image was pulled or a container touched

    def test_no_replay_while_the_rules_are_absent_and_cannot_be_put_back(self):
        for network in ("mainnet", "testnet"):
            s = self.node(network)
            self.host.rules, self.host.iptables, self.host.calls = [], False, []
            res = self.ask(f"{network}-1", s=s)
            self.assertEqual(res["result"], "failed", network)
            self.assertIn("firewall rules that fence this stack", res["reason"])
            self.assertEqual(self.host.ran("docker", "pull") + self.host.ran("docker", "compose"), [])
            self.assertEqual(s.state["phase"], "idle")
            self.host.iptables = True                         # the unit is restarted, or iptables works again
            self.assertIsNone(self.ask(f"{network}-2", s=s))
            self.assertEqual(s.state["phase"], "syncing")

    def test_one_rule_of_the_fence_missing_is_put_back(self):
        whole = len(self.host.rules)                          # mainnet's one and testnet's twelve
        self.assertEqual(whole, 1 + 3 * len(ps.FENCED_RANGES))
        missing = self.host.rules.pop(2)                      # one of testnet's
        self.assertIn(missing, ps.isolation_rules("testnet", self.SUBNETS["testnet"]))
        self.assertTrue(self.s.isolate())
        self.assertEqual(self.host.rules[0], missing)
        self.assertEqual(len(self.host.rules), whole)

    def test_the_fence_is_looked_after_while_the_node_is_idle(self):
        self.host.rules = []
        self.s.tick()                                         # idle: no counters are read, the fence is still seen to
        self.assertEqual(sorted(self.host.rules), sorted(ps.isolation_rules("testnet", self.SUBNETS["testnet"])))

    def test_no_iptables_at_all_is_a_fence_that_is_not_there(self):
        def no_binary(cmd, check=True, timeout=600, **kw):
            raise FileNotFoundError(cmd[0])
        ps.sh = no_binary
        self.assertFalse(self.s.isolate())


if __name__ == "__main__":
    unittest.main()
