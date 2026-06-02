#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

CONFIG="${PIER_CONFIG:-pier-local-mini-swe-full.yaml}"
CONCURRENCY_VALUE="${DEEPSWE_CONCURRENCY:-${CONCURRENCY:-auto}}"
EST_TOKENS_PER_REQ="${EST_TOKENS_PER_REQ:-32768}"
AUTO_CONCURRENCY_LIMIT=4
BRIDGE_URL="${BRIDGE_URL:-http://172.17.0.1:8001/v1/models}"
BRIDGE_LOG="${BRIDGE_LOG:-/tmp/deepswe-server-bridge.log}"
SERVER_WARMUP="${SERVER_WARMUP:-1}"
SERVER_WARMUP_TOKENS="${SERVER_WARMUP_TOKENS:-1024,8192,32768}"
SERVER_WARMUP_MAX_TOKENS="${SERVER_WARMUP_MAX_TOKENS:-16}"
BRIDGE_PID=""
GENERATED_CONFIG=""
DOCKER_CONFIG_DIR=""

cleanup_stale_docker() {
  local containers networks

  containers="$(
    docker ps -aq \
      --filter 'name=__.*-(main|pier-egress-proxy)-1$' \
      --filter 'name=^bench-' || true
  )"
  if [[ -n "$containers" ]]; then
    echo "[deepswe] removing stale benchmark containers"
    docker rm -f $containers >/dev/null
  fi

  networks="$(
    docker network ls --format '{{.Name}}' |
      grep -E '(__.*_(default|pier-egress-internal)$|^bench-)' || true
  )"
  if [[ -n "$networks" ]]; then
    echo "[deepswe] removing stale benchmark networks"
    docker network rm $networks >/dev/null 2>&1 || true
  fi
}

cleanup_stale_docker

if [[ -z "${DOCKER_CONFIG:-}" ]]; then
  DOCKER_CONFIG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/deepswe-docker-config.XXXXXX")"
  printf '{"auths":{}}\n' > "$DOCKER_CONFIG_DIR/config.json"
  export DOCKER_CONFIG="$DOCKER_CONFIG_DIR"
fi

cleanup() {
  if [[ -n "$BRIDGE_PID" ]] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
    kill "$BRIDGE_PID" 2>/dev/null || true
    wait "$BRIDGE_PID" 2>/dev/null || true
  fi
  if [[ -n "$GENERATED_CONFIG" ]]; then
    rm -f "$GENERATED_CONFIG"
  fi
  if [[ -n "$DOCKER_CONFIG_DIR" ]]; then
    rm -rf "$DOCKER_CONFIG_DIR"
  fi
}

trap cleanup EXIT INT TERM

bridge_ready() {
  curl -fsS --max-time 2 "$BRIDGE_URL" >/dev/null 2>&1
}

bridge_listening() {
  python3 - <<'PY'
import socket
import sys

sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
sock.settimeout(0.5)
try:
    sock.connect(("172.17.0.1", 8001))
except OSError:
    sys.exit(1)
finally:
    sock.close()
PY
}

if bridge_listening && bridge_ready; then
  echo "Using existing server bridge at $BRIDGE_URL"
else
  echo "Starting server bridge; logs: $BRIDGE_LOG"
  ./local_server_bridge.py >"$BRIDGE_LOG" 2>&1 &
  BRIDGE_PID="$!"

  for _ in $(seq 1 60); do
    if bridge_ready; then
      break
    fi
    if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then
      echo "Server bridge exited before becoming ready. Last bridge log lines:" >&2
      tail -n 40 "$BRIDGE_LOG" >&2 || true
      exit 1
    fi
    sleep 0.5
  done

  if ! bridge_ready; then
    echo "Server bridge did not become ready at $BRIDGE_URL" >&2
    tail -n 40 "$BRIDGE_LOG" >&2 || true
    exit 1
  fi
fi

