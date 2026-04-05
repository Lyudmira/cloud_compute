# cloud_compute

Tooling for two independent cloud workflows:

| Track | Compute provider | Storage backend | Primary use |
|---|---|---|---|
| **AI** | **RunPod** | **GHCR** (OCI artifacts) + optional **Cloudflare R2** | Persist a full `/workspace`, then restore it quickly onto a fresh pod or a CPU/GPU-switched pod |
| **Gaming** | **vast.ai VM** | **Cloudflare R2** | Restore Chinese game installs, Sunshine config, and stream through Moonlight |

The two tracks are intentionally separate now:

- `ai/` is built around **RunPod** pod lifecycles and **GHCR** snapshots.
- `gaming/` is built around **vast.ai VM** instances and **R2** file sync.

This is no longer a single "one `.env` for everything" project.  
Each sub-project has its own config file:

```bash
cp ai/.env.template ai/.env
cp gaming/.env.template gaming/.env
```

Do not commit `ai/.env` or `gaming/.env`.

---

## Project layout

```text
ai/
  .env.template          # RunPod + GHCR credentials and AI settings
  pack.sh                # end-of-day snapshot: /workspace -> GHCR
  onstart.sh             # morning restore / pod-switch handler for RunPod

gaming/
  .env.template          # vast.ai + R2 + Sunshine/Tailscale settings
  pack.sh                # local game directories -> R2 sync
  onstart.sh             # boot a vast.ai VM into a game-streaming box
  check_gpu.sh           # validate whether a chosen VM is viable for gaming

config/
  rclone.conf.template   # reference R2 remote configuration
  sunshine.conf.template # reference Sunshine configuration
```

---

## AI workflow: RunPod + GHCR

### Design

The AI side assumes this operating model:

1. You work inside a **RunPod pod** with a mounted **Network Volume** at `/workspace`.
2. At the end of the day, you snapshot the whole workspace into **GHCR** using ORAS.
3. The next day, you create a fresh pod and restore the workspace from GHCR.
4. If you switch between CPU and GPU pods while keeping the same Network Volume attached, startup should be nearly instant.

This is why `ai/onstart.sh` uses a sentinel file:

- Fresh volume, no sentinel: do a full restore from GHCR
- Existing populated volume, sentinel present: skip restore and exit immediately

That makes the AI track optimized for:

- morning cold-starts
- CPU <-> GPU pod switching
- throwing away the old volume after you pack

### Storage model

The AI side now uses **split GHCR snapshots**, not one monolithic tarball.

For a tag like `2026-03-10`, `ai/pack.sh` pushes multiple independent snapshot tags:

- `2026-03-10-base`
  - main workspace without conda envs, runs, or weight groups
- `2026-03-10-conda-<env>`
  - one package per conda env
- `2026-03-10-run-<root>-<name>`
  - one package per immediate subdirectory under `runs/`, `outputs/`, or `wandb/`
- `2026-03-10-weights-<group>`
  - one package per immediate subdirectory under `checkpoints/`
- `2026-03-10-weights-root`
  - root-level loose weight files if they exist
- `2026-03-10-manifest`
  - JSON index describing every snapshot tag produced for that date

This changes the restore model in an important way:

- GHCR is still the primary backup target
- but now it is also realistic to pull only:
  - the base workspace
  - one conda env
  - one run directory
  - one checkpoint group

That makes local selective download practical and keeps each pushed archive further away from the 10 GB per-layer limit.

### Step 1: configure `ai/.env`

```bash
cp ai/.env.template ai/.env
$EDITOR ai/.env
```

Typical fields:

```bash
GITHUB_USER=your-github-username
GITHUB_TOKEN=ghp_xxxxxxxxxxxxxxxxxxxx
GHCR_AI_REPO=ghcr.io/your-github-username/runpod-ai-env

WORKSPACE_DIR=/workspace
AI_ENV_TAG=latest
CONDA_ENVS_DIRS="/workspace/miniconda3/envs /workspace/conda/envs"
RUN_ROOTS="runs outputs wandb"
WEIGHT_ROOTS="checkpoints"

RESTORE_BASE=1
RESTORE_CONDA_ENVS=1
RESTORE_RUNS=0
RESTORE_WEIGHTS=0
```

Notes:

- `GITHUB_TOKEN` needs package permissions for GHCR
- `WORKSPACE_DIR` defaults to `/workspace`
- `AI_ENV_TAG` is the snapshot tag you push and later restore
- `CONDA_ENVS_DIRS` lets you split one conda env per package
- `RUN_ROOTS` and `WEIGHT_ROOTS` control which directories are split into separate packages
- restore flags let you decide what to bring back on a fresh pod

