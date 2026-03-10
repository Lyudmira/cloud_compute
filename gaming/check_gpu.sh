#!/usr/bin/env bash
# =============================================================================
# gaming/check_gpu.sh — Remote gaming feasibility diagnostic.
#
# Run this INSIDE a vast.ai VM instance to determine whether the machine
# is suitable for game streaming BEFORE committing to it.
#
# Checks performed:
#   [GPU]      Driver version, GPU model, VRAM, ROP / render units
#   [ENCODE]   NVENC availability and supported codecs (H.264, HEVC, AV1)
#   [DISPLAY]  X server, OpenGL renderer, Vulkan, virtual framebuffer
#   [CAPTURE]  NVFBC availability (zero-copy capture for Sunshine)
#   [NETWORK]  Bandwidth estimate (fast.com via curl), latency to your region
#   [AUDIO]    PulseAudio / ALSA presence (needed for game audio in stream)
#
# Outputs a PASS/WARN/FAIL summary at the end with recommendations.
# =============================================================================
set -uo pipefail

LOG="/tmp/check_gpu_$(date +%s).log"
declare -a PASSES=() WARNS=() FAILS=()

pass() { echo -e "  [\033[32mPASS\033[0m] $*"; PASSES+=("$*"); echo "[PASS] $*" >> "$LOG"; }
warn() { echo -e "  [\033[33mWARN\033[0m] $*"; WARNS+=("$*");  echo "[WARN] $*" >> "$LOG"; }
fail() { echo -e "  [\033[31mFAIL\033[0m] $*"; FAILS+=("$*");  echo "[FAIL] $*" >> "$LOG"; }
hdr()  { echo; echo "── $* ──────────────────────────────────────────────"; }

hdr "GPU: Model & Driver"

if ! command -v nvidia-smi &>/dev/null; then
  fail "nvidia-smi not found — no NVIDIA driver installed or not a GPU instance."
else
  GPU_NAME=$(nvidia-smi --query-gpu=name --format=csv,noheader | head -1 | xargs)
  GPU_VRAM=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader | head -1 | xargs)
  DRIVER_VER=$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -1 | xargs)
  DRIVER_MAJOR=${DRIVER_VER%%.*}

  echo "    GPU:     ${GPU_NAME}"
  echo "    VRAM:    ${GPU_VRAM}"
  echo "    Driver:  ${DRIVER_VER}"

  # ROP check: consumer/Quadro RTX cards have ROPs; A100/H100 do not
  if echo "$GPU_NAME" | grep -qiE 'RTX|GTX|Quadro|6000|5000|4000|3000'; then
    pass "GPU '${GPU_NAME}' is a consumer/Quadro card — has ROP render units."
  elif echo "$GPU_NAME" | grep -qiE 'A100|H100|H200|A10G|A10'; then
    fail "GPU '${GPU_NAME}' is a data-center card — NO ROP units.  Games will not hardware-rasterize."
    echo "       Switch to an RTX 4090, 3090, or RTX 6000 Ada instance."
  else
    warn "Could not determine ROP support for '${GPU_NAME}'.  Verify manually."
  fi

  if (( DRIVER_MAJOR >= 525 )); then
    pass "Driver ${DRIVER_VER} ≥ 525 — NVFBC and modern NVENC supported."
  elif (( DRIVER_MAJOR >= 470 )); then
    warn "Driver ${DRIVER_VER}: NVFBC requires ≥525 for reliable headless capture. Upgrade recommended."
  else
    fail "Driver ${DRIVER_VER} is too old.  Minimum: 470, Recommended: ≥525."
  fi

  VRAM_MB=$(echo "$GPU_VRAM" | grep -o '[0-9]*' | head -1)
  if (( VRAM_MB >= 16000 )); then
    pass "VRAM ${GPU_VRAM} — enough for demanding titles at 1440p."
  elif (( VRAM_MB >= 8000 )); then
    warn "VRAM ${GPU_VRAM} — adequate for 1080p/1440p, may be tight for heavy modded games."
  else
    fail "VRAM ${GPU_VRAM} is below 8 GB — many modern games will struggle."
  fi
fi

hdr "NVENC: Hardware Video Encode"

