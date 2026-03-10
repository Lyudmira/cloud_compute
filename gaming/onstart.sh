#!/usr/bin/env bash
# =============================================================================
# gaming/onstart.sh — Boot a vast.ai VM into a game-streaming machine.
#
# Paste this into vast.ai's "onstart script" field (VM mode only).
# Requires a VM template with an RTX card (4090/3090/etc. — must have ROP).
#
# Pipeline:
#   1. System packages & NVIDIA driver check
#   2. Virtual X display (NVIDIA headless with NVFBC)
#   3. Sunshine game-streaming server (NVENC hardware encode)
#   4. Tailscale overlay network (avoids opening 10+ ports on vast.ai)
#   5. rclone pulls game archives from R2 in the background
#   6. Steam (optional: headless via steamcmd, or full GUI via X)
#
# Client side: install Moonlight on your Mac and connect to the
#   Tailscale IP shown at the end of this script.
# =============================================================================
set -euo pipefail

# ── Source .env ───────────────────────────────────────────────────────────────
for f in /root/.env /workspace/.env "${HOME}/.env"; do
  [[ -f "$f" ]] && source "$f"
done

# ── Configuration ─────────────────────────────────────────────────────────────
: "${R2_ACCOUNT_ID:?Set R2_ACCOUNT_ID in .env}"
: "${R2_ACCESS_KEY_ID:?Set R2_ACCESS_KEY_ID}"
: "${R2_SECRET_ACCESS_KEY:?Set R2_SECRET_ACCESS_KEY}"
: "${R2_BUCKET:=vastai-private}"
: "${R2_GAMES_PREFIX:=games}"
: "${GAMES_TAG:=latest}"
: "${SUNSHINE_USERNAME:=admin}"
: "${SUNSHINE_PASSWORD:=changeme}"   # CHANGE THIS — it's the web-UI password
: "${TAILSCALE_AUTH_KEY:=}"          # leave empty to skip Tailscale

SUNSHINE_VERSION="0.23.1"           # bump to get a newer build
DISPLAY_NUM=":0"
SCREEN_RES="3840x2160"              # 4K — matches Moonlight's max resolution
SCREEN_DEPTH=24

# rclone parallel options (same as pack.sh)
RCLONE_TRANSFERS=16
RCLONE_CHECKERS=32
RCLONE_CHUNK_SIZE="64M"
LOG="/var/log/onstart_gaming.log"

log()  { echo "[gaming_onstart $(date '+%H:%M:%S')] $*" | tee -a "$LOG"; }
die()  { echo "[gaming_onstart] FATAL: $*" | tee -a "$LOG" >&2; exit 1; }

# ── 1. System packages ────────────────────────────────────────────────────────
log "Installing system packages..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq \
  curl wget git jq xz-utils \
  x11-xserver-utils xauth xinit xterm \
  mesa-utils vulkan-tools \
  libnvidia-encode-550 \
  libva2 libva-drm2 \
  pulseaudio \
  python3-pip

# ── 2. NVIDIA driver sanity check ─────────────────────────────────────────────
log "Checking NVIDIA driver..."
nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader \
  | tee -a "$LOG" \
  || die "nvidia-smi failed — is a GPU attached?"

DRIVER_VER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1 | tr -d ' ')
DRIVER_MAJOR=${DRIVER_VER%%.*}
if (( DRIVER_MAJOR < 525 )); then
  log "WARNING: Driver ${DRIVER_VER} < 525.  NVFBC may not work.  Continuing anyway."
fi

# Confirm this is a consumer/Quadro card with ROP (not data-center A100/H100)
GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader | head -1)
log "GPU: ${GPU_NAME}"
if echo "$GPU_NAME" | grep -qiE 'A100|H100|H200|A10G'; then
  log "WARNING: ${GPU_NAME} is a data-center card without ROP units."
  log "  Games will launch but hardware rasterization may be slow."
  log "  For gaming you want RTX 4090/3090/6000 Ada etc."