### Step 2: end of day, pack the workspace

Run this inside the active RunPod pod:

```bash
bash ai/pack.sh --tag 2026-03-10
```

What it does:

1. Logs into `ghcr.io`
2. Removes `/workspace/.ghcr_restored` so the next fresh pod will restore again
3. Packs the core workspace into a `base` snapshot
4. Packs each conda env into its own snapshot tag
5. Packs each run/output/wandb subdirectory into its own snapshot tag
6. Packs each checkpoint group into its own snapshot tag
7. Pushes a manifest snapshot that indexes everything for this date

Useful variants:

```bash
# keep default tag from ai/.env
bash ai/pack.sh

# use an explicit snapshot tag
bash ai/pack.sh --tag 2026-03-10
```

After `ai/pack.sh` completes, the intended workflow is:

- stop the pod
- destroy the old Network Volume
- start fresh next session

### Step 3: morning restore on a fresh RunPod pod

Use `ai/onstart.sh` as the pod start command, or run it manually at startup:

```bash
bash ai/onstart.sh
```

Required env vars for the pod:

```bash
GITHUB_USER=your-github-username
GITHUB_TOKEN=ghp_xxxxxxxxxxxxxxxxxxxx
GHCR_AI_REPO=ghcr.io/your-github-username/runpod-ai-env
AI_ENV_TAG=2026-03-10
```

What `ai/onstart.sh` does on a fresh volume:

1. Installs ORAS if needed
2. Installs `zstd` if needed
3. Logs into GHCR
4. Pulls the manifest snapshot for the requested date
5. Restores `base` by default
6. Restores conda env snapshots by default
7. Restores runs and weights only if you enable those restore flags
8. Reassembles split archives if a specific package was chunked
9. Extracts into `/workspace`
10. Writes `/workspace/.ghcr_restored`

Default restore behavior:

- `RESTORE_BASE=1`
- `RESTORE_CONDA_ENVS=1`
- `RESTORE_RUNS=0`
- `RESTORE_WEIGHTS=0`

So the default pod boot path is now:

- recover the working environment
- do **not** automatically pull all training outputs or checkpoints

This keeps startup smaller while still backing everything up to GHCR at the end of the day.

You can also restore only specific packages:

```bash
RESTORE_RUNS=1
RESTORE_RUN_TAGS="run-outputs-exp1 run-runs-train42"

RESTORE_WEIGHTS=1
RESTORE_WEIGHT_TAGS="weights-checkpoints-exp1 weights-root"
```

Typical restore timing for a moderate workspace:

- GHCR pull: a few minutes depending on pod bandwidth
- extract: tens of seconds
- total: usually much faster than rebuilding the environment from scratch

### Step 4: CPU <-> GPU pod switch

This is the main reason the sentinel exists.

If you attach an already-populated Network Volume to another pod and start `ai/onstart.sh` again:

- it sees `/workspace/.ghcr_restored`
- it skips the full restore
- startup becomes effectively instant

That means you can do things like:

1. restore in a cheaper CPU pod
2. stop it
3. attach the same volume to a GPU pod
4. start working immediately

### AI tradeoffs

Pros:

- reproducible workspace snapshots
- base restore stays relatively small
- conda envs no longer bloat the main workspace package
- runs and checkpoints are backed up without forcing them into the base package
- selective download from GHCR is now realistic
- supports CPU/GPU switching cleanly

Cons:

- not ideal for giant checkpoints or datasets
- full-workspace snapshots can still be large
- README-era "works anywhere on vast.ai" assumptions no longer apply here

The AI scripts are now opinionated for **RunPod**, not generic cloud GPU hosts.

---

## Gaming workflow: vast.ai VM + R2 + Sunshine

### Design

The gaming side is still built specifically for **vast.ai VM mode**.

The assumptions are:

- you need a real VM, not a container-only environment
- you need an NVIDIA GPU with display/render capability
- you want to stream through **Sunshine** to **Moonlight**
- some game installs are difficult or impractical to re-download from non-CN servers

That is why the gaming track stores raw game files in **Cloudflare R2** and rebuilds a fresh streaming VM around them.

### What belongs in R2

The current `gaming/pack.sh` is optimized for:

- Chinese live-service games
- launchers or installs that are region-sensitive
- assets that are already compressed internally and should not be tarred again

It syncs:

- each game directory under `games/<tag>/<game_name>/`
- Sunshine configuration under `games/<tag>/sunshine/`
- a small manifest file

