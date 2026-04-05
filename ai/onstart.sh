#!/usr/bin/env bash
# =============================================================================
# ai/onstart.sh — Restore split RunPod AI snapshots from GHCR.
#
# Default restore profile:
#   - base workspace: yes
#   - conda env packages: yes
#   - run packages: no
#   - weight packages: no
#
# Override with:
#   RESTORE_BASE=1
#   RESTORE_CONDA_ENVS=1
#   RESTORE_RUNS=1
#   RESTORE_WEIGHTS=1
#
# Optional filters:
#   RESTORE_RUN_TAGS="run-outputs-exp1 run-runs-train42"
#   RESTORE_WEIGHT_TAGS="weights-checkpoints-exp1 weights-root"
#   RESTORE_CONDA_TAGS="conda-nerfstudio conda-pytorch3d"
# =============================================================================
set -euo pipefail

for f in /root/.env /workspace/.env; do [[ -f "$f" ]] && source "$f"; done

: "${GITHUB_USER:?Set GITHUB_USER in RunPod pod env vars}"
: "${GITHUB_TOKEN:?Set GITHUB_TOKEN in RunPod pod env vars}"
: "${GHCR_AI_REPO:=ghcr.io/${GITHUB_USER}/runpod-ai-env}"
: "${AI_ENV_TAG:=latest}"
: "${WORKSPACE_DIR:=/workspace}"
: "${RESTORE_BASE:=1}"
: "${RESTORE_CONDA_ENVS:=1}"
: "${RESTORE_RUNS:=0}"
: "${RESTORE_WEIGHTS:=0}"
: "${RESTORE_RUN_TAGS:=}"
: "${RESTORE_WEIGHT_TAGS:=}"
: "${RESTORE_CONDA_TAGS:=}"
ORAS_VERSION="1.2.0"
PULL_DIR="/tmp/ai_pull_$$"
LOG="/var/log/onstart_ai.log"
SENTINEL="${WORKSPACE_DIR}/.ghcr_restored"

log() { echo "[onstart_ai $(date '+%H:%M:%S')] $*" | tee -a "$LOG"; }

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

pull_ref() {
  local ref="$1"
  local out_dir="$2"
  log "Pulling ${ref}..."
  mkdir -p "$out_dir"
  oras pull \
    --concurrency 4 \
    --output "$out_dir" \
    "$ref"
}

materialize_archive() {
  local archive_dir="$1"
  local archive_path
  if ls "${archive_dir}"/*.part.* &>/dev/null 2>&1; then
    archive_path="${archive_dir}/bundle.tar.zst"
    cat "${archive_dir}"/*.part.* > "$archive_path"
    rm -f "${archive_dir}"/*.part.*
    printf '%s\n' "$archive_path"
    return 0
  fi

  archive_path="$(find "$archive_dir" -maxdepth 1 -type f -name '*.tar.zst' | head -1)"
  [[ -n "$archive_path" ]] || return 1
  printf '%s\n' "$archive_path"
}

extract_ref() {
  local ref="$1"
  local archive_dir="$2"
  local archive_path
  pull_ref "$ref" "$archive_dir"
  archive_path="$(materialize_archive "$archive_dir")" || {
    log "ERROR: no archive found in ${archive_dir} for ${ref}"
    exit 1
  }
  tar -C "$(dirname "$WORKSPACE_DIR")" \
    --use-compress-program="zstd -d -T0" \
    -xf "$archive_path"
}

pull_manifest_names() {
  local manifest_dir="${PULL_DIR}/manifest"
  pull_ref "${GHCR_AI_REPO}:${AI_ENV_TAG}-manifest" "$manifest_dir"
  find "$manifest_dir" -maxdepth 1 -type f -name 'manifest.json' | head -1
}

extract_group_from_manifest() {
  local manifest_file="$1"
  local kind="$2"
  local mode="$3"
  local filter_tags="$4"
  local entry tag ref archive_dir

  [[ "$mode" == "1" ]] || return 0

  while IFS= read -r entry; do
    tag="$(printf '%s\n' "$entry" | sed -n 's/.*"tag":"\([^"]*\)".*/\1/p')"
    [[ -n "$tag" ]] || continue
    if [[ -n "$filter_tags" ]] && [[ " ${filter_tags} " != *" ${tag} "* ]]; then
      continue
    fi
    ref="${GHCR_AI_REPO}:${tag}"
    archive_dir="${PULL_DIR}/${tag}"
    extract_ref "$ref" "$archive_dir"
  done < <(grep "\"kind\":\"${kind}\"" "$manifest_file")
}

mkdir -p "$PULL_DIR"
trap 'rm -rf "$PULL_DIR"' EXIT

if [[ -f "$SENTINEL" ]]; then
  log "Sentinel found — Network Volume already populated."
  log "Skipping restore. Remove ${SENTINEL} to force a fresh restore."
  exit 0
fi

install_oras
install_zstd

log "Logging in to ghcr.io..."
echo "$GITHUB_TOKEN" | oras login ghcr.io -u "$GITHUB_USER" --password-stdin

mkdir -p "$(dirname "$WORKSPACE_DIR")"
manifest_file="$(pull_manifest_names)"
[[ -n "$manifest_file" ]] || { log "ERROR: snapshot manifest not found."; exit 1; }

log "Restore profile:"
log "  base:   ${RESTORE_BASE}"
log "  conda:  ${RESTORE_CONDA_ENVS}"
log "  runs:   ${RESTORE_RUNS}"
log "  weight: ${RESTORE_WEIGHTS}"

if (( RESTORE_BASE )); then
  extract_ref "${GHCR_AI_REPO}:${AI_ENV_TAG}-base" "${PULL_DIR}/base"
fi

extract_group_from_manifest "$manifest_file" "conda-env" "$RESTORE_CONDA_ENVS" "$RESTORE_CONDA_TAGS"
extract_group_from_manifest "$manifest_file" "run" "$RESTORE_RUNS" "$RESTORE_RUN_TAGS"
extract_group_from_manifest "$manifest_file" "weights" "$RESTORE_WEIGHTS" "$RESTORE_WEIGHT_TAGS"

touch "$SENTINEL"

log "======================================"
log "Restore complete."
log "  Workspace: ${WORKSPACE_DIR}"
log "  Sentinel:  ${SENTINEL}"
log "  Full log:  ${LOG}"
log "======================================"
