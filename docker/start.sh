#!/usr/bin/env bash
# Entry point of the RunPod Hub / template image (see Dockerfile).
#
# 1. Start the proxy on $PORT right away, so RunPod's /ping sees "initializing" (204).
# 2. Get the model onto the worker's LOCAL container disk, the fastest place to
#    load it from:
#      - model already on the volume  -> parallel copy volume -> local disk
#      - not on the volume yet         -> download HF -> local disk, then seed
#                                         the volume in the background
#      - no volume (or MODEL_SOURCE=hf) -> download HF -> local disk
#    Falls back to loading straight from the volume when the local disk is too
#    small (or LOCAL_COPY=0), with the page-cache preload as before.
# 3. Start llama-server on 127.0.0.1:$LLAMA_PORT. The proxy reports 200 once it is ready.
#
# Why: on RunPod's global volume nothing stays in the page cache, so the old
# preload + mmap read the 84 GB twice at ~100-160 MB/s (~20 min). Measured
# 2026-12-29: download 7:22, preload 8:40, load 11:27. A local copy is read once
# in parallel and then loads from local disk.
set -uo pipefail

# ── Settings (all overridable as template env vars) ──────────────────────────
# Default: Nemotron 3.5 Super (text only; the vision projector is not loaded).
# Measured 2026-12-29 vs 3 Super: HumanEval 96.3/98.2% vs 94.5/97.0%, same speed.
HF_REPO="${HF_REPO:-unsloth/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-GGUF}"
QUANT="${QUANT:-UD-Q4_K_XL}"
MODEL_ALIAS="${MODEL_ALIAS:-nemotron}"
LLAMA_CTX_SIZE="${LLAMA_CTX_SIZE:-131072}"
LLAMA_PARALLEL="${LLAMA_PARALLEL:-1}"
LLAMA_N_GPU_LAYERS="${LLAMA_N_GPU_LAYERS:-99}"
LLAMA_FLASH_ATTN="${LLAMA_FLASH_ATTN:-on}"
LLAMA_EXTRA_ARGS="${LLAMA_EXTRA_ARGS:-}"
LLAMA_API_KEY="${LLAMA_API_KEY:-}"
MODEL_SOURCE="${MODEL_SOURCE:-auto}"      # auto | volume | hf
LOCAL_COPY="${LOCAL_COPY:-auto}"          # auto | 1 | 0  (use the local container disk)
LOCAL_ROOT="${LOCAL_ROOT:-/local-models}" # on the container disk
COPY_BS_MB="${COPY_BS_MB:-8}"             # volume -> local read size; one reader per file, all files at once
                                          # (8 readers x 64 MiB per file failed with ENOMEM on the global volume)
SEED_VOLUME="${SEED_VOLUME:-1}"           # copy a fresh download to the volume in the background
PRELOAD="${PRELOAD:-1}"                   # only used when loading straight from the volume
export PORT="${PORT:-80}"
export LLAMA_PORT="${LLAMA_PORT:-8081}"
export STATUS_FILE="${STATUS_FILE:-/tmp/nemotron-status}"
export VOLUME_STATUS_FILE="${VOLUME_STATUS_FILE:-/tmp/nemotron-volume-status}"

LLAMA_BIN="${LLAMA_BIN:-/app/llama-server}"
APP_DIR="$(cd "$(dirname "$0")" && pwd)"
T0=$(date +%s)

status() { echo "$*" > "${STATUS_FILE}"; echo "==> [$(( $(date +%s) - T0 ))s] $*"; }
# Volume state for GET /health: none | ready | seeding | seeded | seed failed | not seeded
vol_status() { echo "$*" > "${VOLUME_STATUS_FILE}"; }
gib() { awk -v b="$1" 'BEGIN{printf "%.1f GiB", b/1073741824}'; }

# First shard (or the single file) of the quant in a directory.
find_model() {
    find "$1" -type f -name "*${QUANT}*.gguf" ! -iname "*mmproj*" 2>/dev/null \
        | sort | awk '/-00001-of-/{print; found=1; exit} {first = first ? first : $0} END{if(!found && first) print first}'
}
model_files() { find "$1" -type f -name "*${QUANT}*.gguf" ! -iname "*mmproj*" 2>/dev/null | sort; }
dir_bytes() { local t=0 s; while read -r f; do s=$(stat -c %s "$f"); t=$((t + s)); done < <(model_files "$1"); echo "$t"; }
free_bytes() { mkdir -p "$1"; df --output=avail -B1 "$1" | tail -n 1 | tr -d ' '; }

