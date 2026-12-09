#!/bin/bash
# First boot of a Hyphen host: Docker with the build and compose plugins, git
# and swap. The deployment kit is set up afterwards, through SSM.
set -eux
export DEBIAN_FRONTEND=noninteractive

# Swap: hyphend is built on the host, and the release build's link step takes
# more memory than the running stack does.
if [ ! -f /swapfile ]; then
  fallocate -l 8G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

apt-get update
apt-get install -y docker.io docker-compose-v2 docker-buildx git jq

# Keep container logs from filling the disk.
cat > /etc/docker/daemon.json <<'JSON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "100m", "max-file": "5" }
}
JSON
systemctl restart docker