It does **not** use tarballs anymore for the main game payload.  
It does direct `rclone sync` of the raw directory tree.

Why:

- many game files are already packed/compressed
- re-running sync only uploads changed files
- parallel sync is better than recompressing huge installs every time

### Step 1: configure `gaming/.env`

```bash
cp gaming/.env.template gaming/.env
$EDITOR gaming/.env
```

Typical fields:

```bash
R2_ACCOUNT_ID=...
R2_ACCESS_KEY_ID=...
R2_SECRET_ACCESS_KEY=...

R2_BUCKET=vastai-private
R2_GAMES_PREFIX=games
GAMES_TAG=latest

GAME_DIRS="/path/to/ZenlessZoneZero /path/to/HonkaiStarRail"

SUNSHINE_USERNAME=admin
SUNSHINE_PASSWORD=changeme
TAILSCALE_AUTH_KEY=tskey-auth-xxxxxxxx
```

Notes:

- `GAME_DIRS` must be absolute local paths
- only list games you actually need to preserve outside Steam/CDN redownload
- `SUNSHINE_PASSWORD` should be changed before first real use

### Step 2: back up game files to R2

Run this on your own machine, where the game installs already exist:

```bash
bash gaming/pack.sh --dry-run
bash gaming/pack.sh --tag v1
```

What it does:

1. Installs `rclone` if missing
2. Configures an `r2` remote if not already present
3. Syncs each listed game directory to R2
4. Syncs your local Sunshine config if present
5. Uploads a small manifest

Important behavior:

- unchanged files are not re-uploaded
- files are not recompressed
- this is meant to be rerun whenever the game install changes materially

### Step 3: choose a viable vast.ai VM

Use a **VM** template, not a plain container.

Recommended characteristics:

- NVIDIA consumer or workstation GPU
- RTX 3090 / 4090 / 6000 Ada class cards are the safe target
- avoid data-center-only cards if you want the cleanest gaming experience

After SSH-ing into the VM:

```bash
bash gaming/check_gpu.sh
```

This helps catch bad hosts early, before you spend time setting up Sunshine.

### Step 4: boot the VM into streaming mode

Paste `gaming/onstart.sh` into the vast.ai VM on-start script, or run it manually after boot.

It will:

1. install system packages
2. validate the NVIDIA driver
3. generate a headless Xorg configuration
4. start an X server
5. install and configure Sunshine
6. optionally join Tailscale
7. pull game files from R2
8. prepare Steam / desktop access

Expected env vars on the VM:

```bash
R2_ACCOUNT_ID=...
R2_ACCESS_KEY_ID=...
R2_SECRET_ACCESS_KEY=...
R2_BUCKET=vastai-private
R2_GAMES_PREFIX=games
GAMES_TAG=v1

SUNSHINE_USERNAME=admin
SUNSHINE_PASSWORD=your-strong-password
TAILSCALE_AUTH_KEY=tskey-auth-xxxxxxxx
```

### Step 5: connect from Moonlight

Typical flow:

1. start the vast.ai VM
2. let `gaming/onstart.sh` finish its base setup
3. note the Tailscale IP if Tailscale is enabled
4. open Moonlight on your client machine
5. add the host
6. complete the Sunshine pairing flow
7. launch either Desktop or Steam

The script is designed around:

- Sunshine for server-side streaming
- Moonlight for client playback
- Tailscale to avoid manually opening a large set of ports

### Gaming tradeoffs

Pros:

- easy to rebuild a streaming VM from object storage
- preserves hard-to-redownload installs
- R2 sync is incremental
- Sunshine config can be restored too

Cons:

- requires a real VM and compatible GPU
- streaming quality depends heavily on host quality and network path
- still more operationally fragile than the AI track

This track remains intentionally **vast.ai-specific**.

---

## Cost model

Very roughly:

- **GHCR** for public OCI artifacts: effectively free for this use case
- **R2**: cheap enough for checkpoints and game installs
- **RunPod**: pay for the pod only while actively using it
- **vast.ai gaming VM**: pay for the VM while streaming or setting it up

Your actual cost driver is still compute uptime, not metadata storage.

---

## Current reality vs older docs

If you used an earlier version of this repo, the main changes are:

- AI is now described and scripted as **RunPod-first**
- gaming remains **vast.ai-first**
- there is no longer one shared project-level `.env`
- gaming backup is now raw-directory `rclone sync`, not primarily tarball-based restore logic
- AI startup behavior now assumes a sentinel-driven "restore once, then skip on pod switch" pattern

If code and old notes ever disagree, trust the scripts in `ai/` and `gaming/` over stale assumptions.
