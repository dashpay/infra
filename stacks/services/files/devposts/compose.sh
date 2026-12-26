#!/bin/bash
# docker compose for the devposts project, with its three env files:
#   devposts-compose ps
#   devposts-compose logs --tail 50 ghost
exec docker compose \
  --env-file /etc/devposts/host.env \
  --env-file /srv/devposts/deploy/secrets.env \
  --env-file /srv/devposts/deploy/version.env \
  -f /etc/devposts/compose.yaml "$@"
