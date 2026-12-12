#!/bin/bash
# Runs once when the EC2 instance first boots (EC2 "user data").
set -euo pipefail

# Join the ECS cluster named "edis".
echo "ECS_CLUSTER=edis" >> /etc/ecs/ecs.config

# Folders on the instance's disk that the containers mount (see task-definition.json).
# The EDIS container runs as uid 1000, so it must own its folders.
mkdir -p /srv/edis/output /srv/edis/logs /srv/edis/cache /srv/edis/caddy-data /srv/edis/caddy-config
chown 1000:1000 /srv/edis/output /srv/edis/logs /srv/edis/cache

# 2 GB of swap: headroom for Chroma on a 2 GB t3.small.
if [ ! -f /swapfile ]; then
  dd if=/dev/zero of=/swapfile bs=1M count=2048
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
