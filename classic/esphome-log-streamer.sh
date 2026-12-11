#!/bin/bash
# Build the esphome-log-streamer image from its Git repo, install the config and deploy the stack.
set -euo pipefail

REPO_DIR=/home/jiri/esphome-log-streamer
REPO_URL=git@github.com:jiridoko/esphome-log-streamer.git
CONFIG_DIR=/mnt/docker/esphome-log-streamer/config

if [ ! -d "$REPO_DIR/.git" ]; then
    git clone "$REPO_URL" "$REPO_DIR"
fi
git -C "$REPO_DIR" pull --ff-only

REV=$(git -C "$REPO_DIR" rev-parse --short HEAD)
docker build -t "esphome-log-streamer:$REV" -t esphome-log-streamer:latest "$REPO_DIR"

mkdir -p "$CONFIG_DIR"
# copy + rename so the running streamer never reads a half-written file
cp "$REPO_DIR/config/sellerdale.yaml" "$CONFIG_DIR/.config.yaml.new"
mv "$CONFIG_DIR/.config.yaml.new" "$CONFIG_DIR/config.yaml"

cd "$(dirname "$0")"
docker stack deploy esphome-log-streamer -c esphome-log-streamer.yml --prune
# pick up a new image even though the tag (latest) is unchanged
docker service update --quiet --force --image "esphome-log-streamer:$REV" esphome-log-streamer_esphome-log-streamer >/dev/null
echo "deployed esphome-log-streamer:$REV"
