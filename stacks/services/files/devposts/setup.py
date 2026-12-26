#!/usr/bin/env python3
"""First-run setup of Ghost on the devposts host. Run by devposts-bootstrap.

On a site that has no owner yet: makes the owner, makes the custom
integration whose Admin API key publishes posts, applies the settings in
/etc/devposts/setup.json, and hands the owner's password and the key to
whoever built the host. On a site that has an owner it does nothing.

It talks to Ghost on loopback, before Caddy is started: a Ghost without an
owner gives itself to the first visitor of /ghost.

The hand-over: the two values are written to a file on the data volume that
only root can read, and to Parameter Store as SecureString parameters under
/devposts/handoff/. The host can write those and is not meant to keep them:
the person who collects them deletes both. Nothing here prints a secret.
"""
import http.client
import json
import os
import secrets
import subprocess
import sys
import time

CONF = "/etc/devposts/setup.json"
HOST_ENV = "/etc/devposts/host.env"
HANDOFF = "/srv/devposts/deploy/handoff.json"
ADMIN = "/ghost/api/admin"


def host_env():
    env = {}
    with open(HOST_ENV, encoding="utf-8") as f:
        for line in f:
            if "=" in line and not line.startswith("#"):
                k, v = line.rstrip("\n").split("=", 1)
                env[k] = v
    return env


ENV = host_env()
NAME = ENV["DEVPOSTS_HOSTNAME"]


def call(method, path, body=None, cookie=None):
    """One request to Ghost on loopback, as Caddy would pass it on."""
    headers = {"Host": NAME, "X-Forwarded-Proto": "https", "X-Forwarded-For": "127.0.0.1",
               "Origin": "https://" + NAME, "Accept": "application/json"}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    if cookie:
        headers["Cookie"] = cookie
    c = http.client.HTTPConnection("127.0.0.1", 2368, timeout=120)
    try:
        c.request(method, ADMIN + path, body=data, headers=headers)
        r = c.getresponse()
        raw = r.read()
        try:
            parsed = json.loads(raw) if raw else None
        except ValueError:
            parsed = None
        return r.status, parsed, r.getheader("Set-Cookie")
    finally:
        c.close()


def errors(parsed):
    """Ghost's error messages, which never hold what was sent."""
    if isinstance(parsed, dict):
        return "; ".join("%s (%s)" % (e.get("message"), e.get("type")) for e in parsed.get("errors", []))[:400]
    return ""


def wait_for_ghost():
    """A first start runs the database migrations: minutes on a small host."""
    last = None
    for _ in range(180):
        try:
            status, parsed, _ = call("GET", "/authentication/setup/")
            if status == 200 and parsed and "setup" in parsed:
                return bool(parsed["setup"][0]["status"])
            last = "HTTP %s" % status
        except (OSError, http.client.HTTPException) as e:
            last = str(e)[:100]
        time.sleep(5)
    sys.exit("Ghost did not answer on loopback in 15 minutes (%s)" % last)


def put_parameter(name, value):
    """SecureString in Parameter Store. The value goes in a root-only file, not on a command line."""
    path = "/run/devposts-handoff-param.json"
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump({"Name": "/devposts/handoff/" + name, "Value": value, "Type": "SecureString",
                       "Overwrite": True}, f)
        r = subprocess.run(["/snap/bin/aws", "ssm", "put-parameter", "--region", ENV["DEVPOSTS_REGION"],
                            "--cli-input-json", "file://" + path, "--query", "Version", "--output", "text"],
                           capture_output=True, text=True)
        return r.returncode == 0, r.stderr.strip()[:300]
    finally:
        os.remove(path)


def hand_over(handoff):
    failed = False
    for name in ("owner_password", "admin_api_key"):
        ok, err = put_parameter(name.replace("_", "-"), handoff[name])
        print("hand-over /devposts/handoff/%s: %s" % (name.replace("_", "-"), "written" if ok else "NOT written: " + err))
        failed = failed or not ok
    if failed:
        print("the values are still in %s on this host (root only)" % HANDOFF)


def main():
    with open(CONF, encoding="utf-8") as f:
        conf = json.load(f)

    # handoff.json is there from the moment the owner exists until somebody
    # has collected the credentials. With it, a setup that was cut short is
    # taken up where it stopped; without it, a site with an owner is left
    # alone.
    handoff = None
    if os.path.exists(HANDOFF):
        with open(HANDOFF, encoding="utf-8") as f:
            handoff = json.load(f)

    if wait_for_ghost():
        if handoff is None:
            print("Ghost has an owner already: nothing to set up")
            return 0
        if "admin_api_key" in handoff:
            print("the setup was finished before; its credentials were not collected yet")
            hand_over(handoff)
            return 0
        print("Ghost has an owner and the setup was cut short: taking it up again")
        password = handoff["owner_password"]
    else:
        password = secrets.token_urlsafe(24)
        status, parsed, _ = call("POST", "/authentication/setup/", {"setup": [{
            "name": conf["owner_name"], "email": conf["owner_email"], "password": password,
            "blogTitle": conf["title"]}]})
        if status not in (200, 201):
            sys.exit("making the owner: HTTP %s %s" % (status, errors(parsed)))
        print("owner made: %s <%s>" % (conf["owner_name"], conf["owner_email"]))

        # From here on the password exists nowhere else, so it is saved
        # before anything that can fail.
        handoff = {"url": "https://" + NAME, "owner_email": conf["owner_email"], "owner_password": password}
        fd = os.open(HANDOFF, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(handoff, f)

    status, parsed, set_cookie = call("POST", "/session/", {"username": conf["owner_email"], "password": password})
    if status not in (200, 201) or not set_cookie:
        sys.exit("signing in as the owner: HTTP %s %s" % (status, errors(parsed)))
    cookie = set_cookie.split(";", 1)[0]

    status, parsed, _ = call("POST", "/integrations/?include=api_keys",
                             {"integrations": [{"name": conf["integration_name"]}]}, cookie)
    if status not in (200, 201):
        sys.exit("making the integration: HTTP %s %s" % (status, errors(parsed)))
    keys = [k for k in parsed["integrations"][0]["api_keys"] if k["type"] == "admin"]
    if len(keys) != 1:
        sys.exit("the new integration has %d admin keys" % len(keys))
    # Ghost 6 gives an admin key's secret as "<id>:<secret>", which is the
    # Admin API key as a client needs it; older versions gave the secret alone.
    secret = keys[0]["secret"]
    handoff["admin_api_key"] = secret if ":" in secret else "%s:%s" % (keys[0]["id"], secret)
    handoff["admin_api_url"] = "https://%s%s/" % (NAME, ADMIN)
    handoff["integration"] = conf["integration_name"]
    with open(HANDOFF, "w", encoding="utf-8") as f:
        json.dump(handoff, f)
    print("integration made: %s" % conf["integration_name"])

    # One at a time, so a setting this Ghost version does not know costs
    # that setting only.
    for key, value in conf.get("settings", {}).items():
        status, parsed, _ = call("PUT", "/settings/", {"settings": [{"key": key, "value": value}]}, cookie)
        print("setting %s: %s" % (key, "set" if status == 200 else "NOT set, HTTP %s %s" % (status, errors(parsed))))

    call("DELETE", "/session/", None, cookie)

    hand_over(handoff)
    return 0


if __name__ == "__main__":
    sys.exit(main())
