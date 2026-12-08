# Voicebox for Intel Arc (Unraid build)

Unofficial [Unraid Community Applications](https://unraid.net/applications) template +
Docker build for [Voicebox](https://voicebox.sh) — the open-source local voice studio
(TTS, voice cloning, Whisper STT) — running on **Intel Arc / iGPU via PyTorch XPU**.

Upstream Voicebox ships installers and Docker images with CPU, CUDA and ROCm backends
only. On Intel Arc, upstream's own [GPU Acceleration docs](https://docs.voicebox.sh/overview/gpu-acceleration)
say it must be run from source with an XPU build of PyTorch. This repo automates exactly
that: a GitHub Actions workflow builds upstream Voicebox (pinned tag) with
`torch`/`torchaudio` from the [XPU wheel index](https://download.pytorch.org/whl/xpu)
plus Intel's compute-runtime userspace (NEO + Level Zero, from the
`ppa:kobuk-team/intel-graphics` PPA — the same source PyTorch's XPU CI uses; it stays
current with recent kernel `xe` drivers, unlike Intel's noble apt repo), and publishes the
image to `ghcr.io`.

## What you get

- Image: `ghcr.io/ly2xing/voicebox-intel:latest` (also tagged per Voicebox version)
- Unraid template: [`templates/voicebox.xml`](templates/voicebox.xml)
- Full Voicebox web UI on port `17493` (voice profiles, model manager, generation)
- OpenAI-compatible API: `POST /v1/audio/speech`, `POST /v1/audio/transcriptions`,
  `GET /v1/models` — plus native `/speak`, `/transcribe`, MCP server
- Web UI + API served by the backend container; no desktop app needed

## Install on Unraid

### 0. One-time: make the image pullable

If this repo is **private**, the ghcr package is private too. Either:

- set the [package](https://github.com/users/ly2xing/packages) visibility to **public**
  (Package settings → Change visibility), or
- on the Unraid host: `docker login ghcr.io` with a PAT that has `read:packages`.

### 1. Get the template into Unraid

Unraid no longer polls template repos, so copy the XML onto the flash drive — either:

- **Apps tab (Private category):** save
  [`templates/voicebox.xml`](templates/voicebox.xml) to
  `/boot/config/plugins/community.applications/private/voicebox/voicebox.xml`,
  then open the Apps tab → **Private** → install **voicebox**; or
- **Add Container:** save as `/boot/config/plugins/dockerMan/templates-user/my-voicebox.xml`,
  then Docker → Add Container → select `my-voicebox` from the Template dropdown.

### 2. Form settings

Defaults are sane; check in Advanced View:

| Field | Default | Notes |
| --- | --- | --- |
| Appdata | `/mnt/user/appdata/voicebox` | DB, profiles, generations |
| HuggingFace cache | `/mnt/user/appdata/voicebox/hf-cache` | model weights, several GB each |
| Port | `17493` | web UI + API |
| Device | `/dev/dri` | Intel GPU — required |
| `VOICEBOX_DEVICE` | `xpu` | force the Arc GPU |
| `VOICEBOX_ALLOWED_HOSTS` | *(empty)* | set only when proxying by hostname |

Apply, open `http://<unraid-ip>:17493`, download a model in **Settings → Models**.

### 3. Verify XPU is live

```bash
curl -s http://<unraid-ip>:17493/health | python3 -m json.tool | grep -iE 'backend|gpu'
```

Startup log should show `GPU: XPU (Intel Arc ...)`, and Settings → GPU should show
**XPU** with your card (not CPU).

## GPU notes

- The **kernel driver stays on the Unraid host** (i915/xe — stock Unraid kernel is fine);
  the container carries only the userspace runtime (NEO OpenCL ICD + Level Zero driver
  from Intel's `noble unified` apt repo) and needs `--device /dev/dri`.
- **Battlemage (Arc Pro B50/B60/B70, B580):** the host BIOS needs **Above 4G Decoding**
  and **Resizable BAR** enabled, or the card silently drops out of compute enumeration
  (Voicebox then falls back to CPU). Alchemist (A380–A770) is unaffected.
- Engine support on XPU: all PyTorch engines (Qwen3-TTS, Chatterbox, LuxTTS, Kokoro,
  TADA, Whisper STT). Expect ~2–3× over CPU; MLX paths are Apple-only.

## Home Assistant wiring

Voicebox exposes OpenAI-compatible endpoints, so HA Assist can use it for both halves of
the voice loop. The API has **no auth** — LAN only.

- **One integration for both:** [`adamjs83/ha-openai-compatible`](https://github.com/adamjs83/ha-openai-compatible)
  (HACS) — add a connection to `http://<unraid-ip>:17493/v1` (API key can be blank),
  then create a **Text-to-speech** endpoint (`/v1/audio/speech`) and a
  **Speech-to-text** endpoint (`/v1/audio/transcriptions`, model `whisper-1`).
- Or separately: [`sfortis/openai_tts`](https://github.com/sfortis/openai_tts) (TTS) and
  [`NickM-27/hass_local_openai_stt`](https://github.com/NickM-27/hass_local_openai_stt) (STT).
- Pick the entities under **Settings → Voice assistants**.

## Updating Voicebox

- **Weekly scheduled build**: the workflow rebuilds `:latest` against the newest upstream
  release automatically.
- Manual: Actions → *Build and publish image* → Run workflow (optionally set the ref).
- Then in Unraid: Apps → voicebox → **update** (or Docker tab → check for updates).
- Pinning: the `DEFAULT_REF` env in `.github/workflows/build.yml` is what push builds use.

## Building locally (no Actions)

```bash
git clone https://github.com/ly2xing/voicebox-intel && cd voicebox-intel
docker build -t voicebox-intel:latest .
docker compose up -d
```

## Layout

```
Dockerfile                  3-stage build (bun frontend → XPU python env → runtime)
.github/workflows/build.yml build + push to ghcr (dispatch / push / weekly schedule)
templates/voicebox.xml      Unraid CA template
docker-compose.yml          reference compose for non-Unraid hosts
icon.png                    CA icon (from upstream tauri icons)
```

## Credits / license

- Voicebox: [jamiepine/voicebox](https://github.com/jamiepine/voicebox), MIT (model
  weights carry their own licenses — see upstream). This repo only builds and packages;
  the image bundles upstream's GPL-3.0 notices under `/app/legal`.
- Build approach follows upstream's own `Dockerfile` (CPU/ROCm variants); the XPU swap
  follows upstream's GPU Acceleration docs and PyTorch's XPU CI recipe.