fi

# ── 3. NVIDIA virtual display (no physical monitor needed) ────────────────────
log "Configuring NVIDIA headless virtual display..."

# Generate minimal xorg.conf for headless NVIDIA
nvidia-xconfig \
  --allow-empty-initial-configuration \
  --virtual="${SCREEN_RES}" \
  --depth="${SCREEN_DEPTH}" \
  --no-connected-monitor \
  --enable-all-gpus \
  2>/dev/null || true

# Add NVFBC capture support and headless-friendly options
cat >> /etc/X11/xorg.conf <<'XORG'

Section "Extensions"
    Option "MIT-SHM" "Disable"
EndSection
XORG

# Start X server (background, detached from terminal)
log "Starting X server on ${DISPLAY_NUM}..."
nohup Xorg "${DISPLAY_NUM}" -noreset +extension GLX \
  +extension RANDR +extension RENDER \
  -logfile /var/log/Xorg.0.log \
  -config /etc/X11/xorg.conf \
  &>/tmp/xorg_start.log &
XORG_PID=$!
sleep 3

# Verify X started
if ! DISPLAY="${DISPLAY_NUM}" xdpyinfo &>/dev/null; then
  log "WARN: xdpyinfo failed — X may still be starting.  Waiting 5 more seconds..."
  sleep 5
  DISPLAY="${DISPLAY_NUM}" xdpyinfo &>/dev/null \
    || log "ERROR: X server on ${DISPLAY_NUM} is not responding.  Check /var/log/Xorg.0.log"
fi

export DISPLAY="${DISPLAY_NUM}"
log "X server running (PID ${XORG_PID})."

# Set screen resolution explicitly
xrandr --newmode "$(cvt ${SCREEN_RES/x/ } 60 | tail -1 | awk '{print $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12}')" 2>/dev/null || true
xrandr --fb "${SCREEN_RES}" 2>/dev/null || true

# ── 4. Sunshine ───────────────────────────────────────────────────────────────
log "Installing Sunshine ${SUNSHINE_VERSION}..."

SUNSHINE_DEB="sunshine-ubuntu-22.04-amd64.deb"
SUNSHINE_URL="https://github.com/LizardByte/Sunshine/releases/download/v${SUNSHINE_VERSION}/${SUNSHINE_DEB}"

if ! command -v sunshine &>/dev/null; then
  curl -sSLo "/tmp/${SUNSHINE_DEB}" "$SUNSHINE_URL"
  apt-get install -y -qq "/tmp/${SUNSHINE_DEB}" || dpkg -i "/tmp/${SUNSHINE_DEB}" && apt-get install -f -y -qq
  rm -f "/tmp/${SUNSHINE_DEB}"
fi

# Configure Sunshine
mkdir -p "${HOME}/.config/sunshine"
cat > "${HOME}/.config/sunshine/sunshine.conf" <<CONF
# Sunshine configuration — auto-generated by onstart.sh
# Edit via web UI at https://localhost:47990 after startup.

# ── Credentials ──────────────────────────────────────────────────────
sunshine_name = vastai-gaming
# username/password set via CLI below

# ── Capture ──────────────────────────────────────────────────────────
# nvfbc: NVIDIA Frame Buffer Capture — zero-copy, lowest latency
# x11: fallback if nvfbc is unavailable
capture = nvfbc

# ── Encoder ──────────────────────────────────────────────────────────
encoder = nvenc

# ── Video ────────────────────────────────────────────────────────────
fps = [30, 60, 120]
resolutions = [1280x720, 1920x1080, 2560x1440, 3840x2160]

# ── Network ──────────────────────────────────────────────────────────
# Moonlight connects via Tailscale IP — no UPnP needed
upnp = disabled

# ── Audio ────────────────────────────────────────────────────────────
audio_sink = alsa_output.default

# ── Display ──────────────────────────────────────────────────────────
display_id = 0
CONF

