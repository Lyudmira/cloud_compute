#!/usr/bin/env bash
# =============================================================================
# gaming/pack.sh — Upload game directories to Cloudflare R2.
#
# Design rationale:
#   - R2 is used specifically for CHINESE GAMES (国产二游) that are painful
#     or impossible to re-download from China on a foreign server.
#     (Unstable CDNs, region locks, slow speeds, require CN account login.)
#   - Western games on Steam (Cyberpunk 2077, etc.) do NOT need to be packed
#     here — Steam re-downloads them fine and saves sync via Steam Cloud.
#   - Game assets are already compressed (PAK/ZEN/BNDL/ZSTD internally),
#     so we do NOT compress them again.  We sync the raw file tree in parallel.
#   - rclone sync is content-addressable: re-running only uploads changed files.
#
# Storage layout on R2:
#   r2:<bucket>/games/<tag>/<game_name>/    ← raw game file tree, no tar
#   r2:<bucket>/games/<tag>/sunshine/       ← Sunshine config + certs
#
# Usage:
#   export R2_ACCOUNT_ID=... R2_ACCESS_KEY_ID=... R2_SECRET_ACCESS_KEY=...
#   bash pack.sh [--tag v1] [--dry-run]
#
# Requirements: rclone  (auto-installed if absent)
# On macOS: brew install rclone  OR the script installs it via the installer.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/../.env" ]] && source "${SCRIPT_DIR}/../.env"

# ── Configuration ─────────────────────────────────────────────────────────────
: "${R2_ACCOUNT_ID:?Set R2_ACCOUNT_ID}"
: "${R2_ACCESS_KEY_ID:?Set R2_ACCESS_KEY_ID}"
: "${R2_SECRET_ACCESS_KEY:?Set R2_SECRET_ACCESS_KEY}"
: "${R2_BUCKET:=vastai-private}"
: "${R2_GAMES_PREFIX:=games}"

# Space-separated list of ABSOLUTE paths to game directories to back up.
# These should be the extracted game directories (not ZIP/installer files).
# Example: GAME_DIRS="/Users/you/Games/ZZZ /Users/you/Games/HonkaiStarRail"
: "${GAME_DIRS:=}"

# Sunshine config directory
SUNSHINE_CONFIG_DIR="${HOME}/.config/sunshine"

# rclone parallel options — tune to your uplink
RCLONE_TRANSFERS=16       # parallel file transfers
RCLONE_CHECKERS=32        # parallel stat checks (list comparison)
RCLONE_CHUNK_SIZE="64M"   # multipart chunk size per file
RCLONE_STREAMS=4          # per-file parallel streams (for large single files)

TAG="${GAMES_TAG:-latest}"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)     TAG="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) echo "Unknown flag: $1"; exit 1 ;;
  esac
done

# ── Helpers ───────────────────────────────────────────────────────────────────
log()  { echo "[pack_games $(date '+%H:%M:%S')] $*"; }
size() { du -sh "$1" 2>/dev/null | cut -f1; }

install_rclone() {
  command -v rclone &>/dev/null && return
  log "Installing rclone..."
  # macOS
  if command -v brew &>/dev/null; then
    brew install rclone
  else
    curl -sSL https://rclone.org/install.sh | bash
  fi
}

configure_rclone() {
  mkdir -p "${HOME}/.config/rclone"
  # Write only if not already configured for r2
  if ! grep -q '\[r2\]' "${HOME}/.config/rclone/rclone.conf" 2>/dev/null; then
    cat >> "${HOME}/.config/rclone/rclone.conf" <<RCLONE
[r2]
type = s3
provider = Cloudflare
access_key_id = ${R2_ACCESS_KEY_ID}
secret_access_key = ${R2_SECRET_ACCESS_KEY}
endpoint = https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com
acl = private
chunk_size = ${RCLONE_CHUNK_SIZE}
RCLONE
    log "rclone R2 remote configured."
  else
    log "rclone R2 remote already configured — skipping."
  fi
}