# ── Volume ───────────────────────────────────────────────────────────────────
# Serverless network/global volume: /runpod-volume. Pod volume: /workspace.
VOLUME_ROOT="${MODEL_ROOT:-}"
if [[ -z "${VOLUME_ROOT}" ]]; then
    if [[ -d /runpod-volume ]]; then VOLUME_ROOT=/runpod-volume
    elif [[ -d /workspace ]]; then VOLUME_ROOT=/workspace
    fi
fi
REPO_SLUG="${HF_REPO//\//--}"
LOCAL_DIR="${LOCAL_ROOT}/${REPO_SLUG}/${QUANT}"
VOL_DIR=""
[[ -n "${VOLUME_ROOT}" ]] && VOL_DIR="${VOLUME_ROOT}/models/${REPO_SLUG}/${QUANT}"
MARKER_NAME=".complete"

if [[ "${MODEL_SOURCE}" == "auto" ]]; then
    MODEL_SOURCE=$([[ -n "${VOL_DIR}" ]] && echo volume || echo hf)
fi
if [[ "${MODEL_SOURCE}" == "volume" && -z "${VOL_DIR}" ]]; then
    echo "WARNING: MODEL_SOURCE=volume but no volume is mounted; using hf"
    MODEL_SOURCE=hf
fi

# ── 1. Proxy ─────────────────────────────────────────────────────────────────
status "starting"
python3 "${APP_DIR}/handler.py" &
PROXY_PID=$!

# Remove this worker's half-written seed files, so a stopped seed (scale-down,
# rollout) leaves no orphan on the volume. Seen 2026-12-30: 22.9 GB .partial left.
clean_own_partials() {
    [[ -n "${VOL_DIR:-}" && -d "${VOL_DIR}" ]] || return 0
    find "${VOL_DIR}" -name "*.partial-${HOSTNAME:-$$}" -delete 2>/dev/null
}
shutdown() {
    if [[ -n "${SEED_PID:-}" ]]; then
        pkill -P "${SEED_PID}" 2>/dev/null   # the cp inside the seeding subshell
        kill "${SEED_PID}" 2>/dev/null
        clean_own_partials
    fi
    kill "${LLAMA_PID:-}" "${PROXY_PID}" 2>/dev/null
    exit 0
}
trap shutdown SIGTERM SIGINT

fail() {
    status "error: $*"
    # Keep the proxy up so the error is visible in the logs instead of a crash loop.
    wait "${PROXY_PID}"
    exit 1
}

# Download HF -> $1. Prints nothing; sets MODEL_PATH.
hf_download() {
    status "downloading ${HF_REPO} ${QUANT} to $1"
    MODEL_PATH="$(python3 "${APP_DIR}/download.py" "${HF_REPO}" "${QUANT}" "$1" | tail -n 1)"
    [[ -f "${MODEL_PATH}" ]] || fail "model download failed (repo=${HF_REPO} quant=${QUANT})"
}

# huggingface_hub downloads to <dir>/.cache/.../*.incomplete and then moves the
# file into place. On the global volume (FUSE) that move is a copy and the
# .incomplete source stays: 86 GB of leftovers seen 2026-12-30. The .complete
# marker, not HF's cache, decides what is on the volume, so drop the cache.
drop_hf_cache() { rm -rf "$1/.cache"; }

# Leftovers from seeds that were stopped hard (no SIGTERM cleanup). A running
# seed of ~87 GB takes ~10 min; anything untouched for 2 h is dead.
clean_stale_partials() {
    find "${VOL_DIR}" -name "*.partial-*" -mmin +120 -print -delete 2>/dev/null \
        | sed 's/^/    removed stale seed file: /'
}

# ── Volume marker ────────────────────────────────────────────────────────────
# ${VOL_DIR}/.complete lists "<bytes> <relative path>" for every model file.
# It is the source of truth for later workers: on the global volume (fuseblk)
# a fresh host can see a stale directory listing for files another host just
# wrote (2026-12-29: first copy saw 46.5 of 78 GiB), so never rely on `find`
# there. Older markers list only paths; sizes are then taken with stat.

# write_marker <dir with the authoritative files>
write_marker() {
    local src="$1" f
    model_files "${src}" | while read -r f; do
        printf '%s %s\n' "$(stat -c %s "$f")" "${f#"${src}"/}"
    done > "${VOL_DIR}/${MARKER_NAME}.tmp-${HOSTNAME:-$$}" \
      && mv -f "${VOL_DIR}/${MARKER_NAME}.tmp-${HOSTNAME:-$$}" "${VOL_DIR}/${MARKER_NAME}"
}

