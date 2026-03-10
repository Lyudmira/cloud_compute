#!/usr/bin/env bash
# =============================================================================
# ai/pack.sh — End-of-day: snapshot /workspace → GHCR via ORAS.
#
# Run this manually at the END of your work session, BEFORE destroying
# the RunPod Network Volume.
#
# Workflow:
#   1. Removes the sentinel file (.ghcr_restored) so tomorrow's first pod
#      knows to do a fresh restore.
#   2. Packs /workspace as-is (conda envs, code, configs — everything).
#   3. Pushes to GHCR.  Content-addressed: unchanged files are not re-uploaded.
#
# After this script completes: destroy the Network Volume in RunPod's UI.
# Tomorrow: create a new Network Volume, start a pod, run ai/onstart.sh.
#
# Exclusions (should live in R2, not GHCR):
#   *.ckpt / *.pth / *.safetensors / *.h5 — model weights
#   outputs/ / wandb/ / runs/             — training artefacts
#   __pycache__ / *.pyc / .git            — transient
#
# Usage (inside any RunPod pod with the Network Volume mounted):
#   bash ai/pack.sh [--tag v1] [--include-weights]
#
# Dependencies (auto-installed if absent): oras, zstd
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/.env" ]] && source "${SCRIPT_DIR}/.env"
for f in /root/.env /workspace/.env; do [[ -f "$f" ]] && source "$f"; done

# ── Configuration ─────────────────────────────────────────────────────────────
: "${GITHUB_USER:?Set GITHUB_USER}"
: "${GITHUB_TOKEN:?Set GITHUB_TOKEN}"
: "${GHCR_AI_REPO:=ghcr.io/${GITHUB_USER}/vastai-ai-env}"
: "${WORKSPACE_DIR:=/workspace}"
: "${AI_ENV_TAG:=latest}"
ZSTD_THREADS=0   # 0 = all cores
ZSTD_LEVEL=-1    # fastest; raise to -6 for ~20% smaller at 3× slower
SPLIT_SIZE="8G"  # GHCR layer hard-limit = 10 GB; keep 2 GB headroom
ORAS_VERSION="1.2.0"
WORK_DIR="/tmp/pack_ai_$$"
INCLUDE_WEIGHTS=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)             AI_ENV_TAG="$2"; shift 2 ;;
    --include-weights) INCLUDE_WEIGHTS=1; shift ;;
    *) echo "Unknown flag: $1"; exit 1 ;;
  esac
done

# ── Helpers ───────────────────────────────────────────────────────────────────
log()  { echo "[pack_ai $(date '+%H:%M:%S')] $*"; }
hr()   { echo "──────────────────────────────────────────────────────"; }
size() { du -sh "$1" 2>/dev/null | cut -f1; }

install_oras() {
  command -v oras &>/dev/null && return
  log "Installing ORAS ${ORAS_VERSION}..."
  curl -sSLo /tmp/oras.tar.gz \
    "https://github.com/oras-project/oras/releases/download/v${ORAS_VERSION}/oras_${ORAS_VERSION}_linux_amd64.tar.gz"
  tar -xf /tmp/oras.tar.gz -C /tmp oras
  sudo mv /tmp/oras /usr/local/bin/oras
  rm -f /tmp/oras.tar.gz
  log "ORAS $(oras version) ready."
}

install_zstd() {
  command -v zstd &>/dev/null && return
  apt-get install -y -qq zstd
}

# ── Main ──────────────────────────────────────────────────────────────────────
mkdir -p "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

[[ -d "$WORKSPACE_DIR" ]] || { echo "ERROR: ${WORKSPACE_DIR} does not exist."; exit 1; }

hr
log "Packing ${WORKSPACE_DIR}  →  ${GHCR_AI_REPO}:${AI_ENV_TAG}"
log "  Disk usage: $(size "$WORKSPACE_DIR")"
hr

install_oras
install_zstd