# Sync a local directory to R2 with no compression, full parallelism.
sync_to_r2() {
  local src="$1"          # absolute local path
  local r2_dest="$2"      # r2:bucket/path/
  [[ -d "$src" ]] || { log "SKIP: ${src} not found."; return; }

  local file_count
  file_count=$(find "$src" -type f | wc -l | tr -d ' ')
  log "Syncing ${src}  ($(size "$src"), ${file_count} files) → ${r2_dest}"

  local dry_flag=""
  (( DRY_RUN )) && dry_flag="--dry-run"

  rclone sync "$src" "$r2_dest" \
    ${dry_flag} \
    --transfers ${RCLONE_TRANSFERS} \
    --checkers ${RCLONE_CHECKERS} \
    --s3-chunk-size ${RCLONE_CHUNK_SIZE} \
    --multi-thread-streams ${RCLONE_STREAMS} \
    --multi-thread-cutoff 256M \
    --no-compress \
    --exclude '*.tmp' \
    --exclude '*crash*' \
    --progress \
    --stats 5s \
    --stats-one-line

  if (( ! DRY_RUN )); then
    log "  Sync complete → ${r2_dest}"
  fi
}

# ── Main ──────────────────────────────────────────────────────────────────────
install_rclone
configure_rclone

log "══════════════════════════════════════════════"
log "Game Backup → R2 (no compression, parallel)"
log "  Bucket prefix: ${R2_BUCKET}/${R2_GAMES_PREFIX}/${TAG}/"
log "  Transfers: ${RCLONE_TRANSFERS}  Chunk: ${RCLONE_CHUNK_SIZE}"
(( DRY_RUN )) && log "  *** DRY RUN — no files will be written ***"
log "══════════════════════════════════════════════"

# ── 1. Chinese game directories ───────────────────────────────────────────────
# These are games that can't be reliably re-downloaded from a non-CN server.
# Western Steam games (Cyberpunk 2077 etc.) are NOT listed here — Steam
# re-downloads them fine and save progress syncs via Steam Cloud.
if [[ -z "$GAME_DIRS" ]]; then
  log "WARNING: GAME_DIRS is empty — nothing to back up."
  log "  Add to .env:  GAME_DIRS=\"/path/to/ZZZ /path/to/HonkaiStarRail\""
else
  for game_path in $GAME_DIRS; do
    if [[ ! -d "$game_path" ]]; then
      log "WARNING: ${game_path} does not exist, skipping."
      continue
    fi
    game_name="$(basename "$game_path")"
    r2_dest="r2:${R2_BUCKET}/${R2_GAMES_PREFIX}/${TAG}/${game_name}/"
    sync_to_r2 "$game_path" "$r2_dest"
  done
fi

# ── 2. Sunshine config (credentials, TLS certs, app list, pairing data) ───────
# Storing this means a new VM instance does NOT need to re-pair with Moonlight.
if [[ -d "$SUNSHINE_CONFIG_DIR" ]]; then
  sync_to_r2 "$SUNSHINE_CONFIG_DIR" \
    "r2:${R2_BUCKET}/${R2_GAMES_PREFIX}/${TAG}/sunshine/"
else
  log "Sunshine config dir ${SUNSHINE_CONFIG_DIR} not found — skipping."
fi

# ── 3. Manifest ───────────────────────────────────────────────────────────────
MANIFEST="/tmp/manifest_games_$$.json"
cat > "$MANIFEST" <<JSON
{
  "schema_version": 2,
  "created_utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "tag": "${TAG}",
  "game_dirs": "${GAME_DIRS}",
  "method": "rclone-sync-no-compress"
}
JSON
if (( ! DRY_RUN )); then
  rclone copyto "$MANIFEST" \
    "r2:${R2_BUCKET}/${R2_GAMES_PREFIX}/${TAG}/manifest.json"
fi
rm -f "$MANIFEST"

log "══════════════════════════════════════════════"
log "Done."
if (( ! DRY_RUN )); then
  log "Files at: r2:${R2_BUCKET}/${R2_GAMES_PREFIX}/${TAG}/"
  rclone lsd "r2:${R2_BUCKET}/${R2_GAMES_PREFIX}/${TAG}/" 2>/dev/null || true
fi
log "══════════════════════════════════════════════"
