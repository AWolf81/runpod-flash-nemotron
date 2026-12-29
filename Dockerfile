# RunPod Hub / template image for Nemotron (GGUF) on llama.cpp's llama-server.
#
# Used by the RunPod Hub listing (.runpod/hub.json). Not used by the Flash
# deployment in nemotron.py, which stays as it is.
#
# Base: official llama.cpp CUDA server image, pinned. b13186 is the build the
# sibling runpod-deepseek-v41-flash template runs on RTX PRO 6000 (Blackwell).
FROM ghcr.io/ggml-org/llama.cpp:server-cuda-b13186

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    HF_HUB_ENABLE_HF_TRANSFER=0 \
    HF_XET_HIGH_PERFORMANCE=1

RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 python3-pip ca-certificates curl procps \
 && rm -rf /var/lib/apt/lists/* \
 && (pip3 install --no-cache-dir "huggingface_hub[hf_xet]>=0.34" "aiohttp>=3.9" \
     || pip3 install --no-cache-dir --break-system-packages "huggingface_hub[hf_xet]>=0.34" "aiohttp>=3.9")

COPY docker/start.sh docker/download.py .runpod/handler.py /opt/nemotron/

# The base image's entrypoint is llama-server itself; replace it.
ENTRYPOINT ["/bin/bash", "/opt/nemotron/start.sh"]
