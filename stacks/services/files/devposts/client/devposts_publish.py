#!/usr/bin/env python3
"""Publish a post on devposts.dash.org through Ghost's Admin API. Standard library only.

    export DEVPOSTS_ADMIN_API_KEY='<id>:<secret>'      # the integration's Admin API key

    devposts_publish.py post --title "Title" --html-file post.html [--status published|draft]
                             [--tags "Platform,Release"] [--excerpt "One line"] [--slug my-post]
                             [--author someone@dash.org] [--feature-image https://...]
    devposts_publish.py update <post id> [--title ...] [--html-file ...] [--status ...] [--tags ...]
    devposts_publish.py list [--limit 15]
    devposts_publish.py get <post id>
    devposts_publish.py delete <post id>
    devposts_publish.py upload-image picture.png        # prints the URL to use in a post

--status defaults to draft: a draft is visible in Ghost's admin only. `post` prints the post's id,
status and URL as JSON.

The HTML is the body only (no <html>, no <h1> for the title). Ghost converts it to its own format;
keep to ordinary block elements (p, h2, h3, ul, ol, blockquote, pre > code, img, figure, table, hr).
For HTML that must be kept exactly as written, wrap it:
    <!--kg-card-begin: html--> ... <!--kg-card-end: html-->

The key is read from the environment and never printed. The site: DEVPOSTS_URL (default
https://devposts.dash.org).
"""
import argparse
import base64
import hashlib
import hmac
import json
import mimetypes
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

SITE = os.environ.get("DEVPOSTS_URL", "https://devposts.dash.org").rstrip("/")
API = SITE + "/ghost/api/admin"