# Print "<bytes> <relative path>" for the files on the volume, from the marker.
vol_list() {
    local a b
    while read -r a b; do
        [[ -z "$a" ]] && continue
        if [[ -z "$b" ]]; then          # old marker: path only
            printf '%s %s\n' "$(stat -c %s "${VOL_DIR}/$a" 2>/dev/null || echo 0)" "$a"
        else
            printf '%s %s\n' "$a" "$b"
        fi
    done < "${VOL_DIR}/${MARKER_NAME}"
}
vol_bytes() { vol_list | awk '{t += $1} END {print t + 0}'; }

# copy_one <src file> <dst file> <expected bytes> <MiB per read>
# Sequential read to EOF, then size check. On the FUSE volume a file another
# host just wrote can look short/missing for a moment: wait and try again.
copy_one() {
    local src="$1" dst="$2" want="$3" bs_mb="$4" try got
    mkdir -p "$(dirname "${dst}")"
    for try in 1 2 3; do
        if [[ "$(stat -c %s "${src}" 2>/dev/null)" == "${want}" ]]; then
            dd if="${src}" of="${dst}" bs="${bs_mb}M" iflag=fullblock status=none
            got=$(stat -c %s "${dst}" 2>/dev/null || echo 0)
            [[ "${got}" == "${want}" ]] && return 0
            echo "    ${src##*/}: copied ${got} of ${want} bytes (try ${try})"
        else
            echo "    ${src##*/}: volume shows $(stat -c %s "${src}" 2>/dev/null || echo missing), expected ${want} (try ${try})"
        fi
        sleep $(( try * 10 ))
        ls "$(dirname "${src}")" >/dev/null 2>&1   # nudge the directory listing
    done
    return 1
}

