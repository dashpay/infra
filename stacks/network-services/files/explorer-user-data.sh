#!/bin/bash
# First boot of a Platform Explorer host: Docker, the AWS CLI and swap.
# The dashmate node and the Explorer are set up afterwards, through SSM.
set -eux
export DEBIAN_FRONTEND=noninteractive

# Swap: Core and Drive both take memory in bursts while they sync.
if [ ! -f /swapfile ]; then
  fallocate -l 8G /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

apt-get update
apt-get install -y docker.io docker-compose-v2 zstd jq
snap install aws-cli --classic

# Keep container logs from filling the disk.
cat > /etc/docker/daemon.json <<'JSON'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "100m", "max-file": "5" }
}
JSON
systemctl restart docker
