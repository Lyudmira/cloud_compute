#!/usr/bin/env bash
# =============================================================================
# ai/pack.sh — End-of-day: split /workspace into multiple GHCR snapshots.
#
# Snapshot layout:
#   <tag>-base                     core workspace without conda envs / runs / weights
#   <tag>-conda-<env>             one package per conda env directory
#   <tag>-run-<root>-<name>       one package per run/output/wandb subdirectory
#   <tag>-weights-<group>         one package per checkpoint/weight directory
#   <tag>-manifest                JSON index of everything pushed for this tag
#
# This keeps each package smaller, makes selective download practical, and
# avoids a monolithic workspace archive hitting GHCR's 10 GB layer limit.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/.env" ]] && source "${SCRIPT_DIR}/.env"
for f in /root/.env /workspace/.env; do [[ -f "$f" ]] && source "$f"; done

: "${GITHUB_USER:?Set GITHUB_USER}"
: "${GITHUB_TOKEN:?Set GITHUB_TOKEN}"
: "${GHCR_AI_REPO:=ghcr.io/${GITHUB_USER}/runpod-ai-env}"
: "${WORKSPACE_DIR:=/workspace}"
: "${AI_ENV_TAG:=latest}"
: "${CONDA_ENVS_DIRS:=${WORKSPACE_DIR}/miniconda3/envs ${WORKSPACE_DIR}/conda/envs ${WORKSPACE_DIR}/.conda/envs}"
: "${RUN_ROOTS:=runs outputs wandb}"
: "${WEIGHT_ROOTS:=checkpoints}"
ZSTD_THREADS=0
ZSTD_LEVEL=-1
SPLIT_SIZE="8G"
ORAS_VERSION="1.2.0"
WORK_DIR="/tmp/pack_ai_$$"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) AI_ENV_TAG="$2"; shift 2 ;;
    *) echo "Unknown flag: $1"; exit 1 ;;
  esac
done

log() { echo "[pack_ai $(date '+%H:%M:%S')] $*"; }
hr() { echo "──────────────────────────────────────────────────────"; }
size() { du -sh "$1" 2>/dev/null | cut -f1; }

json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  printf '%s' "$s"
}

safe_name() {
  printf '%s' "$1" | tr '/[:space:]' '--' | tr -cd '[:alnum:]._-'
}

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

is_weight_file() {
  case "$1" in
    *.ckpt|*.pth|*.safetensors|*.h5|*.bin) return 0 ;;
    *) return 1 ;;
  esac
}

declare -a MANIFEST_ENTRIES=()

push_archive() {
  local kind="$1"
  local source_rel="$2"
  local tag_suffix="$3"
  local archive_path="$4"
  local media_type="$5"
  local archive_bytes split_count=0
  local -a artifacts=()

  archive_bytes=$(stat -c%s "$archive_path")
  if (( archive_bytes > 8 * 1024 * 1024 * 1024 )); then
    log "  ${tag_suffix}: > 8 GB — splitting into ${SPLIT_SIZE} parts..."
    split -b "${SPLIT_SIZE}" --suffix-length=3 --numeric-suffixes \
      "$archive_path" "${archive_path}.part."
    rm -f "$archive_path"
    for part in "${archive_path}.part."*; do
      artifacts+=("${part}:${media_type}.split")
      ((split_count += 1))
    done
  else
    artifacts+=("${archive_path}:${media_type}")
  fi

  local ref="${GHCR_AI_REPO}:${AI_ENV_TAG}-${tag_suffix}"
  log "Pushing ${ref}"
  for item in "${artifacts[@]}"; do
    log "  $(basename "${item%%:*}")  ($(size "${item%%:*}"))"
  done
  oras push \
    --concurrency 4 \
    --annotation "org.opencontainers.image.description=RunPod AI snapshot (${kind})" \
    "${ref}" \
    "${artifacts[@]}"

  MANIFEST_ENTRIES+=(
    "{\"kind\":\"$(json_escape "$kind")\",\"tag\":\"$(json_escape "${AI_ENV_TAG}-${tag_suffix}")\",\"source\":\"$(json_escape "$source_rel")\",\"size\":\"$(json_escape "$(size "${artifacts[0]%%:*}")")\",\"split_count\":${split_count}}"
  )
}

