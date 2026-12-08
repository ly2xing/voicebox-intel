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
#     from Intel's noble "unified" apt repo (same repo PyTorch's
#     own XPU CI uses)
#
# Build:
#   docker build -t voicebox-intel .
#   docker build -t voicebox-intel --build-arg VOICEBOX_REF=v0.7.2 .
# Run (host usage):
#   docker run -d --device /dev/dri -p 17493:17493 \
#     -v ./data:/app/data -v ./hf-cache:/home/voicebox/.cache/huggingface \
#     voicebox-intel
# ============================================================

# Upstream Voicebox git ref to build. Bump this to update.
ARG VOICEBOX_REF=v0.7.2

# === Stage 1: Build frontend (identical to upstream Dockerfile) ===
FROM oven/bun:1 AS frontend

ARG VOICEBOX_REF

RUN apt-get update && apt-get install -y --no-install-recommends \
    git ca-certificates \
    && rm -rf /var/lib/apt/lists/*

RUN git clone --depth 1 --branch "${VOICEBOX_REF}" \
    https://github.com/jamiepine/voicebox.git /build

WORKDIR /build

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
# and is the supported base for Intel's GPU apt repo.
FROM ubuntu:24.04 AS backend-builder

ARG VOICEBOX_REF
ENV DEBIAN_FRONTEND=noninteractive \
    PIP_DISABLE_PIP_VERSION_CHECK=1

RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 python3-venv python3-dev git build-essential ca-certificates \
    && rm -rf /var/lib/apt/lists/*

RUN git clone --depth 1 --branch "${VOICEBOX_REF}" \
    https://github.com/jamiepine/voicebox.git /src

RUN python3 -m venv /opt/venv

# Install the XPU torch/torchaudio pair first, straight from the XPU
# index (no PyPI fallback here: the index carries both wheels and the
# resolver lands on the newest mutually-pinned pair, e.g. 2.11.0+xpu).
RUN /opt/venv/bin/pip install --no-cache-dir --upgrade pip && \
    /opt/venv/bin/pip install --no-cache-dir \
        "torch>=2.10.0" "torchaudio>=2.10.0" \
        --index-url https://download.pytorch.org/whl/xpu

# Make the XPU index primary for everything after, so nothing can
# silently reinstall torch from PyPI (CPU build). Mirrors upstream's
# ROCm variant.
RUN printf '[global]\nindex-url = https://download.pytorch.org/whl/xpu\nextra-index-url = https://pypi.org/simple\n' > /etc/pip.conf

RUN /opt/venv/bin/pip install --no-cache-dir -r /src/backend/requirements.txt && \
    /opt/venv/bin/pip install --no-cache-dir --no-deps -r /src/backend/requirements-nodeps.txt && \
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
COPY --from=backend-builder /src/backend/ /app/backend/

# GPL-3.0 text, source offer and third-party notices (from upstream tree)
COPY --from=backend-builder /src/legal/ /app/legal/
COPY --from=backend-builder /src/THIRD_PARTY_NOTICES.md /app/legal/THIRD_PARTY_NOTICES.md

# Built frontend
COPY --from=frontend /build/web/dist /app/frontend/

# Entrypoint from upstream (joins /dev/dri groups, fixes ownership,
# drops to the voicebox user via gosu — GPU-agnostic despite the name).
COPY --from=backend-builder /src/scripts/rocm-entrypoint.sh /usr/local/bin/entrypoint.sh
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