# Set web-UI credentials non-interactively
sunshine --creds "${SUNSHINE_USERNAME}" "${SUNSHINE_PASSWORD}" 2>/dev/null || true

# App list: add Steam and a generic Desktop entry
cat > "${HOME}/.config/sunshine/apps.json" <<'APPS'
{
  "env": {
    "PATH": "$(PATH):$(HOME)/.steam/bin:/usr/games"
  },
  "apps": [
    {
      "name": "Desktop",
      "detached": ["openbox"],
      "image-path": ""
    },
    {
      "name": "Steam Big Picture",
      "cmd": "steam -gamepadui -fullscreen",
      "detached": [],
      "image-path": ""
    },
    {
      "name": "Steam (windowed)",
      "cmd": "steam",
      "detached": [],
      "image-path": ""
    }
  ]
}
APPS

# Install a minimal window manager so "Desktop" app is useful
apt-get install -y -qq openbox 2>/dev/null || true

# Start Sunshine (background)
log "Starting Sunshine..."
nohup sunshine "${HOME}/.config/sunshine/sunshine.conf" \
  &>"${HOME}/.config/sunshine/runtime.log" &
SUNSHINE_PID=$!
sleep 2
log "Sunshine running (PID ${SUNSHINE_PID})."
log "  Web UI: https://localhost:47990  (${SUNSHINE_USERNAME} / ${SUNSHINE_PASSWORD})"

# ── 5. Tailscale ──────────────────────────────────────────────────────────────
if [[ -n "$TAILSCALE_AUTH_KEY" ]]; then
  log "Setting up Tailscale..."
  if ! command -v tailscale &>/dev/null; then
    curl -fsSL https://tailscale.com/install.sh | sh
  fi
  tailscaled --state=/var/lib/tailscale/tailscaled.state \
    &>/var/log/tailscaled.log &
  sleep 2
  tailscale up --authkey="${TAILSCALE_AUTH_KEY}" --hostname="vastai-gaming" \
    --accept-routes --shields-up=false
  TAILSCALE_IP=$(tailscale ip -4 2>/dev/null || echo "pending")
  log "Tailscale IP: ${TAILSCALE_IP}"
  log "  → In Moonlight: Add PC → enter ${TAILSCALE_IP}"