echo "$GITHUB_TOKEN" | oras login ghcr.io -u "$GITHUB_USER" --password-stdin

# Remove sentinel so tomorrow's first pod triggers a fresh GHCR restore.
# (If this pod is not destroyed — unlikely — the sentinel will be re-created
# by onstart.sh next time it runs.)
rm -f "${WORKSPACE_DIR}/.ghcr_restored"
log "Sentinel removed — tomorrow's first pod will do a fresh restore."

# ── Build exclusion list ───────────────────────────────────────────────────────
EXCLUDES=(
  --exclude='*.pyc'
  --exclude='__pycache__'
  --exclude='.git'
  --exclude='wandb'
  --exclude='runs'
  --exclude='outputs'
  --exclude='*.tmp'
)
if (( ! INCLUDE_WEIGHTS )); then
  EXCLUDES+=(
    --exclude='*.ckpt'
    --exclude='*.pth'
    --exclude='*.safetensors'
    --exclude='*.h5'
    --exclude='*.bin'
  )
  log "  Weights excluded (use --include-weights to pack them too)"
fi

# ── Compress workspace ────────────────────────────────────────────────────────
ARCHIVE="${WORK_DIR}/workspace.tar.zst"
log "Compressing..."
tar -C "$(dirname "$WORKSPACE_DIR")" \
  "${EXCLUDES[@]}" \
  --use-compress-program="zstd ${ZSTD_LEVEL} -T${ZSTD_THREADS}" \
  -cf "$ARCHIVE" \
  "$(basename "$WORKSPACE_DIR")"

PACKED_SIZE=$(size "$ARCHIVE")
ARCHIVE_BYTES=$(stat -c%s "$ARCHIVE")
log "  Compressed size: ${PACKED_SIZE}"

# ── Split if > 8 GB ───────────────────────────────────────────────────────────
declare -a ARTIFACTS=()
LIMIT=$(( 8 * 1024 * 1024 * 1024 ))

if (( ARCHIVE_BYTES > LIMIT )); then
  log "  > 8 GB — splitting into ${SPLIT_SIZE} parts..."
  split -b "${SPLIT_SIZE}" --suffix-length=3 --numeric-suffixes \
    "$ARCHIVE" "${WORK_DIR}/workspace.part."
  rm "$ARCHIVE"
  for part in "${WORK_DIR}/workspace.part."*; do
    ARTIFACTS+=("${part}:application/vnd.ai-env.workspace.split")
  done
  log "  Split into ${#ARTIFACTS[@]} parts."
else
  ARTIFACTS+=("${ARCHIVE}:application/vnd.ai-env.workspace")
fi

# ── Manifest ──────────────────────────────────────────────────────────────────
MANIFEST="${WORK_DIR}/manifest.json"
cat > "$MANIFEST" <<JSON
{
  "schema_version": 2,
  "created_utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "host": "$(hostname)",
  "workspace_dir": "${WORKSPACE_DIR}",
  "packed_size": "${PACKED_SIZE}",
  "include_weights": ${INCLUDE_WEIGHTS},
  "tag": "${AI_ENV_TAG}"
}
JSON
ARTIFACTS+=("${MANIFEST}:application/vnd.ai-env.manifest")

# ── Push ──────────────────────────────────────────────────────────────────────
hr
log "Pushing ${#ARTIFACTS[@]} artifact(s) to GHCR..."
for a in "${ARTIFACTS[@]}"; do
  log "  $(basename "${a%%:*}")  ($(size "${a%%:*}"))"
done
hr

oras push \
  --concurrency 4 \
  --annotation "org.opencontainers.image.description=vast.ai workspace snapshot" \
  "${GHCR_AI_REPO}:${AI_ENV_TAG}" \
  "${ARTIFACTS[@]}"

hr
log "Done.  Tag: ${GHCR_AI_REPO}:${AI_ENV_TAG}"
log "Restore with:  bash ai/onstart.sh"
hr
