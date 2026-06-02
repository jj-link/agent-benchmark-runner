#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

CONFIG="${PIER_CONFIG:-pier-local-mini-swe.yaml}"
DOCKER_CONFIG_DIR=""

if [[ -z "${DOCKER_CONFIG:-}" ]]; then
  DOCKER_CONFIG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/deepswe-docker-config.XXXXXX")"
  printf '{"auths":{}}\n' > "$DOCKER_CONFIG_DIR/config.json"
  export DOCKER_CONFIG="$DOCKER_CONFIG_DIR"
fi

cleanup() {
  if [[ -n "$DOCKER_CONFIG_DIR" ]]; then
    rm -rf "$DOCKER_CONFIG_DIR"
  fi
}

trap cleanup EXIT

python3 - "$CONFIG" <<'PY' | while IFS= read -r image; do
import pathlib
import re
import sys

import yaml

config_path = pathlib.Path(sys.argv[1])
config = yaml.safe_load(config_path.read_text()) or {}

images = {"ubuntu:24.04"}
for dataset in config.get("datasets") or []:
    root = pathlib.Path(dataset.get("path") or ".")
    task_names = dataset.get("task_names")
    if task_names:
        task_dirs = [root / task_name for task_name in task_names]
    else:
        task_dirs = sorted(path.parent for path in root.glob("*/task.toml"))
    for task_dir in task_dirs:
        task_toml = task_dir / "task.toml"
        text = task_toml.read_text(encoding="utf-8")
        match = re.search(r'(?m)^\s*docker_image\s*=\s*"([^"]+)"\s*$', text)
        if match:
            images.add(match.group(1))

for image in sorted(images):
    print(image)
PY
  echo "[warmup] docker pull $image"
  docker pull "$image"
done

echo "[warmup] docker metadata/base image warmup complete"