else
  log "Tailscale skipped (TAILSCALE_AUTH_KEY not set)."
  HOST_IP=$(curl -sSf https://ifconfig.me 2>/dev/null || echo "unknown")
  log "Public IP: ${HOST_IP}"
  log "  → In Moonlight: Add PC → enter ${HOST_IP}"
  log "  Ensure vast.ai port forwarding exposes 47984-47990 (TCP) + 47998-48000 (UDP)"
fi

# ── 6. Install rclone + pull games from R2 (background) ──────────────────────
setup_rclone() {
  if ! command -v rclone &>/dev/null; then
    curl -sSL https://rclone.org/install.sh | bash
  fi
  mkdir -p "${HOME}/.config/rclone"
  cat > "${HOME}/.config/rclone/rclone.conf" <<RCLONE
[r2]
type = s3
provider = Cloudflare
access_key_id = ${R2_ACCESS_KEY_ID}
secret_access_key = ${R2_SECRET_ACCESS_KEY}
endpoint = https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com
acl = private
RCLONE
}

pull_games() {
  setup_rclone
  local r2_base="r2:${R2_BUCKET}/${R2_GAMES_PREFIX}/${GAMES_TAG}"
  local games_dst="/opt/games"
  mkdir -p "$games_dst"

  log "[bg] Listing game directories on R2..."
  # Each game is a folder: r2:bucket/games/tag/<game_name>/
  local game_dirs
  game_dirs=$(rclone lsd "${r2_base}/" 2>/dev/null | awk '{print $NF}') || {
    log "[bg] WARNING: Could not list R2 games. Check credentials."
    return
  }

  for gname in $game_dirs; do
    # Skip metadata entries
    [[ "$gname" == "sunshine" ]] && continue
    [[ "$gname" == manifest.json ]] && continue

    local src="${r2_base}/${gname}/"
    local dst="${games_dst}/${gname}/"
    mkdir -p "$dst"
    log "[bg] Syncing '${gname}' → ${dst}  (parallel, no decompress needed)"

    rclone sync "$src" "$dst" \
      --transfers ${RCLONE_TRANSFERS} \
      --checkers ${RCLONE_CHECKERS} \
      --s3-chunk-size ${RCLONE_CHUNK_SIZE} \
      --multi-thread-streams 4 \
      --multi-thread-cutoff 256M \
      --progress \
      --stats 5s \
      --stats-one-line

    log "[bg] '${gname}' ready at ${dst}"
  done

  # Restore Sunshine config (certs + pairing — so Moonlight doesn't re-pair)
  if rclone lsd "${r2_base}/sunshine/" &>/dev/null 2>&1; then
    local sunshine_dir="${HOME}/.config/sunshine"
    mkdir -p "$sunshine_dir"
    # Don't overwrite sunshine.conf if onstart already wrote it;
    # only restore certs and client pairing database
    log "[bg] Restoring Sunshine certs & pairing data..."
    rclone copy "${r2_base}/sunshine/" "$sunshine_dir/" \
      --transfers 4 \
      --include 'sunshine.key' \
      --include 'sunshine.cert' \
      --include 'credentials.json' \
      --include 'sunshine_state.json'
    log "[bg] Sunshine pairing data restored."
  fi
}

log "Starting background game pull from R2..."
nohup bash -c "$(declare -f pull_games setup_rclone log); \
  R2_ACCOUNT_ID='${R2_ACCOUNT_ID}' \
  R2_ACCESS_KEY_ID='${R2_ACCESS_KEY_ID}' \
  R2_SECRET_ACCESS_KEY='${R2_SECRET_ACCESS_KEY}' \
  R2_BUCKET='${R2_BUCKET}' \
  R2_GAMES_PREFIX='${R2_GAMES_PREFIX}' \
  GAMES_TAG='${GAMES_TAG}' \
  RCLONE_TRANSFERS='${RCLONE_TRANSFERS}' \
  RCLONE_CHECKERS='${RCLONE_CHECKERS}' \
  RCLONE_CHUNK_SIZE='${RCLONE_CHUNK_SIZE}' \
  HOME='${HOME}' \
  pull_games" &>/tmp/pull_games_bg.log &

log "Game pull running in background. Tail with: tail -f /tmp/pull_games_bg.log"

# ── 7. Optional: Steam (headless install) ─────────────────────────────────────
install_steam() {
  dpkg --add-architecture i386
  apt-get update -qq
  apt-get install -y -qq \
    libgl1-mesa-dri:i386 libgl1:i386 \
    steam-installer 2>/dev/null || \
  apt-get install -y -qq steam 2>/dev/null || true
}

if ! command -v steam &>/dev/null; then
  log "Installing Steam..."
  install_steam &>/tmp/steam_install.log &
  log "Steam installing in background. Tail: tail -f /tmp/steam_install.log"
fi

# ── Done ──────────────────────────────────────────────────────────────────────
log "================================================================"
log "Gaming VM ready."
log ""
log "  Sunshine web UI:  https://localhost:47990"
log "                    user: ${SUNSHINE_USERNAME}"
log "  Full log:         ${LOG}"
log "  X log:            /var/log/Xorg.0.log"
log "  Sunshine log:     ${HOME}/.config/sunshine/runtime.log"
log "  Game pull log:    /tmp/pull_games_bg.log"
if [[ -n "$TAILSCALE_AUTH_KEY" ]]; then
  log ""
  log "  Moonlight → Add host: $(tailscale ip -4 2>/dev/null || echo 'see Tailscale dashboard')"
fi
log "================================================================"