GENERATED_CONFIG="$(mktemp "${TMPDIR:-/tmp}/deepswe-pier.XXXXXX.yaml")"
python3 - "$CONFIG" "$GENERATED_CONFIG" "$BRIDGE_URL" <<'PY'
import os
import json
from pathlib import Path
import re
import subprocess
import sys
import urllib.request

import yaml

src, dst, models_url = sys.argv[1:4]
concurrency = os.environ.get("DEEPSWE_CONCURRENCY") or os.environ.get("CONCURRENCY") or "auto"
est_tokens = int(os.environ.get("EST_TOKENS_PER_REQ", "32768"))
auto_concurrency_limit = 4

with open(src, "r", encoding="utf-8") as f:
    data = yaml.safe_load(f)

agents = data.get("agents") or []
model = None
served_model = None
try:
    with urllib.request.urlopen(models_url, timeout=10) as response:
        served_model = json.load(response).get("data", [{}])[0].get("id")
    if served_model:
        model = f"openai/{served_model}"
except Exception:
    model = None
if model:
    for agent in agents:
        agent["model_name"] = model
qwen36_sampling = False
if served_model and re.search(r"qwen(?:3[._-]?6|36)", served_model, re.IGNORECASE):
    qwen36_sampling = True
    for agent in agents:
        kwargs = agent.setdefault("kwargs", {})
        kwargs["model_kwargs"] = {
            "temperature": 0.6,
            "top_p": 0.95,
            "top_k": 20,
            "min_p": 0.0,
            "presence_penalty": 0.0,
            "repetition_penalty": 1.0,
        }
attempts = int(data.get("n_attempts") or 1)
task_count = 0
for ds in data.get("datasets") or []:
    task_names = ds.get("task_names")
    if task_names:
        task_count += len(task_names)
    else:
        root = Path(ds.get("path") or ".")
        task_count += sum(1 for _ in root.glob("*/task.toml"))
total = max(1, len(agents) * attempts * task_count)