def b64url(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def token():
    """A five-minute JWT signed with the Admin API key (HS256, key id in the header, audience /admin/)."""
    key = os.environ.get("DEVPOSTS_ADMIN_API_KEY", "").strip()
    if key.count(":") != 1:
        sys.exit("set DEVPOSTS_ADMIN_API_KEY to the integration's Admin API key, <id>:<secret>")
    key_id, secret = key.split(":")
    now = int(time.time())
    head = b64url(json.dumps({"alg": "HS256", "typ": "JWT", "kid": key_id}, separators=(",", ":")).encode())
    body = b64url(json.dumps({"iat": now, "exp": now + 300, "aud": "/admin/"}, separators=(",", ":")).encode())
    sig = hmac.new(bytes.fromhex(secret), ("%s.%s" % (head, body)).encode(), hashlib.sha256).digest()
    return "%s.%s.%s" % (head, body, b64url(sig))


def call(method, path, body=None, raw=None, content_type="application/json"):
    data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
    req = urllib.request.Request(API + path, data=data, method=method, headers={
        "Authorization": "Ghost " + token(), "Accept-Version": "v6.0", "Accept": "application/json",
        "User-Agent": "devposts-publish/1.0"})
    if data is not None:
        req.add_header("Content-Type", content_type)
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            text = r.read()
            return r.status, (json.loads(text) if text else None)
    except urllib.error.HTTPError as e:
        text = e.read()
        try:
            parsed = json.loads(text)
        except ValueError:
            parsed = {"errors": [{"message": text[:300].decode("utf-8", "replace")}]}
        return e.code, parsed


def fail(what, status, parsed):
    msgs = "; ".join("%s %s" % (e.get("message", ""), e.get("context") or "") for e in (parsed or {}).get("errors", []))
    sys.exit("%s: HTTP %s %s" % (what, status, msgs.strip()))


def brief(p):
    return {"id": p["id"], "title": p["title"], "status": p["status"], "url": p["url"],
            "published_at": p.get("published_at"), "updated_at": p["updated_at"],
            "authors": [a["name"] for a in p.get("authors", [])], "tags": [t["name"] for t in p.get("tags", [])]}


def fields(a):
    post = {}
    if a.title:
        post["title"] = a.title
    if a.html_file:
        with open(a.html_file, encoding="utf-8") as f:
            post["html"] = f.read()
    if a.status:
        post["status"] = a.status
    if a.tags is not None:
        post["tags"] = [{"name": t.strip()} for t in a.tags.split(",") if t.strip()]
    if a.excerpt:
        post["custom_excerpt"] = a.excerpt
    if a.slug:
        post["slug"] = a.slug
    if a.author:
        post["authors"] = [{"email": a.author}]
    if a.feature_image:
        post["feature_image"] = a.feature_image
    return post


def main(argv=None):
    p = argparse.ArgumentParser(description="Publish on devposts.dash.org through Ghost's Admin API.")
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("post", "update"):
        c = sub.add_parser(name)
        if name == "update":
            c.add_argument("id")
        c.add_argument("--title", required=name == "post")
        c.add_argument("--html-file", required=name == "post")
        c.add_argument("--status", choices=("draft", "published"), default="draft" if name == "post" else None)
        c.add_argument("--tags")
        c.add_argument("--excerpt")
        c.add_argument("--slug")
        c.add_argument("--author")
        c.add_argument("--feature-image")
    c = sub.add_parser("list")
    c.add_argument("--limit", type=int, default=15)
    for name in ("get", "delete"):
        sub.add_parser(name).add_argument("id")
    sub.add_parser("upload-image").add_argument("file")
    a = p.parse_args(argv)

    if a.cmd == "post":
        status, d = call("POST", "/posts/?source=html", {"posts": [fields(a)]})
        if status != 201:
            fail("creating the post", status, d)
        print(json.dumps(brief(d["posts"][0]), indent=1))
    elif a.cmd == "update":
        # Ghost refuses an update that does not carry the post's current updated_at.
        status, d = call("GET", "/posts/%s/" % a.id)
        if status != 200:
            fail("reading the post", status, d)
        post = fields(a)
        post["updated_at"] = d["posts"][0]["updated_at"]
        status, d = call("PUT", "/posts/%s/?source=html" % a.id, {"posts": [post]})
        if status != 200:
            fail("updating the post", status, d)
        print(json.dumps(brief(d["posts"][0]), indent=1))
    elif a.cmd == "list":
        status, d = call("GET", "/posts/?limit=%d&order=updated_at%%20desc&include=tags,authors" % a.limit)
        if status != 200:
            fail("listing posts", status, d)
        print(json.dumps([brief(x) for x in d["posts"]], indent=1))
    elif a.cmd == "get":
        status, d = call("GET", "/posts/%s/?formats=html&include=tags,authors" % a.id)
        if status != 200:
            fail("reading the post", status, d)
        out = brief(d["posts"][0])
        out["html"] = d["posts"][0].get("html")
        print(json.dumps(out, indent=1))
    elif a.cmd == "delete":
        status, d = call("DELETE", "/posts/%s/" % a.id)
        if status != 204:
            fail("deleting the post", status, d)
        print("deleted", a.id)
    else:
        name = os.path.basename(a.file)
        # A fixed table first: what mimetypes answers depends on the machine.
        kinds = {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".gif": "image/gif",
                 ".webp": "image/webp", ".svg": "image/svg+xml", ".ico": "image/x-icon"}
        kind = (kinds.get(os.path.splitext(name)[1].lower()) or mimetypes.guess_type(name)[0]
                or "application/octet-stream")
        boundary = uuid.uuid4().hex
        with open(a.file, "rb") as f:
            content = f.read()
        raw = (("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"%s\"\r\nContent-Type: %s\r\n\r\n"
                % (boundary, name.replace('"', ""), kind)).encode() + content + ("\r\n--%s--\r\n" % boundary).encode())
        status, d = call("POST", "/images/upload/", raw=raw, content_type="multipart/form-data; boundary=" + boundary)
        if status != 201:
            fail("uploading the image", status, d)
        print(d["images"][0]["url"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
