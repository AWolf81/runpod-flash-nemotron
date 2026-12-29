#!/usr/bin/env bash
# Entry point of the RunPod Hub / template image (see Dockerfile).
#
# 1. Start the proxy on $PORT right away, so RunPod's /ping sees "initializing" (204).
# 2. Download the GGUF into the volume if it is not there yet.
# 3. Pre-read the shards into page cache (much faster cold starts from a network volume).
# 4. Start llama-server on 127.0.0.1:$LLAMA_PORT. The proxy reports 200 once it is ready.
set -uo pipefail

# ── Settings (all overridable as template env vars) ──────────────────────────
HF_REPO="${HF_REPO:-unsloth/NVIDIA-Nemotron-3-Super-120B-A12B-GGUF}"
QUANT="${QUANT:-UD-Q4_K_XL}"
MODEL_ALIAS="${MODEL_ALIAS:-nemotron}"
LLAMA_CTX_SIZE="${LLAMA_CTX_SIZE:-131072}"
LLAMA_PARALLEL="${LLAMA_PARALLEL:-1}"
LLAMA_N_GPU_LAYERS="${LLAMA_N_GPU_LAYERS:-99}"
LLAMA_FLASH_ATTN="${LLAMA_FLASH_ATTN:-on}"
LLAMA_EXTRA_ARGS="${LLAMA_EXTRA_ARGS:-}"
LLAMA_API_KEY="${LLAMA_API_KEY:-}"
PRELOAD="${PRELOAD:-1}"
export PORT="${PORT:-80}"
export LLAMA_PORT="${LLAMA_PORT:-8081}"
export STATUS_FILE="${STATUS_FILE:-/tmp/nemotron-status}"

LLAMA_BIN="${LLAMA_BIN:-/app/llama-server}"
APP_DIR="$(cd "$(dirname "$0")" && pwd)"

status() { echo "$*" > "${STATUS_FILE}"; echo "==> $*"; }

# ── Where the model lives ────────────────────────────────────────────────────
# Serverless network volume: /runpod-volume. Pod volume: /workspace.
if [[ -n "${MODEL_ROOT:-}" ]]; then
    :
elif [[ -d /runpod-volume ]]; then
    MODEL_ROOT=/runpod-volume
elif [[ -d /workspace ]]; then
    MODEL_ROOT=/workspace
else
    MODEL_ROOT=/models
    echo "WARNING: no volume found (/runpod-volume or /workspace)."
    echo "         The model is downloaded to the container disk on EVERY start."
fi
REPO_SLUG="${HF_REPO//\//--}"
MODEL_DIR="${MODEL_ROOT}/models/${REPO_SLUG}/${QUANT}"

# ── 1. Proxy ─────────────────────────────────────────────────────────────────
status "starting"
python3 "${APP_DIR}/handler.py" &
PROXY_PID=$!

shutdown() { kill "${LLAMA_PID:-}" "${PROXY_PID}" 2>/dev/null; exit 0; }
trap shutdown SIGTERM SIGINT

# ── 2. Download (once per volume) ────────────────────────────────────────────
# A lock so that two workers sharing one volume don't download at the same time.
mkdir -p "${MODEL_DIR}"
LOCK="${MODEL_DIR}/.download.lock"
exec 9>"${LOCK}"
status "downloading ${HF_REPO} ${QUANT} to ${MODEL_DIR}"
if ! flock -w 7200 9; then
    echo "WARNING: could not get the download lock after 2h, downloading anyway"
fi
MODEL_PATH="$(python3 "${APP_DIR}/download.py" "${HF_REPO}" "${QUANT}" "${MODEL_DIR}" | tail -n 1)"
DL_RC=$?
flock -u 9
if [[ ${DL_RC} -ne 0 || ! -f "${MODEL_PATH}" ]]; then
    status "error: model download failed (repo=${HF_REPO} quant=${QUANT})"
    # Keep the proxy up so the error is visible on /health instead of a crash loop.
    wait "${PROXY_PID}"
    exit 1
fi
echo "    model: ${MODEL_PATH}"

# ── 3. Pre-read shards into page cache ───────────────────────────────────────
# Network volumes read at ~200 MB/s per stream; parallel reads fill the page
# cache much faster, then llama-server loads from RAM.
# Measured on the Flash deployment: ~16.5 min -> ~8.75 min cold start.
if [[ "${PRELOAD}" == "1" ]]; then
    status "preloading model into page cache"
    preload_pids=()
    for f in "$(dirname "${MODEL_PATH}")"/*"${QUANT}"*.gguf; do
        [[ -f "$f" ]] || continue
        size=$(stat -c %s "$f")
        blocks=$(( size / 134217728 + 1 ))      # 128 MiB blocks
        per=$(( (blocks + 3) / 4 ))
        for i in 0 1 2 3; do
            dd if="$f" of=/dev/null bs=128M skip=$(( i * per )) count="${per}" status=none &
            preload_pids+=($!)
        done
    done
    # Only wait for the dd readers, never for the proxy.
    [[ ${#preload_pids[@]} -gt 0 ]] && wait "${preload_pids[@]}"
fi

# ── 4. llama-server ──────────────────────────────────────────────────────────
status "loading model into GPU"
args=(
    --model "${MODEL_PATH}"
    --alias "${MODEL_ALIAS}"
    --host 127.0.0.1 --port "${LLAMA_PORT}"
    --n-gpu-layers "${LLAMA_N_GPU_LAYERS}"
    --ctx-size "${LLAMA_CTX_SIZE}"
    --parallel "${LLAMA_PARALLEL}"
    --flash-attn "${LLAMA_FLASH_ATTN}"
    --jinja
)
[[ -n "${LLAMA_API_KEY}" ]] && args+=(--api-key "${LLAMA_API_KEY}")
# shellcheck disable=SC2206
[[ -n "${LLAMA_EXTRA_ARGS}" ]] && args+=(${LLAMA_EXTRA_ARGS})

echo "    ${LLAMA_BIN} ${args[*]//${LLAMA_API_KEY:-__none__}/***}"
"${LLAMA_BIN}" "${args[@]}" &
LLAMA_PID=$!

# Report "ready" in the status file once the server answers, for logs.
(
    until curl -sf "http://127.0.0.1:${LLAMA_PORT}/health" >/dev/null; do
        kill -0 "${LLAMA_PID}" 2>/dev/null || exit 0
        sleep 5
    done
    status "ready"
) &

wait "${LLAMA_PID}"
RC=$?
status "error: llama-server exited with code ${RC}"
kill "${PROXY_PID}" 2>/dev/null
exit "${RC}"
