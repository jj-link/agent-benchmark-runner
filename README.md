# agent-benchmark-runner

Local runner for the [DeepSWE](https://deepswe.datacurve.ai/) benchmark against an OpenAI-compatible server running on the host.

This repo keeps the benchmark tasks and a small local wrapper so the normal workflow is:

```bash
./run-local.sh
```

## Layout

```text
tasks/                         DeepSWE task set
run-local.sh                   Local benchmark entrypoint
local_server_bridge.py          HTTP bridge from task containers to host server
pier-local-mini-swe-full.yaml   Full local mini-swe-agent config
pier-local-mini-swe.yaml        Smaller local config
jobs/                          Generated benchmark runs, ignored by git
```

## Requirements

- Docker
- `pier` / `datacurve-pier`
- A host OpenAI-compatible server listening on `127.0.0.1:8000`

The task containers call the server through:

```text
http://172.17.0.1:8001/v1
```

`run-local.sh` starts `local_server_bridge.py` automatically if the bridge is not already running.

## Run

Start a model server from the serving checkout, for example:

```bash
cd ~/Projects/personal/test
./serve.sh sglang qwen36_27b_fp8
```

Then run the benchmark:

```bash
cd ~/Projects/personal/agent-benchmark-runner
./run-local.sh
```

## What `run-local.sh` Does

- Removes stale benchmark Docker containers and networks.
- Starts the local server bridge on port `8001`.
- Detects the served model from `/v1/models`.
- Writes a temporary Pier config with that model name.
- Applies Qwen3.6 coding sampling settings when the served model is Qwen3.6.
- Chooses benchmark concurrency automatically when possible.
- Warms up the server before starting Pier.
- Runs:

```bash
pier run -c <generated-config> --yes --debug
```

## Concurrency

Default:

```bash
./run-local.sh
```

This uses auto concurrency.

Manual override:

```bash
DEEPSWE_CONCURRENCY=1 ./run-local.sh
```

For SGLang long-context runs, auto reads the server logs for KV tokens, context length, and `max_running_requests`, then uses the safe long-context value.

For vLLM runs, auto reads vLLM KV/concurrency log lines.

## Warmup

Warmup is enabled by default.

Disable it:

```bash
SERVER_WARMUP=0 ./run-local.sh
```

Change warmup prompt sizes:

```bash
SERVER_WARMUP_TOKENS=1024,8192 ./run-local.sh
```

## Generated Files

Generated run artifacts go under:

```text
jobs/
```

They are ignored by git.

Bridge logs default to:

```text
/tmp/deepswe-server-bridge.log
```

## Troubleshooting

Check the active model server:

```bash
curl http://127.0.0.1:8000/v1/models
```

Check the bridge:

```bash
curl http://172.17.0.1:8001/v1/models
```

Check running benchmark containers:

```bash
docker ps
```

If Docker networks or old benchmark containers pile up, rerun `./run-local.sh`; startup cleanup handles the stale DeepSWE containers and networks.
