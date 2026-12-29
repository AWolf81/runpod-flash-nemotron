#!/usr/bin/env bash
# hub.sh — poll and smoke-test the RunPod Hub (load-balanced) endpoint.
#
#   scripts/hub.sh poll   [ENDPOINT_ID]   poll /ping + /health every 15 s (Ctrl+C to stop)
#   scripts/hub.sh wait   [ENDPOINT_ID]   poll until ready, then exit (beeps)
#   scripts/hub.sh seeded [ENDPOINT_ID]   poll until /health reports volume "seeded"
#   scripts/hub.sh check  [ENDPOINT_ID]   models, reasoning off/on, streaming
#   scripts/hub.sh health [ENDPOINT_ID]   one /health call
#
# Endpoint ID: argument, else $HUB_ENDPOINT_ID (also read from .env), else prompt.
# API key: $RUNPOD_API_KEY (also read from .env), else a hidden prompt. The key
# is passed to curl via a file descriptor, never on the command line.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INTERVAL="${INTERVAL:-15}"

# .env (KEY=VALUE lines) without overriding the environment.
if [[ -f "${REPO_ROOT}/.env" ]]; then
    while IFS='=' read -r k v; do
        [[ -n "${!k:-}" ]] && continue          # environment wins
        v="${v%\"}"; v="${v#\"}"                 # strip optional quotes
        export "$k=$v"
    done < <(grep -E '^(RUNPOD_API_KEY|HUB_ENDPOINT_ID)=' "${REPO_ROOT}/.env")
fi

cmd="${1:-poll}"
EP_ID="${2:-${HUB_ENDPOINT_ID:-}}"
if [[ -z "${EP_ID}" ]]; then read -rp "Endpoint ID: " EP_ID; fi
if [[ -z "${RUNPOD_API_KEY:-}" ]]; then read -rsp "RunPod API key: " RUNPOD_API_KEY; echo; fi
export RUNPOD_API_KEY
EP="https://${EP_ID}.api.runpod.ai"

auth() { printf 'Authorization: Bearer %s\n' "$RUNPOD_API_KEY"; }
J=(-H "Content-Type: application/json")
T0=$(date +%s)
el() { local s=$(( $(date +%s) - T0 )); printf '%d:%02d' $((s / 60)) $((s % 60)); }

# One poll: prints "HH:MM:SS +m:ss ping=CODE <health json>", returns the ping code.
probe() {
    local code body
    code=$(curl -s -m 30 -o /dev/null -w '%{http_code}' -H @<(auth) "$EP/ping")
    body=$(curl -s -m 30 -H @<(auth) "$EP/health")
    printf '%s +%s ping=%s %s\n' "$(date +%T)" "$(el)" "$code" "$body" >&2
    echo "$code|$body"
}

case "$cmd" in
    poll)
        echo "Polling ${EP} every ${INTERVAL}s (Ctrl+C to stop; the worker idles out afterwards)"
        while true; do probe >/dev/null; sleep "${INTERVAL}"; done
        ;;
    wait)
        echo "Waiting for ${EP} to be ready ..."
        until [[ "$(probe)" == 200\|* ]]; do sleep "${INTERVAL}"; done
        printf '\aReady after %s\n' "$(el)"
        ;;
    seeded)
        echo "Waiting for the volume to be seeded (keeps the worker busy) ..."
        while true; do
            r=$(probe)
            case "$r" in
                *'"volume": "seeded"'*|*'"volume":"seeded"'*) printf '\aVolume seeded after %s — safe to stop the worker.\n' "$(el)"; exit 0 ;;
                *'seed failed'*) echo "Seeding failed — see the worker log."; exit 1 ;;
                *'"volume": "ready"'*|*'"volume": "none"'*|*'"volume": "not seeded"'*) echo "Nothing to seed on this worker."; exit 0 ;;
            esac
            sleep "${INTERVAL}"
        done
        ;;
    health)
        curl -s -m 30 -H @<(auth) "$EP/health"; echo
        ;;
    check)
        echo "== /v1/models"
        curl -s -m 60 -H @<(auth) "$EP/v1/models" | python3 -c 'import json,sys; d=json.load(sys.stdin)["data"][0]; m=d.get("meta",{}); print(d["id"], "| params", m.get("n_params"), "| size", m.get("size"), "| n_ctx", m.get("n_ctx"), "| n_ctx_train", m.get("n_ctx_train"))'
        echo "== reasoning off"
        curl -s -m 120 -H @<(auth) "${J[@]}" "$EP/v1/chat/completions" \
            -d '{"model":"nemotron","messages":[{"role":"user","content":"Write a Python one-liner to reverse a string."}],"max_tokens":200,"chat_template_kwargs":{"enable_thinking":false}}' \
            | python3 -c 'import json,sys; d=json.load(sys.stdin); c=d["choices"][0]; t=d.get("timings",{}); print(c["finish_reason"], "|", round(t.get("predicted_per_second",0),1), "tok/s |", c["message"]["content"][:200].replace("\n"," "))'
        echo "== reasoning on"
        curl -s -m 300 -H @<(auth) "${J[@]}" "$EP/v1/chat/completions" \
            -d '{"model":"nemotron","messages":[{"role":"user","content":"Is 221 prime?"}],"max_tokens":2000}' \
            | python3 -c 'import json,sys; d=json.load(sys.stdin); m=d["choices"][0]["message"]; print("reasoning_content:", len(m.get("reasoning_content") or ""), "chars |", (m.get("content") or "")[:200].replace("\n"," "))'
        echo "== streaming"
        curl -sN -m 120 -H @<(auth) "${J[@]}" "$EP/v1/chat/completions" \
            -d '{"model":"nemotron","stream":true,"messages":[{"role":"user","content":"Count to 10."}],"max_tokens":100,"chat_template_kwargs":{"enable_thinking":false}}' \
            | grep -c '^data: {' | xargs -I{} echo "{} chunks"
        ;;
    *)
        sed -n '2,12p' "$0"; exit 2 ;;
esac
