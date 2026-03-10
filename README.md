# cloud_compute

Tooling for two independent use cases on **vast.ai**:

| Track | Storage | vast.ai mode |
|---|---|---|
| **AI** (nerfstudio / gsplat / pytorch3d) | GHCR (ORAS OCI artifact) — free, public | Docker or VM |
| **Gaming** (Steam games + Sunshine streaming) | Cloudflare R2 — private, $0.015/GB/mo | **VM only** (needs ROP + display) |

---

## Quick-start

```bash
# 1. Fill in your credentials
cp .env.template .env
$EDITOR .env          # add GITHUB_TOKEN, R2 keys, Tailscale key, etc.
```

---

## AI workflow

### One-time: snapshot your current vast.ai instance

```bash
# On the running vast.ai instance:
export $(cat .env | xargs)
bash ai/pack.sh --tag v1
```

- Scans conda envs, `/workspace`, `~/.local`
- Compresses with `zstd -1` (fast, ~500 MB/s), threads = all cores
- Splits any file > 8 GB (GHCR layer limit is 10 GB)
- Pushes as an OCI artifact to `ghcr.io/<you>/vastai-ai-env:v1`

**What's NOT packed:** `*.ckpt`, `*.pth`, `*.safetensors`, `*.h5`, `outputs/`, `wandb/`.  
Sync those separately with rclone to R2.

### Every new instance: restore

Paste `ai/onstart.sh` into vast.ai's **"On-start script"** field.  
Set env vars in the vast.ai **Environment** tab:

```
GITHUB_USER      your-github-username
GITHUB_TOKEN     ghp_xxxx
GHCR_AI_REPO     ghcr.io/your-username/vastai-ai-env
AI_ENV_TAG       v1
CONDA_ENVS       nerfstudio
```

Timeline on a 1 Gbps machine (15 GB env):
- ORAS download: ~2 min
- zstd decompress: ~30 s
- Total to first usable shell: **< 3 min**

### Saving checkpoints to R2

```bash
# On the instance, after training:
rclone copy ./outputs/ r2:vastai-private/checkpoints/run-$(date +%Y%m%d)/ --progress
```

Set `RESTORE_CHECKPOINTS=1` in `.env` to pull the latest checkpoint automatically on start.

---

## Gaming workflow

### Prerequisites

- **vast.ai VM template** — search for instances with "VM" in the template name
- **RTX GPU** — must be 30-series or newer for reliable NVFBC + NVENC
  - RTX 4090 (24 GB, ~$0.39/hr Community) ← best price/perf
  - RTX 3090 (~$0.22/hr)
  - RTX 6000 Ada (48 GB, ~$0.76/hr) if you need VRAM
- **Moonlight** on your Mac — [moonlight-stream.org](https://moonlight-stream.org)
- **Tailscale** account (free) — [tailscale.com](https://tailscale.com)

### Step 1: Pack your games (run once, on your current machine)

```bash
export $(cat .env | xargs)
# Set GAME_DIRS in .env first, e.g.:
# GAME_DIRS="/Users/you/Games/Cyberpunk2077 /Users/you/Games/Baldurs Gate 3"
bash gaming/pack.sh --tag v1 --dry-run   # preview first
bash gaming/pack.sh --tag v1             # actual upload
```

Game binaries → `r2:vastai-private/games/v1/game_<name>.tar.zst`  
Steam userdata (saves, achievements) → `r2:vastai-private/games/v1/steam_userdata.tar.zst`

### Step 2: Launch a VM + check GPU viability

```bash
# After SSH-ing into the new vast.ai VM:
bash gaming/check_gpu.sh
```

Sample output summary:
```
[PASS] GPU 'NVIDIA GeForce RTX 4090' is a consumer/Quadro card — has ROP render units.
[PASS] Driver 535.86.05 ≥ 525 — NVFBC and modern NVENC supported.
[PASS] NVENC H.264 encode: OK
[PASS] NVENC HEVC/H.265 encode: OK
[PASS] NVENC AV1 encode: OK
[PASS] Bandwidth 4200 Mbps — excellent for 1440p streaming.
```

If you see `FAIL GPU is a data-center card`: destroy the instance and pick a different one.

### Step 3: Boot into game-streaming mode

Paste `gaming/onstart.sh` into vast.ai's **"On-start script"** field.  
Set env vars:

```
R2_ACCOUNT_ID          your-cloudflare-account-id
R2_ACCESS_KEY_ID       your-r2-key-id
R2_SECRET_ACCESS_KEY   your-r2-secret
TAILSCALE_AUTH_KEY     tskey-auth-xxxx
SUNSHINE_PASSWORD      a-strong-password
GAMES_TAG              v1
```

What `onstart.sh` does:
1. Installs X server, NVIDIA virtual display (headless, no monitor needed)
2. Installs and configures **Sunshine** with NVFBC capture + NVENC encode
3. Joins **Tailscale** overlay network → gives instance a stable private IP
4. Pulls game archives from R2 → `/opt/games/` **in the background**
5. Installs Steam (also background)

### Step 4: Connect with Moonlight

1. Open Moonlight on your Mac
2. Click **Add Host** → enter the **Tailscale IP** shown in the onstart log
3. A 4-digit PIN appears — enter it in Sunshine web UI (`https://<tailscale-ip>:47990`)
4. Choose **Desktop** or **Steam Big Picture** from the app list

Latency breakdown (example):  
`encode (NVFBC→NVENC) ≈ 3 ms` + `network (Tailscale) ≈ your-ping` + `decode (Mac M-chip) ≈ 2 ms`

### Step 5: Save — pack again if you installed new games

```bash
bash gaming/pack.sh --tag v2
```

---

## Cost summary

| Item | Monthly cost |
|---|---|
| GHCR (public package, 15 GB env) | **$0** |
| R2 — checkpoints (50 GB) | ~$0.75 |
| R2 — games (100 GB) | ~$1.50 |
| ORAS pull on new instance (15 GB × 30 starts) | **$0** (R2 no egress) |
| GPU: RTX 4090 @ $0.39/hr × 40 hr/mo | ~$15.60 |

Persistent storage total: **< $2.50/mo** regardless of how many instances you spin up.

---

## File map

```
.env.template              ← fill this in, save as .env
ai/
  pack.sh                  ← run on vast.ai: snap env → GHCR
  onstart.sh               ← paste into vast.ai onstart: restore env
gaming/
  pack.sh                  ← run locally or on an instance: games → R2
  onstart.sh               ← paste into vast.ai VM onstart: full gaming setup
  check_gpu.sh             ← run on instance: feasibility diagnostic
config/
  rclone.conf.template     ← R2 remote config
  sunshine.conf.template   ← Sunshine streaming config
```
