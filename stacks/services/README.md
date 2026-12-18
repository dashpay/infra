# services

The `dash-services` VPC, the `services.dash.org` zone, the PR Hygiene
service (#90) and, on the same host, the decisions service.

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
the 1 MB ingest limit, and an access log that holds paths only, with no
query strings and no headers. HTTP/2 is off for now; the file says why.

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
| `/usr/local/sbin/decisions-*` | `setup`, `run`, `deploy`, `tls`, `backup`, `secret` |

The container listens on `127.0.0.1:8081`. It is a systemd unit, not a
Compose service: `systemctl status decisions`, and its logs are in the
journal (`journalctl -u decisions`). `decisions-setup.service` sets all this
up on a new instance, after the PR Hygiene bootstrap and apart from it
(`journalctl -u decisions-setup`).

### Deploys

The image is `ghcr.io/dashpay/decisions-service`, which that repository's
`Decisions service image` workflow publishes with each release. The package
has to be public: the host pulls it without a login.

The host does not follow the `stable` tag. To deploy, run the SSM document
`decisions-deploy` with the digest of the image:

```sh
aws ssm send-command --document-name decisions-deploy \
  --targets Key=tag:Service,Values=pr-hygiene \
  --parameters digest=sha256:<64 hex digits>
```

The host pulls that digest, restarts the unit, waits for
`/api/v1/health`, and goes back to the previous image if it does not
answer. The digest of a release is at the end of the image workflow's
"Build and push the image" step, and on the package's page.

Until someone runs it for the first time there is no image, and the name
answers 502.

To let a job in `dashpay/pr-status-viewer` run the document itself, so
that publishing a release deploys it: create an environment there that only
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
