#!/usr/bin/env bash
# =============================================================================
# ai/onstart.sh — Restore /workspace on a fresh vast.ai instance.
#
# Paste into vast.ai's "On-start Script" field (Docker or VM mode).
# Set these env vars in the vast.ai Environment tab:
#   GITHUB_USER, GITHUB_TOKEN, GHCR_AI_REPO, AI_ENV_TAG
#
# What it does:
#   1. Install ORAS (~30 MB binary)
#   2. Pull workspace artifact(s) from GHCR
#   3. Reassemble splits if workspace was > 8 GB
#   4. Extract to $WORKSPACE_DIR  (overwrites existing files)
#   5. Optionally pull latest checkpoints from R2
# =============================================================================
set -euo pipefail

for f in /root/.env /workspace/.env; do [[ -f "$f" ]] && source "$f"; done

# ── Configuration ─────────────────────────────────────────────────────────────
: "${GITHUB_USER:?Set GITHUB_USER in vast.ai env vars}"
: "${GITHUB_TOKEN:?Set GITHUB_TOKEN in vast.ai env vars}"
: "${GHCR_AI_REPO:=ghcr.io/${GITHUB_USER}/vastai-ai-env}"
: "${AI_ENV_TAG:=latest}"
: "${WORKSPACE_DIR:=/workspace}"
: "${RESTORE_CHECKPOINTS:=0}"
ORAS_VERSION="1.2.0"
PULL_DIR="/tmp/ai_pull_$$"
LOG="/var/log/onstart_ai.log"

log() { echo "[onstart_ai $(date '+%H:%M:%S')] $*" | tee -a "$LOG"; }

# ── Install tools ─────────────────────────────────────────────────────────────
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

# ── Pull ──────────────────────────────────────────────────────────────────────
mkdir -p "$PULL_DIR"
trap 'rm -rf "$PULL_DIR"' EXIT

install_oras
install_zstd

log "Logging in to ghcr.io..."
echo "$GITHUB_TOKEN" | oras login ghcr.io -u "$GITHUB_USER" --password-stdin

log "Pulling from ${GHCR_AI_REPO}:${AI_ENV_TAG}..."
oras pull \
  --concurrency 4 \
  --output "$PULL_DIR" \
  "${GHCR_AI_REPO}:${AI_ENV_TAG}"

log "Downloaded:"
ls -lh "$PULL_DIR"

# ── Reassemble splits if workspace was chunked ────────────────────────────────
if ls "${PULL_DIR}/workspace.part."* &>/dev/null 2>&1; then
  log "Reassembling split parts..."
  cat "${PULL_DIR}/workspace.part."* > "${PULL_DIR}/workspace.tar.zst"
  rm -f "${PULL_DIR}/workspace.part."*
  log "Reassembly done."
fi

# ── Extract workspace ─────────────────────────────────────────────────────────
ARCHIVE="${PULL_DIR}/workspace.tar.zst"
[[ -f "$ARCHIVE" ]] || { log "ERROR: workspace.tar.zst not found in pull output."; exit 1; }

WORKSPACE_PARENT="$(dirname "$WORKSPACE_DIR")"
log "Extracting to ${WORKSPACE_PARENT}..."
mkdir -p "$WORKSPACE_PARENT"
tar -C "$WORKSPACE_PARENT" \
  --use-compress-program="zstd -d -T0" \
  -xf "$ARCHIVE"
rm -f "$ARCHIVE"
log "Workspace extracted to ${WORKSPACE_DIR}."

# ── Optional: pull checkpoints from R2 ───────────────────────────────────────
if (( RESTORE_CHECKPOINTS )) && [[ -n "${R2_ACCOUNT_ID:-}" ]]; then
  log "Pulling checkpoints from R2..."
  command -v rclone &>/dev/null || curl -sSL https://rclone.org/install.sh | bash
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
  rclone copy "r2:${R2_BUCKET:-vastai-private}/${R2_CKPT_PREFIX:-checkpoints}/" \
    "${WORKSPACE_DIR}/checkpoints/" \
    --transfers 8 --progress --stats-one-line \
    || log "WARNING: rclone checkpoint sync failed."
fi

log "======================================"
log "Restore complete."
log "  Workspace: ${WORKSPACE_DIR}"
log "  Full log:  ${LOG}"
log "======================================"