# Copy the model from the volume to $1: one sequential reader per file, all
# files at once. Measured on the global volume: ~300-400 MB/s per reader;
# parallel 64 MiB readers per file failed with "Cannot allocate memory".
copy_from_volume() {
    local dst="$1" bs_mb="${2:-${COPY_BS_MB}}" pids=() sz rel rc=0 p
    while read -r sz rel; do
        copy_one "${VOL_DIR}/${rel}" "${dst}/${rel}" "${sz}" "${bs_mb}" &
        pids+=($!)
    done < <(vol_list)
    [[ ${#pids[@]} -gt 0 ]] || return 1
    for p in "${pids[@]}"; do wait "$p" || rc=1; done
    return "${rc}"
}

# Copy a fresh local download to the volume (background), atomically per file,
# then write the marker so later workers copy from the volume.
seed_volume() {
    local f rel tmp
    mkdir -p "${VOL_DIR}"
    clean_stale_partials
    while read -r f; do
        rel="${f#"${LOCAL_DIR}"/}"
        mkdir -p "$(dirname "${VOL_DIR}/${rel}")"
        tmp="${VOL_DIR}/${rel}.partial-${HOSTNAME:-$$}"
        cp "$f" "${tmp}" && mv -f "${tmp}" "${VOL_DIR}/${rel}" || { rm -f "${tmp}"; return 1; }
    done < <(model_files "${LOCAL_DIR}")
    write_marker "${LOCAL_DIR}"     # sizes from the local files, which are complete
    vol_status "seeded"
    echo "==> [$(( $(date +%s) - T0 ))s] volume seeded: ${VOL_DIR}"
}

# ── 2. Get the model ─────────────────────────────────────────────────────────
MODEL_PATH=""
LOADED_FROM=""

local_fits() {   # $1 = bytes needed
    local need=$(( $1 + 2147483648 ))   # + 2 GiB slack
    local free; free=$(free_bytes "${LOCAL_ROOT}")
    echo "    local disk: $(gib "${free}") free, model needs $(gib "$1")"
    (( free >= need ))
}
use_local() { [[ "${LOCAL_COPY}" != "0" ]]; }

if [[ "${MODEL_SOURCE}" == "volume" ]]; then
    echo "    volume: ${VOL_DIR} (fs type: $(stat -f -c %T "${VOLUME_ROOT}" 2>/dev/null))"
    mkdir -p "${VOL_DIR}"

    if [[ ! -f "${VOL_DIR}/${MARKER_NAME}" ]]; then
        # No marker: first start on this volume, an interrupted seed, or a
        # volume filled by an older image. All the same: download to the local
        # disk (fast to load) and (re)seed the volume in the background; the
        # seed overwrites whatever files are there. If the size is unknown or
        # the disk is too small, download to the volume and continue below.
        # (Until 2026-12-30 a volume with files but no marker was re-downloaded
        # in place on the volume: slow, and it left HF's .incomplete copies.)
        size=$(python3 "${APP_DIR}/download.py" --size "${HF_REPO}" "${QUANT}" 2>/dev/null || echo 0)
        [[ "${size}" =~ ^[0-9]+$ ]] || size=0
        [[ "${size}" -gt 0 ]] || echo "WARNING: could not get the model size from Hugging Face"
        if use_local && [[ "${size}" -gt 0 ]] && local_fits "${size}"; then
            hf_download "${LOCAL_DIR}"; LOADED_FROM="local download"
            if [[ "${SEED_VOLUME}" == "1" ]]; then
                vol_status "seeding"
                ( seed_volume || { vol_status "seed failed"; echo "WARNING: seeding the volume failed; the next worker downloads again"; } ) &
                SEED_PID=$!
            else
                vol_status "not seeded"
            fi
        else
            exec 9>"${VOL_DIR}/.download.lock"; flock -w 7200 9
            if [[ ! -f "${VOL_DIR}/${MARKER_NAME}" ]]; then   # another worker may have finished meanwhile
                hf_download "${VOL_DIR}"
                drop_hf_cache "${VOL_DIR}"
                write_marker "${VOL_DIR}"
            fi
            flock -u 9
            MODEL_PATH=""   # now on the volume: copy it to local disk below
        fi
    fi

    if [[ -z "${MODEL_PATH}" && -f "${VOL_DIR}/${MARKER_NAME}" ]]; then
        # Model is on the volume.
        vol_status "ready"
        size=$(vol_bytes)
        # First shard per the marker (the directory listing may be stale).
        first_rel=$(vol_list | awk '$2 ~ /-00001-of-/ {print $2; f=1; exit} NR==1 {x=$2} END {if (!f) print x}')
        if use_local && local_fits "${size}"; then
            status "copying model from volume to local disk ($(vol_list | wc -l) files, 1 reader each, ${COPY_BS_MB} MiB reads)"
            if copy_from_volume "${LOCAL_DIR}"; then
                MODEL_PATH="${LOCAL_DIR}/${first_rel}"; LOADED_FROM="local copy of volume"
            else
                # Retry once with small reads before the slow path. copy_one
                # skips nothing, so start clean.
                status "copy failed, retrying with 1 MiB reads"
                rm -rf "${LOCAL_DIR}"
                if copy_from_volume "${LOCAL_DIR}" 1; then
                    MODEL_PATH="${LOCAL_DIR}/${first_rel}"; LOADED_FROM="local copy of volume"
                else
                    echo "WARNING: local copy failed twice, loading from the volume instead"
                    rm -rf "${LOCAL_DIR}"
                fi
            fi
            [[ -n "${MODEL_PATH}" ]] && status "copy done"
        fi
        if [[ -z "${MODEL_PATH}" ]]; then
            MODEL_PATH="${VOL_DIR}/${first_rel}"; LOADED_FROM="volume"
        fi
    fi
else
    # No volume: download straight to the local disk on every cold start.
    vol_status "none"
    size=$(python3 "${APP_DIR}/download.py" --size "${HF_REPO}" "${QUANT}" 2>/dev/null || echo 0)
    [[ "${size}" =~ ^[0-9]+$ ]] || size=0
    if [[ "${size}" -gt 0 ]] && ! local_fits "${size}"; then
        fail "container disk too small for ${QUANT} ($(gib "${size}")); raise containerDiskInGb or attach a volume"
    fi
    hf_download "${LOCAL_DIR}"; LOADED_FROM="local download"
fi

[[ -f "${MODEL_PATH}" ]] || fail "no model file found"
echo "    model: ${MODEL_PATH} (${LOADED_FROM})"

# ── Pre-read into page cache: only when loading straight from the volume ─────
# Helped on network volumes with the Flash setup (~16.5 -> ~8.75 min); useless
# on the global volume, which does not keep pages cached. Set PRELOAD=0 there.
if [[ "${LOADED_FROM}" == "volume" && "${PRELOAD}" == "1" ]]; then
    status "preloading model into page cache"
    preload_pids=()
    while read -r f; do
        size=$(stat -c %s "$f")
        blocks=$(( size / 134217728 + 1 ))      # 128 MiB blocks
        per=$(( (blocks + 3) / 4 ))
        for i in 0 1 2 3; do
            dd if="$f" of=/dev/null bs=128M skip=$(( i * per )) count="${per}" status=none &
            preload_pids+=($!)
        done
    done < <(model_files "$(dirname "${MODEL_PATH}")")
    [[ ${#preload_pids[@]} -gt 0 ]] && wait "${preload_pids[@]}"
fi

# ── 3. llama-server ──────────────────────────────────────────────────────────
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
kill "${PROXY_PID}" "${SEED_PID:-}" 2>/dev/null
exit "${RC}"