kv = None
server_max = None
server_max_num_seqs = None
server_max_running_requests = None
server_context_length = None
server_engine = None
if concurrency == "auto":
    try:
        ps = subprocess.run(
            ["docker", "ps", "--format", "{{.ID}} {{.Names}}"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        cid = ""
        for line in ps.stdout.strip().splitlines():
            parts = line.split(maxsplit=1)
            if len(parts) == 2 and re.match(r"^(vllm|sglang)-", parts[1]):
                cid = parts[0]
                server_engine = parts[1].split("-", 1)[0]
                break
        if cid:
            logs = subprocess.run(
                ["docker", "logs", cid],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            text = logs.stdout + logs.stderr
            kv_matches = re.findall(r"GPU KV cache size: ([0-9,]+) tokens", text)
            if kv_matches:
                kv = int(kv_matches[-1].replace(",", ""))
            else:
                kv_matches = re.findall(r"KV Cache is allocated\. #tokens: ([0-9,]+)", text)
                if kv_matches:
                    kv = int(kv_matches[-1].replace(",", ""))
            max_matches = re.findall(
                r"Maximum concurrency for [0-9,]+ tokens per request: ([0-9.]+)x",
                text,
            )
            if max_matches:
                server_max = float(max_matches[-1])
            seq_matches = re.findall(r"max_num_seqs[=:]([0-9]+)|'max_num_seqs': ([0-9]+)", text)
            seq_values = [a or b for a, b in seq_matches if a or b]
            if seq_values:
                server_max_num_seqs = int(seq_values[-1])
            running_matches = re.findall(r"max_running_requests=([0-9]+)", text)
            if running_matches:
                server_max_running_requests = int(running_matches[-1])
            context_matches = re.findall(r"context_length=([0-9]+)", text)
            if context_matches:
                server_context_length = int(context_matches[-1])
    except Exception:
        pass

    if kv:
        tokens_per_request = server_context_length if server_engine == "sglang" and server_context_length else est_tokens
        resolved = max(1, int(kv / tokens_per_request))
        if server_max:
            resolved = min(resolved, max(1, int(server_max)))
        if server_max_num_seqs:
            resolved = min(resolved, server_max_num_seqs)
        if server_max_running_requests:
            resolved = min(resolved, server_max_running_requests)
        resolved = min(resolved, auto_concurrency_limit)
        resolved = min(resolved, total)
    elif server_max_running_requests:
        resolved = min(server_max_running_requests, auto_concurrency_limit, total)
    else:
        resolved = min(total, 1)
else:
    resolved = max(1, min(int(concurrency), total))

data["n_concurrent_trials"] = resolved

with open(dst, "w", encoding="utf-8") as f:
    yaml.safe_dump(data, f, sort_keys=False)

parts = [f"[deepswe] concurrency={resolved} ({concurrency})", f"total={total}"]
if model:
    parts.append(f"model={model}")
if qwen36_sampling:
    parts.append("sampling=qwen3.6-coding")
if kv:
    parts.append(f"KV={kv}tok/{est_tokens}est")
if server_max:
    parts.append(f"server_max={server_max:.2f}x")
if server_max_num_seqs:
    parts.append(f"max_num_seqs={server_max_num_seqs}")
if server_max_running_requests:
    parts.append(f"max_running_requests={server_max_running_requests}")
if server_context_length:
    parts.append(f"context={server_context_length}")
parts.append(f"auto_limit={auto_concurrency_limit}")
print(" ".join(parts), file=sys.stderr)
PY
CONFIG="$GENERATED_CONFIG"

if [[ "$SERVER_WARMUP" = "1" ]]; then
  python3 - "$CONFIG" "${BRIDGE_URL%/models}" <<'PY'
import concurrent.futures
import json
import os
import sys
import time
import urllib.error
import urllib.request

import yaml

config_path, base_url = sys.argv[1:3]
with open(config_path, "r", encoding="utf-8") as f:
    config = yaml.safe_load(f) or {}

concurrency = int(os.environ.get("SERVER_WARMUP_CONCURRENCY") or config.get("n_concurrent_trials") or 1)
max_tokens = int(os.environ.get("SERVER_WARMUP_MAX_TOKENS", "16"))
token_counts = [
    int(part)
    for part in os.environ.get("SERVER_WARMUP_TOKENS", "1024,8192,32768").split(",")
    if part.strip()
]

def post_json(path, payload, timeout=300):
    body = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        base_url + path,
        data=body,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))

def get_model():
    with urllib.request.urlopen(base_url + "/models", timeout=10) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    return data["data"][0]["id"]

def warm_request(model, approx_tokens):
    prompt = " ".join(["warmup"] * approx_tokens)
    start = time.monotonic()
    post_json(
        "/chat/completions",
        {
            "model": model,
            "messages": [{"role": "user", "content": prompt}],
            "temperature": 0,
            "max_tokens": max_tokens,
        },
    )
    return time.monotonic() - start

try:
    model = get_model()
    print(
        f"[deepswe] server warmup model={model} tokens={token_counts} concurrency={concurrency}",
        file=sys.stderr,
        flush=True,
    )
    for approx_tokens in token_counts:
        elapsed = warm_request(model, approx_tokens)
        print(f"[deepswe] warmup tokens~{approx_tokens} elapsed={elapsed:.1f}s", file=sys.stderr, flush=True)

    if concurrency > 1:
        parallel_tokens = min(token_counts) if token_counts else 1024
        with concurrent.futures.ThreadPoolExecutor(max_workers=concurrency) as pool:
            elapsed = list(pool.map(lambda _: warm_request(model, parallel_tokens), range(concurrency)))
        print(
            f"[deepswe] warmup parallel={concurrency} tokens~{parallel_tokens} max_elapsed={max(elapsed):.1f}s",
            file=sys.stderr,
            flush=True,
        )
except (urllib.error.URLError, TimeoutError, KeyError, ValueError) as exc:
    raise SystemExit(f"[deepswe] server warmup failed: {exc}")
PY
fi

pier run -c "$CONFIG" --yes --debug "$@"