TEST_SRC="/tmp/nvenc_test_src.yuv"
TEST_OUT="/tmp/nvenc_test.mp4"

if ! command -v ffmpeg &>/dev/null; then
  warn "ffmpeg not installed — cannot test NVENC.  Install with: apt-get install -y ffmpeg"
else
  # Generate a small test frame
  ffmpeg -loglevel error -f lavfi -i "testsrc=duration=1:size=1280x720:rate=30" \
    -pix_fmt yuv420p -t 1 -f rawvideo "$TEST_SRC" 2>/dev/null

  check_codec() {
    local codec="$1" name="$2"
    if ffmpeg -loglevel error \
        -f rawvideo -pixel_format yuv420p -video_size 1280x720 -framerate 30 \
        -i "$TEST_SRC" \
        -c:v "$codec" -b:v 10M -t 1 \
        -y "$TEST_OUT" 2>/dev/null; then
      pass "NVENC ${name} encode: OK  ($(stat -c%s "$TEST_OUT" 2>/dev/null || echo '?') bytes)"
    else
      fail "NVENC ${name} encode failed — codec '${codec}' unavailable."
    fi
  }

  check_codec "h264_nvenc"  "H.264"
  check_codec "hevc_nvenc"  "HEVC/H.265"
  check_codec "av1_nvenc"   "AV1"   # RTX 40-series+
  rm -f "$TEST_SRC" "$TEST_OUT"
fi

hdr "Display: X Server & OpenGL"

export DISPLAY="${DISPLAY:-:0}"

if DISPLAY="${DISPLAY}" xdpyinfo &>/dev/null 2>&1; then
  pass "X server responding on ${DISPLAY}."
  SCREEN=$(DISPLAY="${DISPLAY}" xdpyinfo | grep dimensions | awk '{print $2}')
  echo "    Resolution: ${SCREEN}"
else
  warn "X server not running on ${DISPLAY}.  onstart.sh will start it — run check_gpu.sh after onstart."
fi

if command -v glxinfo &>/dev/null; then
  GL_RENDERER=$(DISPLAY="${DISPLAY}" glxinfo 2>/dev/null | grep "OpenGL renderer" | head -1 || echo "")
  if echo "$GL_RENDERER" | grep -qi 'nvidia\|RTX\|GTX\|Quadro'; then
    pass "OpenGL renderer: ${GL_RENDERER##*: }"
  elif [[ -n "$GL_RENDERER" ]]; then
    warn "OpenGL renderer unexpected: ${GL_RENDERER##*: }  (expected NVIDIA)"
  else
    warn "glxinfo ran but no OpenGL renderer found — X may not be running."
  fi
else
  warn "glxinfo not installed.  Install: apt-get install -y mesa-utils"
fi

if command -v vulkaninfo &>/dev/null; then
  if DISPLAY="${DISPLAY}" vulkaninfo --summary 2>/dev/null | grep -qi 'deviceName.*NVIDIA'; then
    VK_DEV=$(DISPLAY="${DISPLAY}" vulkaninfo --summary 2>/dev/null | grep deviceName | head -1 | cut -d= -f2 | xargs)
    pass "Vulkan device: ${VK_DEV}"
  else
    warn "Vulkan: could not confirm NVIDIA device.  Run 'vulkaninfo --summary' manually."
  fi
else
  warn "vulkaninfo not installed.  Install: apt-get install -y vulkan-tools"
fi

hdr "NVFBC: Zero-Copy Framebuffer Capture"

# NVFBC check: try to load the kernel module and verify API availability
NV_FRLEVEL=/proc/driver/nvidia/params
if [[ -f "$NV_FRLEVEL" ]]; then
  if grep -qi 'NvFBCEnable' "$NV_FRLEVEL" 2>/dev/null; then
    pass "NvFBCEnable parameter found in NVIDIA driver."
  else
    warn "NvFBCEnable not visible in ${NV_FRLEVEL}.  Sunshine may fall back to x11 capture."
    echo "       If NVFBC fails at Sunshine launch, add  'capture = x11'  to sunshine.conf"
  fi
else
  warn "Cannot read /proc/driver/nvidia/params — verify at Sunshine startup."
