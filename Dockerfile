# ============================================================
# Voicebox — Intel Arc (XPU) build for Unraid / Docker
#
# Unofficial image: builds the upstream Voicebox backend
# (https://github.com/jamiepine/voicebox) from source with an
# XPU build of PyTorch, per the upstream GPU Acceleration docs
# (Linux + Intel Arc = "from source only").
#
# Upstream's own Dockerfile ships CPU and ROCm variants; this
# mirrors its 3-stage structure and swaps in:
#   - PyTorch from https://download.pytorch.org/whl/xpu
#   - Intel GPU userspace runtime (compute-runtime / Level Zero)
#     from the kobuk-team PPA (same source PyTorch's XPU CI uses)
#
# Layer layout is deliberately cache-friendly: the multi-GB layers
# (torch-XPU, engine deps) are keyed to the *content* of the
# requirements files, so a Voicebox release that doesn't change
# dependencies only re-pushes the small app layers — and Docker
# only pulls layers whose digest actually changed.
#
# Build (local):
#   docker build -t voicebox-intel .
#   docker build -t voicebox-intel --build-arg VOICEBOX_REF=v0.7.2 .
# Run (host usage):
#   docker run -d --device /dev/dri -p 17493:17493 \
#     -v ./data:/app/data -v ./hf-cache:/home/voicebox/.cache/huggingface \
#     voicebox-intel
# ============================================================

# Upstream Voicebox git ref to build. Bump this to update.
ARG VOICEBOX_REF=v0.7.2

# === Stage 0: single source clone shared by all build stages ===
FROM ubuntu:24.04 AS source

ARG VOICEBOX_REF