pack_relative_path() {
  local rel_path="$1"
  local kind="$2"
  local suffix="$3"
  local archive_path="${WORK_DIR}/${suffix}.tar.zst"
  local rel_parent="${rel_path%/*}"
  local rel_base="${rel_path##*/}"
  local tar_base="${WORKSPACE_PARENT}"
  local target="$WORKSPACE_NAME"

  if [[ "$rel_parent" != "$rel_path" ]]; then
    tar_base="${WORKSPACE_DIR}/${rel_parent}"
    target="$rel_base"
  fi

  log "Compressing ${rel_path}..."
  tar -C "$tar_base" \
    --use-compress-program="zstd ${ZSTD_LEVEL} -T${ZSTD_THREADS}" \
    -cf "$archive_path" \
    "$target"

  push_archive "$kind" "$rel_path" "$suffix" "$archive_path" "application/vnd.ai.snapshot.${kind}"
}

mkdir -p "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

[[ -d "$WORKSPACE_DIR" ]] || { echo "ERROR: ${WORKSPACE_DIR} does not exist."; exit 1; }

WORKSPACE_PARENT="$(dirname "$WORKSPACE_DIR")"
WORKSPACE_NAME="$(basename "$WORKSPACE_DIR")"

hr
log "Packing ${WORKSPACE_DIR} into split GHCR snapshots"
log "  Repo: ${GHCR_AI_REPO}"
log "  Tag:  ${AI_ENV_TAG}"
log "  Disk usage: $(size "$WORKSPACE_DIR")"
hr

install_oras
install_zstd
echo "$GITHUB_TOKEN" | oras login ghcr.io -u "$GITHUB_USER" --password-stdin

rm -f "${WORKSPACE_DIR}/.ghcr_restored"
log "Sentinel removed — next fresh pod can restore from GHCR."

declare -a BASE_EXCLUDES=(
  --exclude='*.pyc'
  --exclude='__pycache__'
  --exclude='.git'
  --exclude='*.tmp'
  --exclude='.ghcr_restored'
)