fi

# Check if libnvidia-fbc is present
if ldconfig -p 2>/dev/null | grep -qi 'libnvidia-fbc'; then
  pass "libnvidia-fbc shared library found."
else
  warn "libnvidia-fbc not found in ldconfig.  Install: apt-get install -y libnvidia-encode-550"
fi

hdr "Network: Bandwidth & Latency"

# Quick bandwidth test using Cloudflare speed test endpoint
BW_MBPS=""
if command -v curl &>/dev/null; then
  echo "    Running 10-second download test..."
  START=$(date +%s%N)
  BYTES=$(curl -sSo /dev/null -w "%{size_download}" \
    --max-time 10 \
    "https://speed.cloudflare.com/__down?bytes=104857600" 2>/dev/null || echo 0)
  END=$(date +%s%N)
  ELAPSED_S=$(( (END - START) / 1000000000 ))
  (( ELAPSED_S > 0 )) && BW_MBPS=$(( BYTES * 8 / ELAPSED_S / 1000000 )) || BW_MBPS=0
  echo "    Download: ~${BW_MBPS} Mbps"

  # Streaming at 1080p60 HEVC: ~20-30 Mbps.  1440p60: ~40-60 Mbps.
  if (( BW_MBPS >= 100 )); then
    pass "Bandwidth ${BW_MBPS} Mbps — excellent for 1440p streaming."
  elif (( BW_MBPS >= 50 )); then
    pass "Bandwidth ${BW_MBPS} Mbps — good for 1080p streaming."
  elif (( BW_MBPS >= 20 )); then
    warn "Bandwidth ${BW_MBPS} Mbps — marginal. 1080p/30fps may work; 1440p/60fps will not."
  else
    fail "Bandwidth ${BW_MBPS} Mbps — too low for smooth streaming. Choose a faster vast.ai host."
  fi
fi

# Latency to common Moonlight client regions
echo "    Latency probes:"
for host in 8.8.8.8 1.1.1.1; do
  RTT=$(ping -c 4 -q "$host" 2>/dev/null | awk -F'/' '/rtt/{print $5}' || echo "?")
  echo "      ${host}: ${RTT} ms avg"
done
echo "    NOTE: Moonlight requires <40 ms RTT for comfortable play."

hdr "Audio"

if command -v pulseaudio &>/dev/null; then
  pass "PulseAudio installed."
else
  warn "PulseAudio not installed.  Game audio will not stream.  Install: apt-get install -y pulseaudio"
fi

if command -v pactl &>/dev/null && pactl info &>/dev/null 2>&1; then
  pass "PulseAudio daemon running."
else
  warn "PulseAudio not running.  onstart.sh starts it; otherwise run 'pulseaudio --daemonize'."
fi

hdr "Sunshine Binary"

if command -v sunshine &>/dev/null; then
  pass "Sunshine found: $(command -v sunshine)"
  sunshine --version 2>/dev/null | head -1 | while read -r v; do echo "    Version: $v"; done
else
  warn "Sunshine not installed yet.  onstart.sh will install it."
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo
echo "════════════════════════════════════════════════════════"
echo "  CHECK SUMMARY"
echo "════════════════════════════════════════════════════════"
echo -e "  \033[32mPASS\033[0m ${#PASSES[@]}   \033[33mWARN\033[0m ${#WARNS[@]}   \033[31mFAIL\033[0m ${#FAILS[@]}"
echo

if (( ${#FAILS[@]} == 0 )); then
  echo -e "  \033[32m✓ This machine should support game streaming.\033[0m"
  if (( ${#WARNS[@]} > 0 )); then
    echo "  Review warnings above before starting a long session."
  fi
elif (( ${#FAILS[@]} <= 2 )); then
  echo -e "  \033[33m⚠  Streaming may work with workarounds.  Address FAILs first.\033[0m"
else
  echo -e "  \033[31m✗  This machine is NOT suitable for game streaming.\033[0m"
  echo "  Destroy this instance and pick one with an RTX GPU and ≥525 driver."
fi

echo
echo "  Full log: ${LOG}"
echo "════════════════════════════════════════════════════════"
