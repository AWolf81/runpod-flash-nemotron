# runpod-flash-nemotron

Run NVIDIA Nemotron Super 120B-A12B (GGUF, llama.cpp) on RunPod as an OpenAI-compatible API for Claude Code, OpenCode, and Mistral Vibe. Two ways to deploy:

- **RunPod Hub serverless template** (recommended): **Nemotron 3.5 Super** by default, Nemotron 3 Super as a preset; scales to zero, cold start ~3 minutes with a volume, 1–8 without. See [Deploy Without Flash](#deploy-without-flash-runpod-hub).
- **RunPod Flash** (`nemotron.py`): Nemotron 3 Super with a shared network volume; the original setup, documented below.

## Status (Flash deployment)

This section is about the Flash setup in `nemotron.py`. The Hub template has its own measurements in [Deploy Without Flash](#deploy-without-flash-runpod-hub); it is not tied to one datacenter and its cold starts are more predictable (~3 minutes with a volume, 1–8 without).

**Personal use / experimentation.** This works well as a private coding assistant for a single developer — inference quality and speed are production-grade (81 tok/s, 3.67s latency). The *deployment* is not.

What's missing before this could serve production traffic:

| Gap | Impact |
|-----|--------|
| ~~No streaming (SSE)~~ | SSE streaming now supported via `StreamingResponse` — Claude Code and OpenCode stream by default |
| Cold-start variance (00:22–08:12 in latest logs) | Unacceptable SLA for any user-facing product |
| Concurrency not fully production-validated | Benchmarked on 1 worker (HumanEval pass@1 **94.5%** reasoning off / **97.0%** reasoning on, full 164 problems, `UD-Q4_K_XL`; the earlier 57.9% came from a benchmark script that cut reasoning off at 512 tokens), but 2-worker autoscale behavior is still variable/throttled; treat multi-worker throughput as experimental. See [docs/benchmarks/humaneval-summary.md](docs/benchmarks/humaneval-summary.md). |
| EU-RO-1 datacenter only | No region failover; high latency from outside Europe |
| No rate limiting or cost caps | A single runaway loop can run up an unbounded GPU bill |

For personal use all of this is fine — you control the key, you know the latency, you're the only user.

## Deploy Without Flash (RunPod Hub)

<!-- TODO: replace with the Hub listing link once RunPod has approved it, and add the badge:
[![RunPod Hub](https://img.shields.io/badge/RunPod-Hub-673ab7)](HUB_LINK?ref=nqca85x5) -->

The same model is also packaged as a RunPod Hub listing: a Docker image ([Dockerfile](Dockerfile), [docker/start.sh](docker/start.sh), [.runpod/handler.py](.runpod/handler.py)) on the official llama.cpp CUDA image, with no Flash and no build step. Deploy it as a **Serverless load-balanced endpoint** (scales to zero) or as a **Pod**.

| Setting | Value |
|---|---|
| GPU | 1× RTX PRO 6000 (96 GB) |
| Model | **Nemotron 3.5 Super** (`unsloth/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-GGUF`, `UD-Q4_K_XL`, ~87 GB), text only: the vision projector is not loaded, and llama.cpp skips the model's multi-token-prediction layer. Presets: Nemotron 3 Super `UD-Q4_K_XL` (~84 GB) and `UD-IQ4_XS` (~65 GB). |
| Container disk | **100 GB.** The model is always loaded from the worker's local disk. |
| Volume | Optional but recommended for predictable cold starts (~3 min instead of 1–8), at least 100 GB (Serverless: `/runpod-volume`, Pod: `/workspace`); a global volume works. See [Cold starts](#cold-starts-hub-image). |
| Context | `LLAMA_CTX_SIZE=131072` (default), `LLAMA_PARALLEL=1`. The model was trained on 1M tokens (`n_ctx_train: 1048576`); 131072 is this template's default, not the model's limit. |
| API | OpenAI-compatible: `https://<ENDPOINT_ID>.api.runpod.ai/v1/chat/completions` with your RunPod API key. Model id: `nemotron` (`MODEL_ALIAS`). |
| Reasoning | On by default (returned separately as `reasoning_content`). Turn it off per request with `"chat_template_kwargs": {"enable_thinking": false}`. |
| Hugging Face token | **Set `HF_TOKEN`** (a read-only token is enough). The model is public, but Hugging Face throttles or blocks large anonymous downloads from shared IPs such as RunPod hosts ("Your IP address has downloaded a large amount without being logged in"). |
| Pods | Set `LLAMA_API_KEY`: a pod's proxy URL is public. |

All settings are environment variables; see [.runpod/hub.json](.runpod/hub.json) and the top of [docker/start.sh](docker/start.sh).

### Measured (2026-12-29, RTX PRO 6000, `UD-Q4_K_XL`)

| | Nemotron 3.5 Super (default) | Nemotron 3 Super |
|---|---|---|
| Generation (llama.cpp timings, single request) | ~92 tok/s | ~92 tok/s |
| HumanEval pass@1, reasoning off (1024 tokens) | **96.3%** (158/164), 2.2 s per task | 94.5% (155/164), 2.2 s per task |
| HumanEval pass@1, reasoning on (8192 tokens) | **98.2%** (161/164), 12.3 s per task | 97.0% (159/164), 9.4 s per task |

With reasoning on, all three Nemotron 3.5 failures hit the 8192-token limit (two runaway reasoning traces, one cut-off answer); none was a wrong answer.

Details and raw results: [docs/benchmarks/humaneval-summary.md](docs/benchmarks/humaneval-summary.md).

### Cold starts (Hub image)

| Start | What happens | Worker start → ready |
|---|---|---|
| First start, empty volume (or no volume) | Download from Hugging Face straight to the local disk, load. With a volume, the model is then copied to the volume **in the background** (~8 min on a global volume). | **1–7 min**, depending on the host: Nemotron 3.5 (87 GB) downloaded in 44 s once (ready after 55 s) and in 414 s another time (ready after ~7 min), both on 2026-12-29/30 |
| Later starts, model on the volume | Copy volume → local disk (one sequential reader per file, ~450–530 MB/s), load | **~3 min** (copy 161–173 s, load 10–50 s; 174 s on 2026-12-30) |

Add up to 1–3 min before the worker starts while RunPod finds a GPU and pulls the image: from a client's point of view a cold start takes **1–8 minutes** without a volume (measured: 7:24 with a slow download) and **about 3 minutes** with a volume holding the model. The Hugging Face download speed varied tenfold between hosts (with `HF_TOKEN` set), while the volume copy stayed at ~3 min: **attach a volume for predictable cold starts**; without one, the endpoint works too, just less predictably. FlashBoot (on by default) can resume a paused worker much faster, but is not guaranteed.

While a worker starts, RunPod's gateway holds requests (clients see a wait or a timeout, not an error page). Once it is up:

- `GET /ping`: 200 when ready (RunPod's health check; 204 while loading).
- `GET /health`: `{"status": "ready", "volume": "..."}`. `volume` is `seeding` while a first-start worker still copies the model to the volume. **Keep it running until `seeded`**, otherwise the next worker downloads again. Other values: `ready` (copied from the volume), `seeded`, `seed failed`, `none` (no volume).

Why not load straight from the volume: RunPod's global volume is a FUSE filesystem (`fuseblk`) that keeps nothing in the page cache, so llama.cpp's memory-mapped load read it at ~100 MB/s (~20 min for this model). Large sequential reads are fast; that is what the copy uses.

### Test your endpoint

The first request starts a worker; until it is ready, RunPod holds requests (expect a wait or a timeout on the first call, see [Cold starts](#cold-starts-hub-image)).

```bash
export RUNPOD_API_KEY=rp_...            # or: read -rsp "Key: " RUNPOD_API_KEY; export RUNPOD_API_KEY
EP=https://<ENDPOINT_ID>.api.runpod.ai

curl -s -H "Authorization: Bearer $RUNPOD_API_KEY" $EP/ping      # 200 when ready
curl -s -H "Authorization: Bearer $RUNPOD_API_KEY" $EP/health    # {"status": "ready", "volume": "..."}
curl -s -H "Authorization: Bearer $RUNPOD_API_KEY" $EP/v1/models

curl -s -H "Authorization: Bearer $RUNPOD_API_KEY" -H "Content-Type: application/json" \
  $EP/v1/chat/completions -d '{
    "model": "nemotron",
    "messages": [{"role": "user", "content": "Write a Python one-liner to reverse a string."}],
    "max_tokens": 200,
    "chat_template_kwargs": {"enable_thinking": false}
  }'
```

Drop `chat_template_kwargs` to get reasoning (returned as `reasoning_content`); add `"stream": true` for server-sent events. With the repo checked out, `scripts/hub.sh check` runs all of this in one go.

### Daily use (Hub endpoint)

Put the endpoint ID next to your key in `.env` (both optional; the script asks otherwise, without echoing the key):

```bash
RUNPOD_API_KEY=rp_...        # a key that may call the endpoint is enough
HUB_ENDPOINT_ID=<endpoint-id>
```

| Command | What it does |
|---|---|
| `scripts/hub.sh wait` | Start a worker if none runs and wait until it is ready (beeps). Use it to warm up before you start working. |
| `scripts/hub.sh poll` | Show `/ping` + `/health` every 15 s with elapsed time (Ctrl+C to stop). |
| `scripts/hub.sh check` | Smoke test: model info, reasoning off, reasoning on, streaming. |
| `scripts/hub.sh seeded` | After a first start: keep the worker busy until the volume is seeded. |
| `scripts/hub.sh health` | One `/health` call. |

There is no need to keep a worker running: a cold start takes ~3 minutes with a volume (1–8 without) and the endpoint's **idle timeout** decides how long a worker stays after the last request. Recommended endpoint settings:

| Setting | Value | Why |
|---|---|---|
| Active (min) workers | 0 | An active worker bills around the clock. |
| Max workers | 1 | `LLAMA_PARALLEL=1` serves one request at a time. |
| Idle timeout | 600–1800 s | Longer = fewer cold starts after breaks, but up to that long idle billing after the last request. |
| Initialization timeout | 1800 s or more | A first start downloads ~84 GB; a shorter limit can restart the worker mid-download. |
| FlashBoot | on | Can resume a paused worker in seconds; free, not guaranteed. |
| Expose HTTP ports | 80 | The proxy and `/ping` listen there. |

If you prefer a worker that stays up until you stop it, `warmup.sh` works for this endpoint too (it needs a key that may edit the endpoint, e.g. the one used for `flash deploy`):

```bash
WARMUP_MAX_WORKERS=1 WARMUP_EXIT_MAX_WORKERS=1 bash warmup.sh <endpoint-id>   # Ctrl+C sets min workers back to 0
```

## What You Get

- One-file RunPod Flash deployment in [nemotron.py](nemotron.py)
- One-time remote seeding job that downloads the model and builds `llama-server` on the volume: `python nemotron.py seed`
- OpenAI-compatible `llama-server` endpoint on RTX Pro 6000 Blackwell (96 GB VRAM)
- Copy-paste integration guides for Claude Code, OpenCode, and Mistral Vibe in [docs/integrations](docs/integrations)

## Performance

Benchmarked over 19 consecutive requests (300 output tokens, 26 prompt tokens) on RTX Pro 6000 Blackwell (96 GB VRAM):

| Metric | Mean | stdev | p50 | p99 |
|--------|------|-------|-----|-----|
| Generation speed | **81.7 tok/s** | 0.8 | 81.4 | 82.8 |
| Prompt speed | **359.7 tok/s** | 1.6 | 359.7 | 363.0 |
| Generation latency (300 tokens) | **3.67 s** | 37 ms | 3.69 s | 3.72 s |

Variance is negligible — the GPU is fully saturated and consistent. For reference, most 70B model deployments run 40–60 tok/s. Nemotron-Super-120B is a sparse MoE with only 12B active parameters, which explains the speed despite the 120B parameter count.

## Prerequisites

- RunPod account with Flash access
- Hugging Face token with access to `unsloth/NVIDIA-Nemotron-3-Super-120B-A12B-GGUF`
- Python 3.11+

> **New to RunPod?** Sign up via [runpod.io?ref=nqca85x5](https://runpod.io?ref=nqca85x5) to get **$5 free credit**. It also supports this repo with RunPod credits — thank you!

See the [RunPod Flash getting started guide](https://www.runpod.io/blog/introducing-flash-run-gpu-workloads-on-runpod-serverless-no-docker-required#get-started) for account setup and API key configuration.

```bash
pip install runpod-flash
flash login
```

## Setup (One Time)

**1. Export credentials:**

```bash
export RUNPOD_API_KEY="rp_your_runpod_key"
export HF_TOKEN="hf_your_huggingface_token"
```

**2. Seed the model and build `llama-server` into the network volume:**

```bash
HF_TOKEN=hf_... python nemotron.py seed
```

This starts a temporary remote worker that:
1. Builds `llama-server` from source and caches the binary to the volume
2. Downloads the GGUF shards (~84 GB) from Hugging Face into the volume

Both steps are idempotent — re-running `seed` skips anything already present and returns immediately. Cold starts after seeding restore the binary from the volume and load the model into VRAM, with no download or build step. Latest benchmark snapshot (2026-03-29): 00:22–08:12 from `warmup.sh` start to `Ready and stable`, avg 02:00. See [Cold Starts](#cold-starts-and-flashboot-limitation) for details.

**CLI options:**

```bash
python nemotron.py seed                          # skip if binary and model already present
python nemotron.py seed --clean-binary           # force rebuild of llama-server (~10 min)
python nemotron.py seed --clean-model            # re-download model (~84 GB)
python nemotron.py seed --clean-binary --clean-model  # full rebuild + re-download
```

**Why seeding is necessary:** RunPod serverless workers are stateless — they boot from a fresh container every time. The network volume persists across workers, so the model and binary are available immediately on every cold start without re-downloading or recompiling.

**Network volume cost:** ~$0.07/GB/month on RunPod, so the 100 GB volume costs approximately **$7/month** regardless of whether any workers are running. This is a fixed baseline cost on top of per-second GPU charges.

**3. Create your deployment environments:**

```bash
flash env create develop
flash env create staging
flash env create production
```

## Development Workflow

```
flash run  →  iterate locally  →  flash deploy --env production
```

**Local dev with live GPU workers:**

```bash
flash run
# or pre-provision to avoid cold starts on first request:
flash run --auto-provision
```

`flash run` starts a local dev server at `localhost:8888`, provisions real GPU workers on RunPod, and hot-reloads on code changes. Ctrl+C shuts everything down and cleans up remote resources automatically.

**Trigger provisioning** by hitting any endpoint — the worker is not spun up until the first request:

```bash
curl http://localhost:8888/nemotron/v1/models
```

The URL pattern is `http://localhost:8888/<function-name>/<route>`. This first request will block while the worker boots and loads the model (~20–30 min on first cold start while building llama-server, then variable warmup for subsequent starts depending on cache/state; latest snapshot: 00:22–08:12, avg 02:00).

**Test inference:**

```bash
curl http://localhost:8888/nemotron/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{"messages": [{"role": "user", "content": "Hello"}], "max_tokens": 50}'
```

**Deploy when ready:**

```bash
flash deploy --env develop      # test on dedicated dev environment
flash deploy --env staging      # pre-production check
flash deploy --env production   # live
```

**Inspect environments:**

```bash
flash env list
flash env get production
flash undeploy list
```

## Worker Debugging

### Checking Endpoint Health (No SSH)

```bash
# Is the endpoint up and model/binary present?
curl https://<your-endpoint-url>/health
# → {"status": "ready"}          — model loaded, safe to send requests
# → {"status": "warming_up"}     — llama-server process started, still loading model (~3-5 min)
# → {"status": "cold"}           — worker up but warmup not triggered yet (call /warmup)
# → {"status": "missing_binary"} — run /admin/install
# → {"status": "missing_model"}  — run HF_TOKEN=hf_... python nemotron.py seed
```

### Admin Endpoints

```bash
# Trigger llama-server install (uses volume cache if available, otherwise builds ~5-10 min)
curl -X POST https://<your-endpoint-url>/admin/install \
  -H "Content-Type: application/json" -H "Authorization: Bearer <token>" -d '{}'

# Force a full rebuild and recache (e.g. after updating the build script)
curl -X POST https://<your-endpoint-url>/admin/install \
  -H "Content-Type: application/json" -H "Authorization: Bearer <token>" -d '{"force": true}'
```

`/admin/install` returns `returncode`, truncated stdout/stderr, and whether the binary and volume cache are present.

### Getting an SSH Connection

1. Go to [console.runpod.io](https://console.runpod.io)
2. Navigate to **Serverless** in the left sidebar
3. Find **nemotron** (the endpoint provisioned by `flash run` or `flash deploy`)
4. Click **Workers** tab
5. Find a worker with status **Running** and click it
6. In the side panel, click the **Connect** tab
7. Copy the SSH command and paste it into your terminal

### Checking llama-server (SSH)

```bash
# Is the binary present?
/app/llama-server --version

# Is the volume-cached binary present?
ls -lh /runpod-volume/cache/llama-server

# Is it already running?
pgrep -a llama-server

# Check GPU memory usage
nvidia-smi
```

### Installing llama-server if Missing (SSH)

```bash
bash /app/patches/install_llama_server.sh
```

The script checks the volume cache first — if a cached binary exists it copies it in seconds. Only falls through to a full build (~5–10 min) if neither local nor cached binary is present.

If `patches/` is not on the container (startScript never ran), copy-paste this directly:

```bash
set -euo pipefail
BINARY="/app/llama-server"
VOLUME_CACHE="/runpod-volume/cache/llama-server"

if [[ -x "${VOLUME_CACHE}" ]] && "${VOLUME_CACHE}" --version &>/dev/null; then
    echo "==> Restoring from volume cache"
    cp "${VOLUME_CACHE}" "${BINARY}"
    chmod +x "${BINARY}"
    "${BINARY}" --version
else
    pip install "cmake>=3.28"
    BUILD_DIR="/tmp/llama-cpp-build"
    rm -rf "${BUILD_DIR}"
    git clone --depth 1 https://github.com/ggml-org/llama.cpp.git "${BUILD_DIR}"
    cmake "${BUILD_DIR}" -B "${BUILD_DIR}/build" \
        -DBUILD_SHARED_LIBS=OFF -DGGML_CUDA=ON \
        -DCMAKE_CUDA_ARCHITECTURES="80"
    cmake --build "${BUILD_DIR}/build" --config Release -j$(nproc) --target llama-server
    cp "${BUILD_DIR}/build/bin/llama-server" "${BINARY}"
    chmod +x "${BINARY}"
    mkdir -p "$(dirname "${VOLUME_CACHE}")"
    cp "${BINARY}" "${VOLUME_CACHE}"
    chmod +x "${VOLUME_CACHE}"
    rm -rf "${BUILD_DIR}"
    "${BINARY}" --version
fi
```

If a volume cache exists from a previous worker, this completes in seconds. Otherwise it's a full build (~5–10 min) and caches the result for future workers.

### Starting llama-server Manually

**Important:** do not offload layers to CPU — it explodes the compute buffer from ~282 MiB to ~2,500 MiB and causes CUDA OOM. Keep all layers on GPU and move the KV cache to RAM instead:

```bash
# Loading time is variable by cache/worker state.
# Latest warmup snapshot: 00:22–08:12 (avg 02:00) from warmup start to ready.
/app/llama-server \
  --model /runpod-volume/models/UD-Q4_K_XL/NVIDIA-Nemotron-3-Super-120B-A12B-UD-Q4_K_XL-00001-of-00003.gguf \
  --host 127.0.0.1 --port 8081 \
  --n-gpu-layers 99 \
  --no-kv-offload \
  --parallel 1 \
  --ctx-size 32768 \
  --flash-attn on &

until curl -s http://127.0.0.1:8081/health | grep -q "ok"; do echo "waiting..."; sleep 5; done && echo "Ready"
```

### Testing Inference

```bash
# Quick health check
curl -s http://127.0.0.1:8081/health

# List models
curl -s http://127.0.0.1:8081/v1/models | python3 -m json.tool

# Chat completion
curl -s http://127.0.0.1:8081/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{"model":"nemotron","messages":[{"role":"user","content":"Say hello in one sentence."}],"max_tokens":50}' \
  | python3 -m json.tool
```

## Daily Usage: warmup.sh

Run [warmup.sh](warmup.sh) at the start of each session and keep it running in a terminal. It scales the endpoint to 1 worker, waits until the model is loaded, then keeps the worker alive. Press **Ctrl+C** when done — it automatically scales back to 0 workers and billing stops.

```bash
RUNPOD_API_KEY=rp_... bash warmup.sh
```

Output during a session:

```
==> Scaling endpoint to 1 worker (max 2 for overflow)...
==> Triggering warmup...
==> Waiting for model to load (polling every 10s, keeping worker alive)...
    09:01:12 — cold
    09:01:22 — warming_up
    09:01:32 — warming_up
    ...
    09:04:01 — ready

==> Ready! Nemotron is loaded and serving requests.
    Keep this terminal open — Ctrl+C will scale down the endpoint and stop billing.
```

**Do not close this terminal while working.** When you press Ctrl+C, the endpoint scales to 0 and no GPU is allocated until you run warmup.sh again.

## Benchmarking

Run [scripts/bench.sh](scripts/bench.sh) against a live endpoint to measure generation speed and latency:

```bash
bash scripts/bench.sh          # 20 requests, loads RUNPOD_API_KEY from .env
bash scripts/bench.sh 40       # 40 requests
```

Output per run (to stderr) + aggregate statistics (to stdout):

```
Benchmarking https://hf1ui3wrdsa31u.api.runpod.ai
  n=20

  run   1/20  gen=81.3 tok/s
  run   2/20  gen=81.1 tok/s
  ...

=== Benchmark Results (n=20) ===

Generation speed (n=20):
  mean=81.2 tok/s  stdev=0.2 tok/s
  min=80.8 tok/s  p50=81.2 tok/s  p90=81.5 tok/s  p99=81.6 tok/s  max=81.6 tok/s
...
```

The script reads `RUNPOD_API_KEY` from the environment or `.env`. Override the endpoint with `NEMOTRON_ENDPOINT=https://...`.

## Cold Starts and FlashBoot Limitation

### Current Snapshot (2026-03-29)

Measured from `warmup.sh` start until `Ready and stable` in `docs/benchmarks/warmup-*.log`.

- All ready runs: **22 samples**
  min **00:22**, max **08:12**, avg **02:00**, median **01:32**
- Benchmark-labeled runs (excluding `probe-*` and `verify-*`): **17 samples**
  min **00:22**, max **05:29**, avg **01:44**, median **01:29**

Tracked artifacts:

- [docs/benchmarks/cold-start-times.csv](docs/benchmarks/cold-start-times.csv)
- [docs/benchmarks/cold-start-summary.md](docs/benchmarks/cold-start-summary.md)

Refresh command (use this after weekday reruns):

```bash
python scripts/coldstart_stats.py
```

Capture new weekday samples with:

```bash
WARMUP_LOG_FILE="docs/benchmarks/warmup-weekday-$(date +%Y-%m-%d-%H%M%S).log" \
bash warmup.sh c1fb77ul6l2dw2
```

Cold start cost (model load from network volume into GPU VRAM):

- **First cold start ever**: ~20–30 min — builds llama-server from source (~5–10 min) + loads 79 GiB model. Binary is then cached to `/runpod-volume/cache/llama-server`.
- **Subsequent cold starts (before preload optimization)**: ~16m30s — restores binary from volume cache (seconds) + reads 79 GiB from network volume into page cache + transfers ~60 GiB of GPU weights to VRAM over PCIe.
- **Subsequent cold starts (with preload optimization)**: ~8m45s — `install_llama_server.sh` pre-reads all GGUF shards using 4 concurrent `dd` streams per shard (12 parallel readers total) into Linux page cache before starting llama-server. CUDA DMA then hits RAM at ~50 GB/s instead of the network volume at ~200 MB/s. Measured: DDR peaks at ~45 GB page cache, VRAM 79 GB fully loaded at 8m45s.

**Why the load takes so long:** The bottleneck is two sequential I/O steps: (1) network volume → CPU RAM at ~200 MB/s (~6–8 min for 79 GiB), then (2) CPU RAM → VRAM over PCIe Gen4 x16 at ~15–20 GB/s real throughput (~3–4 min for ~60 GiB of GPU weights). The parallel preload addresses step 1 by saturating available volume throughput across all three shards simultaneously, then step 2 proceeds entirely from page cache.

**Why not FlashBoot?** FlashBoot would snapshot the warm worker and restore it in ~10s on the next cold start — eliminating the 8–10 min wait. However, the Flash load balancer force-kills idle workers after ~5 minutes, before RunPod can write the snapshot. This makes FlashBoot unreliable for this setup and it is currently disabled.

**Why always-on workers?** With `workers=(0,2)` and no active requests, the Flash LB scaler aggressively kills workers within ~5 minutes regardless of `idle_timeout`. Sending keepalive requests during model loading prevents premature shutdown, but once the model is warm you need at least 1 worker kept alive by the scaler. The warmup.sh script manages this by scaling to `workers=(1,2)` at session start and back to `workers=(0,2)` on Ctrl+C.

## Context and Memory

Default: `--ctx-size 32768`, all layers on GPU.

**Minimum RAM:** 128 GB. The 84 GB GGUF is `mmap`'d, so the kernel keeps a full copy in system RAM as page cache alongside the VRAM copy (~84 GB page cache + OS overhead). 64 GB is not enough.

**Tested context: 131072 (128k tokens).** This is not the model's limit: llama.cpp reports `n_ctx_train: 1048576` (1M tokens) for this GGUF. Larger contexts are untested here. The KV cache is small because only 8 of the layers are full attention; the rest are Mamba2 SSM with fixed-size recurrent state (~659 MiB regardless of context length). At 128k ctx the KV cache is ~781 MiB in VRAM, leaving ~31 GB headroom.

For 128k context:

```bash
--n-gpu-layers 99 --no-kv-offload --ctx-size 131072 --parallel 1
```

## Cost Notes

- **GPU**: RTX Pro 6000 Blackwell (96 GB VRAM) — only GPU with enough VRAM that isn't cost-prohibitive. A100/H100 80GB OOM on this model; H200/B200 work but cost 3–4× more with no benefit.
- **Price**: ~$1.69/hr on RTX Pro 6000 Blackwell
- **Billing**: only while a worker is running. The warmup.sh script starts/stops billing automatically.
- **Estimated cost**: 8h/day × $1.69 × 22 working days ≈ **~$297/month**
- **Fixed baseline**: network volume ~$7/month regardless of GPU usage
- **Network volume**: 100 GB at ~$0.07/GB/month

<details>
<summary>Aside: running this model on your own hardware (March 2026 snapshot prices, no accuracy guarantee)</summary>

The RTX Pro 6000 Blackwell (96 GB GDDR7) is the same GPU used on RunPod and fits in a standard full-tower desktop. It requires a 1600W ATX 3.0 PSU (600W TDP) and a workstation platform to support enough RAM.

**Why you need a workstation platform:** Running an 84 GB GGUF with mmap keeps a full copy of the model in system RAM as a page cache alongside the VRAM copy — you need at least 128 GB RAM. Consumer platforms (AM5, LGA1851) support up to 192 GB, which works. Threadripper PRO on WRX90 supports up to 2 TB DDR5 ECC if you need headroom for longer context or other workloads.

**Estimated build cost (March 2026):**

| Component | Choice | ~Price |
|-----------|--------|--------|
| GPU | RTX PRO 6000 Blackwell 96GB (PNY) | $7,999 |
| CPU | Threadripper PRO 9955WX (16-core Zen 5) | $1,649 |
| Motherboard | ASUS Pro WS WRX90E-SAGE SE (EEB) | $1,247 |
| RAM | 256GB DDR5 ECC RDIMM (8×32GB) | ~$3,500–4,500 |
| NVMe | Samsung 990 PRO 4TB | $699 |
| PSU | ASUS ROG Thor 1600W Titanium | $753 |
| Case + cooler | Full-tower EEB + TR5 cooler | ~$400 |
| **Total** | | **~$16,000–17,500** |

RAM is the biggest wildcard — DDR5 RDIMM prices rose sharply in early 2026.

**Break-even vs RunPod at $1.69/hr:**

| Usage | RunPod/month | Break-even |
|-------|-------------|-----------|
| 100 hrs/month | $169 | ~8 years |
| 200 hrs/month | $338 | ~4 years |
| 400 hrs/month | $676 | ~2 years |
| 24/7 | $1,217 | ~14 months |

For occasional coding assistant use, RunPod is cheaper for 3–4 years. The hardware makes sense for heavy daily use (300+ hrs/month), data privacy requirements, or zero cold-start latency.

</details>

## Known Limitations

- **Live deployment not yet fully verified** — this repo is under active debugging. Core seeding and deployment flows work, but behavior on first cold start after a fresh volume may differ.
- **Streaming supported** — SSE streaming works through the Flash LB via `StreamingResponse`. Set `stream: true` in your client; Claude Code and OpenCode do this by default. See [docs/streaming.md](docs/streaming.md).
- **EU-RO-1 only** — RunPod Flash serverless is currently restricted to the EU-RO-1 datacenter. Expect higher latency from outside Europe.

## Integration Guides

- Claude Code: [docs/integrations/claude-code.md](docs/integrations/claude-code.md)
- OpenCode: [docs/integrations/opencode.md](docs/integrations/opencode.md)
- Mistral Vibe: [docs/integrations/mistral-vibe.md](docs/integrations/mistral-vibe.md)

### Open WebUI

```bash
WEBUI_AUTH=False \
AIOHTTP_CLIENT_TIMEOUT_MODEL_LIST=60 \
AIOHTTP_CLIENT_TIMEOUT=300 \
OPENAI_API_KEY=$RUNPOD_API_KEY \
OPENAI_API_BASE_URL=https://<RUNPOD_ID>.api.runpod.ai/v1 \
open-webui serve
```

Replace `<RUNPOD_ID>` with your endpoint ID from the RunPod console. The extended timeouts are required because model list and completion requests can take longer than the default limits on a 120B model.

---

*This is an independent community project. Not affiliated with, endorsed by, or sponsored by RunPod or NVIDIA. RunPod and NVIDIA Nemotron are trademarks of their respective owners.*
