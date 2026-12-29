# services

The `dash-services` VPC, the `services.dash.org` zone, the PR Hygiene
service (#90) and, on the same host, the decisions service; and the
developers' blog `devposts.dash.org` on a host of its own.

## PR Hygiene service

`https://pr-hygiene.services.dash.org`. The code and its operating notes are
in [`dashpay/stale_prs_are_bad`, `service/`](https://github.com/dashpay/stale_prs_are_bad/tree/master/service).

One ARM64 instance runs the service's container behind nginx. SQLite is on
its own volume. The instance has no SSH open; use Session Manager.

### What is where on the host

| Path | What |
|---|---|
| `/srv/pr-hygiene/` | The data volume. Survives the instance |
| `/srv/pr-hygiene/data/` | The database (`/data` in the container) |
| `/srv/pr-hygiene/deploy/image` | The last image that became ready, by digest: what runs, what a rollback returns to, what a new host starts |
| `/srv/pr-hygiene/letsencrypt/` | The TLS certificate (`/etc/letsencrypt` links here) |
| `/etc/pr-hygiene/` | Compose file, nginx configuration, `host.env` |
| `/usr/local/sbin/pr-hygiene-*` | `bootstrap`, `deploy`, `tls`, `backup` |

The host's configuration is delivered at first boot and applied by
`pr-hygiene-bootstrap.service`, which retries until it has succeeded once
(`journalctl -u pr-hygiene-bootstrap`). Changing it in
`modules/pr-hygiene/` replaces the instance: the new one mounts the same
volume, keeps the address and the certificate, and starts the same image.
That costs a few minutes of downtime.

### Deploys

A job in the service's repository builds the image from `master`, pushes it
to the ECR repository here, and runs the SSM document `pr-hygiene-deploy`
with the image's digest. The host pulls that digest, restarts the container,
waits for `/readyz`, and goes back to the previous image if it does not come
up. The job's role can push to that one repository and run that one document;
it has no shell on the host.

The repository needs, once:

- an environment named `production`, restricted to the `master` branch. That
  restriction is what stops other branches from deploying: the role trusts
  `repo:dashpay/stale_prs_are_bad:environment:production`;
- the variable `PR_HYGIENE_DEPLOY_ROLE_ARN` (output `deploy_role_arn`);
- the variable `PR_HYGIENE_SERVICE_URL` (output `url`), to start posting data.

### Backups

`pr-hygiene-backup.timer` runs daily at 03:17 UTC: `VACUUM INTO`, an
integrity check, then `s3://pr-hygiene-backups-854439639386/daily/`. The
bucket deletes each copy after 90 days. A backup still holds what an opt-out
or an account deletion removed from the live database, so that expiry is
part of the service's privacy promise (its README allows 13 months at most).

To restore: stop the container, put the unpacked copy in place as
`/srv/pr-hygiene/data/pr-hygiene.sqlite3` owned by uid 65532, remove any
`-wal` and `-shm` files beside it, and start the container.

### The proxy

`modules/pr-hygiene/files/nginx-*.conf.tftpl` implement the rules in the
service's README ("In front of it"): timeouts, connection and rate limits,
the body limits (4 MiB for `/ingest`, `ingest_body_limit` in the module;
1 MiB for `/ingest/verdicts`), and an access log that holds paths only, with
no query strings and no headers. HTTP/2 is off for now; the file says why.

### Not set up yet

- **Sign-in.** The service runs with sign-in off until the sign-in GitHub
  App exists. It then needs a client secret mounted as a file and three
  environment variables set together.
- **Alerting** on `/readyz` and on stale data.
- **Stage 2** (the worker): a second container with no port, its own volume
  and a GitHub App key.

## Decisions service

`https://decisions.services.dash.org`. The code is in
[`dashpay/pr-status-viewer`, `crates/decisions-service`](https://github.com/dashpay/pr-status-viewer/tree/master/crates/decisions-service);
its README section "Decisions service" says what the service is and how its
own commands work.

It runs on the PR Hygiene host, as a second service
(`modules/pr-hygiene/decisions.tf`, switched on by `decisions = { … }` in
`pr-hygiene.tf`). The two share the instance, nginx, the address, the data
volume and the backup bucket. So a change to either one's host files
replaces the instance and takes both down for a few minutes.

That repository's own `deploy/ec2/` folder is not used: it sets up a whole
machine with Caddy on ports 80 and 443. What is kept from it is how the
container is run (read-only, no capabilities, uid 65532, the client secret
as a file in memory).

### What is where on the host

| Path | What |
|---|---|
| `/srv/pr-hygiene/decisions/data/` | The register, `decisions.sqlite3` (`/data` in the container) |
| `/srv/pr-hygiene/decisions/deploy/image` | The last image that answered, by digest: what runs, what a rollback returns to, what a new host starts |
| `/srv/pr-hygiene/decisions/secrets/signin-client-secret` | The sign-in App's client secret, for root only. On the data volume, so it outlives the instance. Not in the backup |
| `/etc/letsencrypt/live/decisions.services.dash.org/` | Its certificate, on the data volume like the other one |
| `/etc/decisions/` | `host.env` and the nginx files |
| `/srv/pr-hygiene/decisions/secrets/wake-token` | The wake listener's token for the status console, for root only ("Deploys") |
| `/usr/local/sbin/decisions-*` | `setup`, `run`, `deploy`, `follow`, `wake`, `tls`, `backup`, `secret` |

The container listens on `127.0.0.1:8081`. It is a systemd unit, not a
Compose service: `systemctl status decisions`, and its logs are in the
journal (`journalctl -u decisions`). `decisions-setup.service` sets all this
up on a new instance, after the PR Hygiene bootstrap and apart from it
(`journalctl -u decisions-setup`).

### Deploys

The image is `ghcr.io/dashpay/decisions-service`, which that repository's
`Decisions service image` workflow publishes with each release. The package
has to be public: the host pulls it without a login.

**The host follows releases by itself.** `/usr/local/sbin/decisions-follow`
asks the registry which image the tag `stable` names (that workflow moves
the tag when a release is published) and, when that is not the image
deployed, takes a backup and deploys it. `journalctl -u decisions-follow`
says what it did; a run that found nothing new says nothing. Two things
start it:

- **A wake hook of the status console**, within seconds of the image being
  published. `dashpay/pr-status-viewer` has a webhook for `workflow_run`
  that delivers to the console's hook `decisions-release`; the console
  checks GitHub's signature and wakes for the image workflow's runs only.
  `decisions-wake.service` on this host holds a request to the console
  open and, when the hook fires, creates `/run/decisions-wake/wake`, which
  `decisions-follow.path` reacts to. Nothing of the delivery reaches the
  host, and nothing is opened towards it
  ([`dashpay/status`, `deploy/WAKE-HOOKS.md`](https://github.com/dashpay/status/blob/master/deploy/WAKE-HOOKS.md)).
  The console's **Webhooks** page shows the hook, whether this host is
  listening, and the last wake; `journalctl -u decisions-wake` has one
  line for each wake and each outage.
- **`decisions-follow.timer`, every 15 minutes**, because a wake can be
  lost: GitHub does not retry a delivery.

The listener's token is one root-only file on the data volume,
`/srv/pr-hygiene/decisions/secrets/wake-token`, so a new instance has it.
Without it `decisions-wake.service` does not start and the timer does the
work alone. The token, the webhook's secret and the console's side of the
hook are made together, and made again to rotate them, by the operators'
provisioning script for wake hooks, which keeps none of them. No role, no
document and no AWS credential is involved in a deploy.

- **Before each deploy** it sends a copy to S3 (as the daily backup does)
  and leaves a second on the host,
  `/srv/pr-hygiene/decisions/backup/pre-deploy.sqlite3`, with the image it
  belongs to in `pre-deploy.image`. They stay until the next deploy.
- **A release that does not start** is given up on until `stable` names
  another image (`deploy/follow-failed` holds its digest; remove the file to
  try again). The previous image is put back. If that no longer answers,
  the release has changed the database and the older build refuses it: the
  copy from before the deploy is put back, and what the release left is
  kept as `backup/after-failed-deploy.sqlite3`.
- **To stay on a version:** `sudo touch /srv/pr-hygiene/decisions/deploy/hold`.
  Runs started by a wake or the timer do nothing until the file is
  removed. It is on the data volume, so a new instance keeps it.
- **To go to another version by hand:** set the hold, then
  `sudo decisions-follow 0.5.0` (any tag of the image), which takes the
  same backup first. Going back across a release that changed the database
  does not work this way: restore a backup from before it ("Backups").
- **Nobody is told** when a deploy fails; it is in the journal only.

The SSM document `decisions-deploy` deploys one digest by hand, without a
backup, and from outside the host:

```sh
aws ssm send-command --document-name decisions-deploy \
  --targets Key=tag:Service,Values=pr-hygiene \
  --parameters digest=sha256:<64 hex digits>
```

The host pulls that digest, restarts the unit, waits for
`/api/v1/health`, and goes back to the previous image if it does not
answer. The digest of a release is at the end of the image workflow's
"Build and push the image" step, and on the package's page. Without the
hold, the timer brings `stable` back within 15 minutes.

Until someone runs it for the first time there is no image, and the name
answers 502.

The host following `stable` makes the next step unnecessary; it is kept
in case a release should ever be pushed instead. To let a job in
`dashpay/pr-status-viewer` run the document itself, so that publishing a
release deploys it: create an environment there that only
release tags can use, then set `github_repository` (and
`github_environment`) in `decisions`. Output `decisions.deploy_role_arn` is
the role for that job. Not before the environment exists: GitHub creates a
missing environment unrestricted when a workflow names it, and the role
would then trust every branch.

### People and devices

Nobody is on the service's list at first. In a Session Manager shell:

```sh
sudo docker exec decisions decisions-service person add <github login> --admin
sudo docker exec decisions decisions-service device create --login <login> --name "<computer>"
sudo docker exec decisions decisions-service device create --login <login> --name "decide on <computer>" --agent
```

A token is printed once. It goes straight into the app's Decisions settings
or to `decide setup`, and nowhere else.

### Sign-in in a browser

Off at first; the service is then used with device tokens only. To turn it
on:

1. An organisation owner creates the sign-in GitHub App as that
   repository's README describes ("Decisions service", "Settings"): no
   permissions, callback `https://decisions.services.dash.org/auth/callback`.
2. Set `signin_client_id` in `decisions` to the App's client id and apply.
3. Give the host the App's client secret. In a Session Manager shell on the
   host, run `sudo decisions-secret` and paste the secret when it asks; what
   is pasted is not shown. It restarts the service.

Steps 2 and 3 in either order. The secret is kept on the host and nowhere
in AWS: one file on the data volume that only root can read
(`/srv/pr-hygiene/decisions/secrets/signin-client-secret`), which a
replacement of the instance keeps. It is never an argument of a command, so
do not send it through Run Command, which records what it runs. With
sign-in switched on and no secret there yet, the service runs without
sign-in and says so in its journal. To replace the secret, run
`sudo decisions-secret` again. If the data volume is ever lost, generate a
new client secret in the App's settings and set it again.

### Backups

`decisions-backup.timer` runs daily at 03:47 UTC: the service's own
`backup` command in a one-off container with no network, then
`s3://pr-hygiene-backups-854439639386/decisions/daily/`. The bucket deletes
each copy after 90 days. The host can add a copy and cannot read one back.

To restore: `sudo systemctl stop decisions`, put the unpacked copy in place
as `/srv/pr-hygiene/decisions/data/decisions.sqlite3` owned by uid 65532,
remove any `-wal` and `-shm` files beside it, and
`sudo systemctl start decisions`.

### The proxy

`modules/pr-hygiene/files/decisions/nginx-*.conf.tftpl`: the 2 MiB body
limit of the service, the change stream (`/api/v1/stream`) passed on
unbuffered, `X-Forwarded-For` replaced with the client's address (the
service believes it for its own rate limits), and an access log that holds
paths only. nginx limits connections per address and nothing else; the
service limits sign-ins and filings itself.

### Not done yet

- **A first run.** The host files were tested in an Ubuntu 24.04 container
  with docker, systemd and AWS replaced by stand-ins. Nothing has run
  against a real image: there was no release when this was written. Do the
  first deploy, a backup and a restore once before the team relies on it.
- **Alerting** on `/api/v1/health` and on the age of the newest backup.

## devposts

`https://devposts.dash.org`: a [Ghost](https://ghost.org) site for posts by
Dash developers. Posts are published through Ghost's Admin API with an
integration's key, so a person's AI assistant can publish without the main
site's editorial workflow; Ghost's own editor at `/ghost` works too.

`devposts.tf` and `files/devposts/`. One ARM64 instance (`t4g.small`) runs
three containers as the Compose project `devposts`: Caddy (ports 80 and 443,
certificate from Let's Encrypt), Ghost, and MySQL. The instance has no SSH
open; use Session Manager.

### The name

`devposts.dash.org` is an A record in the Cloudflare zone `dash.org`, which
is not managed here, for the address in the output `devposts`. It is **DNS
only, not proxied**, on purpose: that zone's WAF rules put a challenge on
every request whose User-Agent contains `node` and on paths that begin
`/blog/` or `/news/`, and a script that publishes cannot answer a challenge.
To put it behind Cloudflare, give this host an exception in those rules
first. The certificate is renewed over the same name, so the record has to
keep pointing here.

### What is where on the host

| Path | What |
|---|---|
| `/srv/devposts/` | The data volume. Survives the instance |
| `/srv/devposts/ghost/` | Ghost's content: uploaded images and files, themes |
| `/srv/devposts/mysql/` | The database |
| `/srv/devposts/caddy/` | The TLS certificate |
| `/srv/devposts/deploy/secrets.env` | The database passwords, for root only. Made on the host, never anywhere else |
| `/srv/devposts/deploy/version.env` | Which Ghost version runs |
| `/etc/devposts/` | `compose.yaml`, `Caddyfile`, `host.env`, `setup.json` |
| `/usr/local/sbin/devposts-*` | `bootstrap`, `compose`, `setup`, `backup`, `update`, `restore` |

`devposts-compose` is `docker compose` with the project's env files:
`devposts-compose ps`, `devposts-compose logs --tail 50 ghost`.

The host's files are delivered at first boot and applied by
`devposts-bootstrap.service`, which retries until it has succeeded once
(`journalctl -u devposts-bootstrap`). Changing a file in `files/devposts/`
that goes to the host, or the host's part of `devposts.tf`, replaces the
instance: the new one mounts the same volume, keeps the address and the
certificate, and starts the same site. That costs a few minutes of
downtime. `files/devposts/client/` does not go to the host.

### A new site

On a data volume with no site, the bootstrap starts Ghost on loopback and
runs `devposts-setup` before Caddy is started (a Ghost without an owner
gives itself to the first visitor of `/ghost`, and scanners find a new
certificate's name within seconds). It makes the owner and the custom
integration named in `local.devposts.setup`, and hands the owner's password
and the integration's Admin API key to whoever built the host: as
SecureString parameters under `/devposts/handoff/` in Parameter Store, and
as `/srv/devposts/deploy/handoff.json` for root. Collect them and delete
both copies soon. Session Manager's own policy
(`AmazonSSMManagedInstanceCore`) lets a managed instance read every
parameter; the host roles in this repository carry a Deny for that since
December 2026 (`modules/no-parameter-reads`), but a role made elsewhere
with that policy can still read them while they are there. A setup that is
cut short is taken up again by the next run of the
bootstrap, as long as `handoff.json` is there.

After that, people and keys are managed in Ghost: Settings, Staff and
Settings, Integrations. A key is revoked by regenerating it or deleting its
integration there.

### Publishing through the API

The Admin API is at `https://devposts.dash.org/ghost/api/admin/`
([Ghost's documentation](https://docs.ghost.org/admin-api)). A request
carries a short-lived token made from an integration's Admin API key
(`<id>:<secret>`): a JWT signed with HS256 using the secret decoded from
hex, with the id as `kid` in its header, `aud` `/admin/` and at most five
minutes between `iat` and `exp`, sent as `Authorization: Ghost <token>`.

`files/devposts/client/devposts_publish.py` does that with Python's
standard library alone and is enough to publish, update, list and delete
posts and to upload images; its first lines say how. It reads the key from
the environment variable `DEVPOSTS_ADMIN_API_KEY`.

- A post is created as a **draft** unless `"status": "published"` is sent.
  A draft has a preview address (`/p/<uuid>/`) that anyone who has it can
  open.
- Send the body as HTML with `?source=html`; Ghost converts it to its own
  format.
- A post made with a key has the site's owner as its author unless
  `authors` names a staff member by email.
- An integration's key can do nearly everything to posts, pages, tags and
  images, and cannot manage staff or read other integrations' keys. Give
  each person or agent an integration of their own, so that one key can be
  revoked without the others.

### Mail

**Not set up.** Ghost wants an SMTP service for staff invitations, password
resets, sign-in codes and member sign-ups. Until it has one:

- staff cannot be invited and nobody can reset a password. The owner signs
  in with the password from the hand-over;
- the sign-in code for a new device is switched off
  (`security__staffDeviceVerification` in `compose.yaml`);
- member sign-ups are switched off (`members_signup_access`, a Ghost
  setting).

To add it: put Ghost's `mail__*` variables into the `ghost` service in
`compose.yaml` (the password through `secrets.env` on the volume, not
through this repository), open the provider's port in the security group's
egress rules, and take the `security__staffDeviceVerification` line out.

### Updates

Ghost publishes a minor version most weeks. In a Session Manager shell, or
through Run Command:

```sh
sudo devposts-update 6.86.0
```

It pulls that version's image and takes a backup, then starts the version
and waits for it to answer; if it does not, it starts the version of before
again. Nothing updates by itself. MySQL and Caddy are pinned in
`compose.yaml`; changing them there replaces the instance.

### Backups

`devposts-backup.timer` runs daily at 03:27 UTC: a `mysqldump` of Ghost's
database, a copy of its content folder and the Ghost version that wrote
them, in one archive, to `s3://devposts-backups-854439639386/daily/`. A
copy is deleted after 90 days. The host can add a copy and cannot read or
delete one; the bucket is versioned, so writing over a copy keeps the one
of before.

### Restore

Everything published or changed after the backup is lost. With credentials
that can read the bucket, make a presigned URL of the archive and hand it
to the host:

```sh
aws s3 presign --region us-west-2 s3://devposts-backups-854439639386/daily/<archive> --expires-in 900
# on the host:
sudo devposts-restore '<that URL>'
```

It checks and unpacks the archive first. Then it stops Caddy and Ghost,
dumps the database of now, replaces the database and the content folder,
and starts them again. A backup taken on a newer Ghost than the host runs
is refused: run `devposts-update <that version>` first.

What was there before stays on the volume, for a person to delete when the
restore is confirmed: `/srv/devposts/backup/before-restore-<time>.sql` and
`/srv/devposts/ghost.before-restore-<time>/`. To go back to them, or after
a restore that failed halfway:

```sh
sudo devposts-compose stop caddy ghost
sudo devposts-compose exec -T db sh -c 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS ghost; CREATE DATABASE ghost"'
sudo devposts-compose exec -T db sh -c 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" ghost' < /srv/devposts/backup/before-restore-<time>.sql
# only if the content folder was replaced (ghost.before-restore-<time> exists):
sudo mv /srv/devposts/ghost /srv/devposts/ghost.failed && sudo mv /srv/devposts/ghost.before-restore-<time> /srv/devposts/ghost
sudo devposts-compose up -d
```

If the data volume itself is lost: Terraform makes a new one and the
bootstrap sets up a new site on it at `ghost_version_initial`. Bring that
to the backup's Ghost version with `devposts-update`, then restore.

### Not set up yet

- **Mail** (above).
- **Alerting** on the site and on the age of the newest backup.
- **ActivityPub** (Ghost's "social web"): switched off in Ghost's settings.
  Ghost's own Docker setup forwards `/.ghost/activitypub/` to a service
  that Ghost runs for self-hosters; this host forwards nothing.