RUN apt-get update && apt-get install -y --no-install-recommends \
    git ca-certificates \
    && rm -rf /var/lib/apt/lists/*

RUN git clone --depth 1 --branch "${VOICEBOX_REF}" \
    https://github.com/jamiepine/voicebox.git /src


# === Stage 1: Build frontend (same recipe as upstream Dockerfile) ===
FROM oven/bun:1 AS frontend

# Copy only what `bun install` + the vite build need. These COPY layers
# are content-keyed, so the install layer is reused across releases
# whose lockfile/package.json are unchanged.
WORKDIR /build
COPY --from=source /src/package.json /src/bun.lock /src/CHANGELOG.md /src/THIRD_PARTY_NOTICES.md ./
COPY --from=source /src/legal ./legal
COPY --from=source /src/app ./app
COPY --from=source /src/web ./web

# Same package.json surgery as upstream: drop the tauri workspace,
# fix the trailing comma the deletion leaves behind.
RUN sed -i 's/\r$//' package.json && \
    sed -i '/"tauri"/d' package.json && \
    sed -i -z 's/,\n  ]/\n  ]/' package.json
RUN bun install --no-save
# Build frontend (skip tsc — upstream has pre-existing type errors)
RUN cd web && bunx --bun vite build


# === Stage 2: Python environment (XPU) ===
# Ubuntu 24.04 (noble): ships Python 3.12 (Voicebox's pinned version)
# and is the supported base for Intel's GPU userspace PPA.
FROM ubuntu:24.04 AS backend-builder

ENV DEBIAN_FRONTEND=noninteractive \
    PIP_DISABLE_PIP_VERSION_CHECK=1

RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 python3-venv python3-dev git build-essential ca-certificates \
    && rm -rf /var/lib/apt/lists/*

RUN python3 -m venv /opt/venv

# Install the XPU torch/torchaudio pair first, straight from the XPU
# index (no PyPI fallback here: the index carries both wheels).
#
# torch is capped below 2.16: torch 2.16 (2026-12-17) removed the public
# TorchScript APIs — torch.jit.script/trace/save/load/freeze
# (pytorch/pytorch#203621) — and the Kokoro TTS path calls
# torch.jit.script at import time through
# misaki[en] -> spacy -> spacy-curated-transformers ->
# curated_transformers/models/output.py. With torch 2.16 every
# /v1/audio/speech request 500s with
#   "module 'torch.jit' has no attribute 'script'"
# 2.15.0+xpu is the last version that still ships TorchScript
# (deprecated there — FutureWarning only) and is the known-good pin.
# Lift the cap once the dependency chain stops using TorchScript.
#
# This is the biggest layer in the image; it only rebuilds when the
# instruction or its parents change (i.e. never on a plain release bump).
RUN /opt/venv/bin/pip install --no-cache-dir --upgrade pip && \
    /opt/venv/bin/pip install --no-cache-dir \
        "torch>=2.10.0,<2.16.0" "torchaudio>=2.10.0" \
        --index-url https://download.pytorch.org/whl/xpu

# Make the XPU index primary for everything after, so nothing can
# silently reinstall torch from PyPI (CPU build). Mirrors upstream's
# ROCm variant.
RUN printf '[global]\nindex-url = https://download.pytorch.org/whl/xpu\nextra-index-url = https://pypi.org/simple\n' > /etc/pip.conf

# Requirements copied as their own content-keyed layer: the engine-deps
# install below only re-runs when the requirements files actually change,
# not on every Voicebox release.
COPY --from=source \
    /src/backend/requirements.txt \
    /src/backend/requirements-nodeps.txt \
    /deps/

RUN /opt/venv/bin/pip install --no-cache-dir -r /deps/requirements.txt && \
    /opt/venv/bin/pip install --no-cache-dir --no-deps -r /deps/requirements-nodeps.txt && \
    /opt/venv/bin/pip install --no-cache-dir git+https://github.com/QwenLM/Qwen3-TTS.git


# === Stage 3: Runtime ===
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    PATH=/opt/venv/bin:$PATH \
    NUMBA_CACHE_DIR=/tmp/numba_cache

# Create non-root user; the entrypoint joins GPU device groups at runtime.
RUN groupadd -r voicebox && \
    useradd -r -g voicebox -m -s /bin/bash voicebox

# Intel GPU userspace runtime: OpenCL ICD (NEO) + Level Zero driver.
# The kobuk-team PPA (the source PyTorch's own XPU CI uses for client
# drivers) ships a NEO + gmmlib + IGC set current with modern xe kernel
# drivers. Intel's noble "unified" apt repo caps at NEO 25.18, which
# enumerates Battlemage fine but aborts on the first kernel dispatch
# ("Abort was called at 655 ... command_encoder_xehp_and_later.inl")
# against recent (>=6.13) xe KMDs. The kernel-mode driver stays on the
# host; the container only needs userspace + /dev/dri.
RUN apt-get update && apt-get install -y --no-install-recommends \
    software-properties-common ca-certificates \
    && add-apt-repository -y ppa:kobuk-team/intel-graphics \
    && apt-get update && apt-get install -y --no-install-recommends \
    python3 python3-venv \
    ffmpeg sox curl gosu gcc g++ \
    intel-opencl-icd libze-intel-gpu1 libze1 libigdgmm12 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Python environment from builder
COPY --from=backend-builder /opt/venv /opt/venv

# Backend application code
COPY --from=source /src/backend/ /app/backend/

# GPL-3.0 text, source offer and third-party notices (from upstream tree)
COPY --from=source /src/legal/ /app/legal/
COPY --from=source /src/THIRD_PARTY_NOTICES.md /app/legal/THIRD_PARTY_NOTICES.md

# Built frontend
COPY --from=frontend /build/web/dist /app/frontend/

# Entrypoint from upstream (joins /dev/dri groups, fixes ownership,
# drops to the voicebox user via gosu — GPU-agnostic despite the name).
COPY --from=source /src/scripts/rocm-entrypoint.sh /usr/local/bin/entrypoint.sh
RUN sed -i 's/\r$//' /usr/local/bin/entrypoint.sh && chmod 755 /usr/local/bin/entrypoint.sh

# Data directories owned by the non-root user
RUN mkdir -p /app/data/generations /app/data/profiles /app/data/cache \
    && mkdir -p /home/voicebox/.cache/huggingface \
    && chown -R voicebox:voicebox /app/data /home/voicebox

EXPOSE 17493

HEALTHCHECK --interval=30s --timeout=10s --retries=3 --start-period=60s \
    CMD curl -f http://localhost:17493/health || exit 1

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["uvicorn", "backend.main:app", "--host", "0.0.0.0", "--port", "17493"]