declare -a CONDA_ENV_RELS=()
for envs_dir in $CONDA_ENVS_DIRS; do
  [[ -d "$envs_dir" ]] || continue
  while IFS= read -r -d '' env_dir; do
    env_dir="${env_dir%/}"
    env_name="$(basename "$env_dir")"
    rel_env="${env_dir#${WORKSPACE_DIR}/}"
    CONDA_ENV_RELS+=("$rel_env")
    BASE_EXCLUDES+=("--exclude=${rel_env}")
    pack_relative_path "$rel_env" "conda-env" "conda-$(safe_name "$env_name")"
  done < <(find "$envs_dir" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
done

for root in $RUN_ROOTS; do
  root_dir="${WORKSPACE_DIR}/${root}"
  [[ -d "$root_dir" ]] || continue
  BASE_EXCLUDES+=("--exclude=${root}")
  while IFS= read -r -d '' run_dir; do
    run_dir="${run_dir%/}"
    run_name="$(basename "$run_dir")"
    rel_run="${run_dir#${WORKSPACE_DIR}/}"
    pack_relative_path "$rel_run" "run" "run-$(safe_name "$root")-$(safe_name "$run_name")"
  done < <(find "$root_dir" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
done

for root in $WEIGHT_ROOTS; do
  root_dir="${WORKSPACE_DIR}/${root}"
  [[ -d "$root_dir" ]] || continue
  BASE_EXCLUDES+=("--exclude=${root}")
  while IFS= read -r -d '' group_dir; do
    group_dir="${group_dir%/}"
    group_name="$(basename "$group_dir")"
    rel_group="${group_dir#${WORKSPACE_DIR}/}"
    pack_relative_path "$rel_group" "weights" "weights-$(safe_name "$root")-$(safe_name "$group_name")"
  done < <(find "$root_dir" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
done

declare -a ROOT_WEIGHT_FILES=()
while IFS= read -r -d '' weight_file; do
  weight_file="${weight_file#${WORKSPACE_DIR}/}"
  ROOT_WEIGHT_FILES+=("$weight_file")
done < <(
  find "$WORKSPACE_DIR" -maxdepth 1 -type f \
    \( -name '*.ckpt' -o -name '*.pth' -o -name '*.safetensors' -o -name '*.h5' -o -name '*.bin' \) \
    -print0 | sort -z
)

if (( ${#ROOT_WEIGHT_FILES[@]} > 0 )); then
  archive_path="${WORK_DIR}/weights-root.tar.zst"
  log "Compressing root-level weight files..."
  tar -C "$WORKSPACE_DIR" \
    --use-compress-program="zstd ${ZSTD_LEVEL} -T${ZSTD_THREADS}" \
    -cf "$archive_path" \
    "${ROOT_WEIGHT_FILES[@]}"
  for weight_file in "${ROOT_WEIGHT_FILES[@]}"; do
    BASE_EXCLUDES+=("--exclude=${weight_file}")
  done
  push_archive "weights" "workspace-root-files" "weights-root" "$archive_path" "application/vnd.ai.snapshot.weights"
fi

BASE_ARCHIVE="${WORK_DIR}/base.tar.zst"
log "Compressing base workspace..."
tar -C "$WORKSPACE_PARENT" \
  "${BASE_EXCLUDES[@]}" \
  --use-compress-program="zstd ${ZSTD_LEVEL} -T${ZSTD_THREADS}" \
  -cf "$BASE_ARCHIVE" \
  "$WORKSPACE_NAME"
push_archive "base" "$WORKSPACE_NAME" "base" "$BASE_ARCHIVE" "application/vnd.ai.snapshot.base"

MANIFEST="${WORK_DIR}/manifest.json"
{
  echo "{"
  echo "  \"schema_version\": 3,"
  echo "  \"created_utc\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","
  echo "  \"host\": \"$(json_escape "$(hostname)")\","
  echo "  \"workspace_dir\": \"$(json_escape "$WORKSPACE_DIR")\","
  echo "  \"repo\": \"$(json_escape "$GHCR_AI_REPO")\","
  echo "  \"tag\": \"$(json_escape "$AI_ENV_TAG")\","
  echo "  \"conda_env_dirs\": \"$(json_escape "$CONDA_ENVS_DIRS")\","
  echo "  \"artifacts\": ["
  for i in "${!MANIFEST_ENTRIES[@]}"; do
    suffix=","
    [[ "$i" -eq $((${#MANIFEST_ENTRIES[@]} - 1)) ]] && suffix=""
    echo "    ${MANIFEST_ENTRIES[$i]}${suffix}"
  done
  echo "  ]"
  echo "}"
} > "$MANIFEST"

log "Pushing manifest ${GHCR_AI_REPO}:${AI_ENV_TAG}-manifest"
oras push \
  --concurrency 4 \
  --annotation "org.opencontainers.image.description=RunPod AI snapshot manifest" \
  "${GHCR_AI_REPO}:${AI_ENV_TAG}-manifest" \
  "${MANIFEST}:application/vnd.ai.snapshot.manifest"

hr
log "Done."
log "  Restore base:      ${GHCR_AI_REPO}:${AI_ENV_TAG}-base"
log "  Restore manifest:  ${GHCR_AI_REPO}:${AI_ENV_TAG}-manifest"
log "  Conda envs:        one tag per env"
log "  Runs / weights:    one tag per directory group"
hr
