#!/bin/bash
# ═══════════════════════════════════════════════════════════════════
# VS NVR public installer (non-destructive)
# ═══════════════════════════════════════════════════════════════════
# For a Linux machine; when Docker is missing it offers to install it (Docker's own
# script, https://get.docker.com). On an interactive terminal it also
# offers to mount an EXISTING recording filesystem you select, to combine two or
# more BLANK drives (no partition table, no signature) into one recording array,
# to reserve space for recordings in a file on the system disk, or to leave the
# drive for later. It never formats a drive that carries anything, partitions a
# disk, rewrites network config, touches SSH, enables/resets a firewall, or
# creates users. Run non-interactively (piped, no terminal) it makes no such
# offer: it uses a drive already mounted (--recording-mount), or the blank drives
# named (--create-array, or the USB stick's --format-drive). With no recording
# drive it finishes anyway, and the owner chooses one in the web app.
#
# It runs as root (writes /etc/systemd/system and /etc/fstab, talks to Docker).
# What it can change: the /opt/vs-nvr stack directory, the vs-nvr systemd unit, and
# up to two installer-owned /etc/fstab lines — the recording-parent rshared bind,
# and (only when you pick a drive or reserved space) a mount line for
# /mnt/recordings; reserved space adds its file, /var/lib/vs-nvr/recordings.img.
# An array it builds, or an install with no drive on an apt host, adds the mdadm
# package; an array it builds or adopts adds an /etc/mdadm/mdadm.conf line
# (unless one is there), an initramfs update and the vs-nvr-array unit. The
# drives it formats are set up by the RAID helper, which records what it adds
# in the same manifest.
# If you agree at its prompt, it also keeps a local-time hardware clock in UTC;
# uninstall leaves that in place, as it leaves Docker when the installer installed
# it. Every other host change is recorded verbatim in
# /opt/vs-nvr/install-manifest so uninstall.sh can reverse EXACTLY what was added
# and nothing a user owns; it also
# drops uninstall.sh + factory-reset.sh there (sudo /opt/vs-nvr/uninstall.sh).
#
# Usage (public one-liner):
#   curl -fsSL <install-url> | sudo bash                       # interactive: pick the drive
#   curl -fsSL <install-url> | sudo bash -s -- --recording-mount /mnt/recordings
# or, downloaded and inspected first (the safer form):
#   curl -fsSL <install-url> -o install.sh && sudo bash install.sh [options]
#
# Options: see usage() below, or run with --help.
# ═══════════════════════════════════════════════════════════════════

# One brace group: bash parses it whole before running any of it, so a download
# cut off mid-pipe is a syntax error instead of a partially executed installer.
# Piped, it is not a file on disk, so every stack file comes from the image.
{
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; GRAY='\033[0;90m'; BOLD='\033[1m'; NC='\033[0m'

# On a terminal (FANCY=1) each step is one live status line, the commands' own
# output goes to $LOG_FILE, and its last lines are shown if the install fails.
# Anything else (a pipe, the Windows installer, setup-nvr.sh) gets the plain
# output, whose "== step ==" and "[!] " lines install.ps1 parses.
FANCY=0
LOG_FILE=/var/log/vs-nvr-install.log
STATUS_PID=""; STEP_LABEL=""; STEP_DETAIL=""; STEP_START=0; DL_IF=""; DL_RX=""; DL_TOTAL=""; FAIL_SHOWN=""

say() { # a line for the person installing; in a fancy run it goes above the status line
  if [ "$FANCY" = 1 ]; then
    printf '\r\033[K%b\n' "$1" >&3
    printf '%b\n' "$1" >> "$LOG_FILE"
  else
    echo -e "$1"
  fi
}
log()  { say "${GREEN}[✓]${NC} $1"; }
warn() { say "${YELLOW}[!]${NC} $1"; }
err()  { say "${RED}[✗]${NC} $1" >&2; }
step() {
  if [ "$FANCY" = 1 ]; then
    printf '\n== %s ==\n' "$1"
    STEP_LABEL="$1"; STEP_DETAIL=""; STEP_START=$SECONDS; DL_RX=""; DL_TOTAL=""
    case "$1" in Downloading*) DL_RX="$(rx_bytes)" ;; esac
    status_start
  else
    echo -e "\n${CYAN}== $1 ==${NC}"
  fi
}
abort() {
  if [ "$FANCY" = 1 ] && [ "$BASHPID" = "$$" ]; then status_stop; show_log_tail; fi
  err "$1"; exit 1
}

rx_bytes() { cat "/sys/class/net/${DL_IF:-lo}/statistics/rx_bytes" 2>/dev/null || echo 0; }
# download_size REF — gives the status line a total for this download: the size of
# REF's layers for this machine, from its registry manifest, as install.ps1 reads
# it. Without one the line shows the MB received.
download_size() {
  [ "$FANCY" = 1 ] || return 0
  local arch
  case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) return 0 ;; esac
  DL_TOTAL="$(timeout 15 docker manifest inspect -v "$1" 2>/dev/null | awk -v want="$arch" '
    /"architecture":/ { a = $2; gsub(/[",]/, "", a); arch = a }
    /"layers": \[/ { inl = 1; sum = 0; next }
    inl && /^[[:space:]]*]/ { inl = 0; if (!found && (arch == want || arch == "")) { total = sum; found = 1 }; arch = ""; next }
    inl && /"size":/ { n = $2; gsub(/,/, "", n); sum += n }
    END { if (found && total > 0) printf "%.0f\n", total }' || true)"
  case "$DL_TOTAL" in *[!0-9]*) DL_TOTAL="" ;; esac
  status_start
}
# The live status line, redrawn on the terminal until status_stop kills it.
status_loop() {
  set +e
  local cols frame=0 pos i bar text t got pct unpacking
  cols="$(stty size < /dev/tty 2>/dev/null)"; cols="${cols#* }"
  case "$cols" in ''|*[!0-9]*) cols=80 ;; esac
  [ "$cols" -ge 40 ] || cols=80
  printf '\033[?25l' >&3
  while kill -0 $$ 2>/dev/null; do
    got=0; pct=-1; unpacking=0
    if [ -n "$DL_RX" ] && [ -z "$STEP_DETAIL" ]; then
      got=$(($(rx_bytes) - DL_RX)); [ "$got" -ge 0 ] || got=0
      # Once it has all arrived, Docker still unpacks the layers, with no progress to show.
      if [ -n "$DL_TOTAL" ] && [ "$got" -ge "$DL_TOTAL" ]; then
        unpacking=1
      elif [ -n "$DL_TOTAL" ]; then
        pct=$((got * 100 / DL_TOTAL))
      fi
    fi
    # Filled to the share done when it is known, else a block sweeping back and forth.
    pos=$((frame % 32)); [ "$pos" -le 16 ] || pos=$((32 - pos))
    bar=""
    for ((i = 0; i < 20; i++)); do
      if [ "$pct" -ge 0 ]; then
        if [ "$i" -lt $((pct / 5)) ]; then bar+="█"; else bar+="░"; fi
      elif [ "$i" -ge "$pos" ] && [ "$i" -lt $((pos + 4)) ]; then bar+="█"; else bar+="░"; fi
    done
    text=""
    [ "$pct" -lt 0 ] || printf -v text ' %3d%% ' "$pct"
    printf -v t ' %d:%02d  %s' $(((SECONDS - STEP_START) / 60)) $(((SECONDS - STEP_START) % 60)) "$STEP_LABEL"
    text+="$t"
    if [ -n "$STEP_DETAIL" ]; then
      text+=": $STEP_DETAIL"
    elif [ "$unpacking" = 1 ]; then
      text+=": unpacking"
    elif [ "$pct" -ge 0 ]; then
      text+=": $((got / 1000000)) of $((DL_TOTAL / 1000000)) MB"
    elif [ "$got" -ge 1000000 ]; then
      text+=": about $((got / 1000000)) MB received"
    fi
    printf '\r\033[36m%s\033[0m%s\033[K' "$bar" "${text:0:$((cols - 21))}" >&3
    frame=$((frame + 1))
    sleep 0.2
  done
}
status_start() {
  status_stop
  [ "$FANCY" = 1 ] && [ -n "$STEP_LABEL" ] || return 0
  status_loop &
  STATUS_PID=$!
}
# Also before every prompt, which the status line would overwrite.
status_stop() {
  [ -n "$STATUS_PID" ] || return 0
  kill "$STATUS_PID" 2>/dev/null || true
  wait "$STATUS_PID" 2>/dev/null || true
  STATUS_PID=""
  printf '\r\033[K\033[?25h' >&3
}
status_note() { STEP_DETAIL="$1"; [ -z "$STATUS_PID" ] || status_start; }
show_log_tail() {
  FAIL_SHOWN=1
  grep -v '^[[:space:]]*$' "$LOG_FILE" 2>/dev/null | tail -n 15 | while IFS= read -r l; do printf "${GRAY}  %s${NC}\n" "$l" >&3; done
}
# EXIT: stop the status line and, after a failure, show what led to it.
ui_finish() {
  [ "$FANCY" = 1 ] || return 0
  status_stop
  [ "$1" != 0 ] || return 0
  if [ "$1" = 130 ]; then
    err "Cancelled."
  elif [ -z "$FAIL_SHOWN" ]; then
    show_log_tail
    err "The install stopped (exit $1)."
  fi
  printf 'Full output: %s\n' "$LOG_FILE" >&3
}
trap 'ui_finish $?' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Fixed on purpose: the vs-nvr.service unit references /opt/vs-nvr verbatim, and
# the Compose project identity (and therefore the data volume name) derives from
# this directory's basename. A configurable path would fork both.
INSTALL_DIR="/opt/vs-nvr"
RECORDING_MOUNT_DEFAULT="/mnt/recordings"
# /etc/fstab options for the recording mount. x-vsnvr.owned=1 is an inert ownership
# marker — a userspace "x-" comment option, ignored by mount(8) and the kernel and
# passed through by systemd's fstab generator — so a later install or uninstall can
# positively identify a mount THIS installer created and safely reverse it.
VSNVR_FSTAB_OWN_MARK="x-vsnvr.owned=1"
VSNVR_FSTAB_OPTS="defaults,nofail,x-systemd.device-timeout=10s,${VSNVR_FSTAB_OWN_MARK}"
# A box with no spare drive records to space reserved on the system disk: an ext4
# filesystem in this preallocated file, loop-mounted at the recording mount.
RESERVE_IMAGE=/var/lib/vs-nvr/recordings.img
RESERVE_MIN_GB=40
UPDATE_URL_DEFAULT="https://raw.githubusercontent.com/Virtual-Shield-Systems/vsnvr-updates/main/manifest.json"

# The image we pull and extract everything from. Defaults to the public :latest
# tag; override with --image (or VS_NVR_IMAGE=) to pin an immutable digest, which
# is the recommended trust anchor for a signed public release. Whatever we pull is
# retagged to COMPOSE_IMAGE_REF below, so the extracted compose/unit/attester and
# the running container all come from ONE image.
VS_NVR_IMAGE="${VS_NVR_IMAGE:-ghcr.io/virtual-shield-systems/vs-nvr@sha256:291fbc932009be267b3245d5fcf1a25511d68400ffe21299edb19a250186bcbf}"
# The reference the bundled docker-compose.yml names; the pulled image is retagged
# to this so `docker compose` uses exactly the image we extracted from (rather than
# a second `docker compose pull` that could fetch a newer :latest).
COMPOSE_IMAGE_REF="ghcr.io/virtual-shield-systems/vs-nvr:latest"

# The AI-detection sidecar image (amd64-only). Same pull+verify+retag treatment as
# the main image so the whole bundle is pinned coherently. When pinning digests, pin
# this one from the same release as VS_NVR_IMAGE; nothing checks the pairing.
VS_NVR_AIDETECT_IMAGE="${VS_NVR_AIDETECT_IMAGE:-ghcr.io/virtual-shield-systems/vs-nvr-aidetect@sha256:05750ec5e9d8f4cfb4ca0d502ad2ad1e4a6a8a3ecf5561357840f319f64e8b7a}"
COMPOSE_AIDETECT_IMAGE_REF="ghcr.io/virtual-shield-systems/vs-nvr-aidetect:latest"

# The media-plane sidecar image — the WAN-facing WebRTC data-channel peer that
# carries remote playback (docs/media-plane.md). Same pull+verify+retag
# treatment, and like the others a signed release bakes the paired digest here.
VS_NVR_MEDIADC_IMAGE="${VS_NVR_MEDIADC_IMAGE:-ghcr.io/virtual-shield-systems/vs-nvr-mediadc@sha256:21f536550e5f022f5437dc0bede5040d011b33da85cd5696b1fcae13362188e7}"
COMPOSE_MEDIADC_IMAGE_REF="ghcr.io/virtual-shield-systems/vs-nvr-mediadc:latest"
# Fixed in docker-compose.yml: the sidecar advertises this port as its ICE host
# candidate, so host and container sides must match. Reported in the closing notes.
MEDIA_DC_PORT=8556

# Every image must carry a keyless cosign signature from the release workflow on a
# vX.Y.Z tag (release.yml signs them before publishing a release); any failure
# aborts. cosign runs from a digest-pinned container, so the host needs only
# Docker. --no-verify is an explicit dev bypass.
COSIGN_IMAGE="ghcr.io/sigstore/cosign/cosign:v3.1.3@sha256:9e5c2f2edc34351160407ca3416c61855bdf9403c3c5936e0f0be7fc261611b8"
COSIGN_IDENTITY_REGEXP='^https://github\.com/Virtual-Shield-Systems/vs-nvr/\.github/workflows/release\.yml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$'
COSIGN_OIDC_ISSUER="https://token.actions.githubusercontent.com"
NO_VERIFY=0
NO_AIDETECT=0            # --no-aidetect: install without the AI-detection sidecar
INSTALL_DOCKER=0         # --install-docker: install Docker Engine without asking when it is missing

RECORDING_MOUNT=""       # set only if --recording-mount was passed
CREATE_ARRAY=""          # --create-array DISK,DISK[,...]: build the recording array from these blank drives
RAID_LEVEL=""            # --raid-level 5|6: the array's level with 4+ drives (empty = by count)
FORMAT_DRIVE=""          # --format-drive DISK: the USB stick's single drive, formatted XFS by the RAID helper
UPDATE_URL_ARG=""        # set only if --update-url was passed
MAX_STORAGE_GB=0         # 0 = size the cap from the recording drive
RETENTION_DAYS=30

usage() {
  cat <<USAGE
VS NVR public installer

Requires: Linux, root (sudo), and Docker Engine + Compose plugin (offered when
missing). On an interactive terminal the installer offers to mount an existing
formatted filesystem you pick (at $RECORDING_MOUNT_DEFAULT), to combine two or more
blank drives into one recording array, to reserve space for recordings on the
system disk when it has no spare drive, or to leave the drive for later. Run
non-interactively, it uses a drive ALREADY mounted at $RECORDING_MOUNT_DEFAULT (or
--recording-mount), or --create-array. With no recording drive it installs anyway
and records nothing until the owner chooses a drive in the web app.

Usage: sudo bash install.sh [options]
  --recording-mount PATH   Use this ALREADY-mounted recording directory (default:
                           $RECORDING_MOUNT_DEFAULT); disables the interactive
                           drive picker. Its basename must be exactly "recordings".
  --create-array DISK,DISK[,DISK...]
                           Build the recording array from these BLANK whole disks
                           (2 = RAID 1, 3 = RAID 5, 4+ = RAID 6 unless --raid-level),
                           format it XFS and mount it at $RECORDING_MOUNT_DEFAULT,
                           without asking. A disk with a partition table or any
                           signature is refused.
  --raid-level 5|6         With --create-array and 4 or more drives: RAID 6 (the
                           default, any 2 drives can fail) or RAID 5 (one more
                           drive of space, any 1 can fail, and a second failure
                           during the rebuild loses the array).
  --format-drive DISK      Format this one BLANK whole disk XFS and mount it at
                           $RECORDING_MOUNT_DEFAULT, without asking. For the USB stick's
                           setup. A USB disk, or one with a partition table or any
                           signature, is refused.
  --no-aidetect            Install without the AI-detection sidecar (fresh install
                           only). Default: on (amd64 hosts only; auto-skipped
                           elsewhere). The engine is idle until a camera enables it.
  --aidetect-image REF     AI-detection sidecar image (default: the public :latest
                           tag). Pin a digest for a signed release.
  --update-url URL         Auto-update manifest URL (default: the VS NVR manifest).
  --max-storage-gb N       Recording storage cap, fresh install only (default: sized
                           from the recording drive).
  --retention-days N       Recording retention, fresh install only (default: $RETENTION_DAYS).
  --image REF              Image to pull + extract the stack from (default: the
                           public :latest tag). Pin a digest for a signed release.
  --install-docker         Install Docker Engine without asking when it is missing,
                           with Docker's install script (https://get.docker.com).
  --no-verify             Skip signature verification (explicit dev bypass).
  -h, --help               Show this help.

Never formats a drive that carries anything, partitions a disk, rewrites network
config, touches SSH, enables a firewall, or creates users. It mounts an existing
filesystem you select, or formats only blank drives you choose to combine into an
array or name with --format-drive (wiping a used drive is yours to do by hand). Reserved space is a file it
creates and formats ($RESERVE_IMAGE).
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --recording-mount) RECORDING_MOUNT="$2"; shift 2 ;;
    --create-array)    CREATE_ARRAY="$2"; shift 2 ;;
    --raid-level)      RAID_LEVEL="$2"; shift 2 ;;
    --format-drive)    FORMAT_DRIVE="$2"; shift 2 ;;
    --no-aidetect)     NO_AIDETECT=1; shift ;;
    --install-docker)  INSTALL_DOCKER=1; shift ;;
    --aidetect-image)  VS_NVR_AIDETECT_IMAGE="$2"; shift 2 ;;
    --update-url)      UPDATE_URL_ARG="$2"; shift 2 ;;
    --max-storage-gb)  MAX_STORAGE_GB="$2"; shift 2 ;;
    --retention-days)  RETENTION_DAYS="$2"; shift 2 ;;
    --image)           VS_NVR_IMAGE="$2"; shift 2 ;;
    --no-verify)       NO_VERIFY=1; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) err "Unknown option: $1"; echo; usage; exit 1 ;;
  esac
done

# Validate option values before they reach config.json / .env.
case "$MAX_STORAGE_GB" in ''|*[!0-9]*) abort "--max-storage-gb must be a non-negative integer (got: $MAX_STORAGE_GB)" ;; esac
case "$RETENTION_DAYS" in ''|*[!0-9]*) abort "--retention-days must be a positive integer (got: $RETENTION_DAYS)" ;; esac
[ -z "$CREATE_ARRAY" ] || [ -z "$RECORDING_MOUNT" ] || abort "--create-array and --recording-mount can't be combined: the array is mounted at $RECORDING_MOUNT_DEFAULT."
case "$RAID_LEVEL" in ''|5|6) ;; *) abort "--raid-level must be 5 or 6 (got: $RAID_LEVEL)" ;; esac
[ -z "$RAID_LEVEL" ] || [ -n "$CREATE_ARRAY" ] || abort "--raid-level is used with --create-array."
[ -z "$FORMAT_DRIVE" ] || [ -z "$CREATE_ARRAY$RECORDING_MOUNT" ] || abort "--format-drive can't be combined with --create-array or --recording-mount."
case "$FORMAT_DRIVE" in *,*) abort "--format-drive takes one drive (got: $FORMAT_DRIVE)." ;; esac
if [ -n "$UPDATE_URL_ARG" ]; then
  case "$UPDATE_URL_ARG" in *[[:space:]]*) abort "--update-url must not contain whitespace (got: $UPDATE_URL_ARG)" ;; esac
fi

# primary_ip — this box's address on its default route, empty when there is none.
primary_ip() { ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[0-9.]+' | head -1 || true; }

if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] && [ "$(id -u)" -eq 0 ]; then
  FANCY=1
  (umask 077; : > "$LOG_FILE")
  exec 3>&1 >> "$LOG_FILE" 2>&1
  DL_IF="$(ip route get 1.1.1.1 2>/dev/null | grep -oP ' dev \K\S+' | head -1 || true)"
fi
say ""
say "  VS NVR installer"
say "${CYAN}  ──────────────────────────────────────────────${NC}"
say "  Sets up the VS NVR recorder. About 10 minutes, most of it downloading."

# ── Interactivity: prompt from the controlling terminal, not stdin ──
# Under `curl … | sudo bash` the script itself is on stdin, so prompts must read
# from /dev/tty. When there is no terminal (piped/CI), TTY_OK=0 and the installer
# never prompts — it falls back to flags/defaults.
TTY_OK=0
if [ -r /dev/tty ] && { : < /dev/tty; } 2>/dev/null; then TTY_OK=1; fi

tty_say()   { status_stop; printf '%b\n' "$1" > /dev/tty; }
ask_yesno() { # ask_yesno PROMPT — reads y/N from the terminal; 0 = yes
  local ans=""
  status_stop
  printf '%b' "$1" > /dev/tty
  read -r ans < /dev/tty || return 1
  case "$ans" in [yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}
# ask_title QUESTION [NOTE] — the heading of a numbered question.
ask_title() {
  tty_say ""
  tty_say "  ${BOLD}$1${NC}"
  [ -z "${2:-}" ] || tty_say "  ${GRAY}$2${NC}"
  tty_say ""
}
# ask_option N TEXT [DETAIL] — one numbered answer, with DETAIL dimmed beneath it.
ask_option() {
  tty_say "$(printf '  %b%2d)%b %s' "$CYAN" "$1" "$NC" "$2")"
  [ -z "${3:-}" ] || tty_say "      ${GRAY}$3${NC}"
}
# confirm_typed_yes — the install goes on only when the answer is exactly "yes".
confirm_typed_yes() {
  local yn
  tty_say ""
  printf '%b' "  Type 'yes' to confirm: " > /dev/tty
  read -r yn < /dev/tty || abort "Not confirmed — cancelled."
  [ "$yn" = "yes" ] || abort "Not confirmed — cancelled."
}
# ask_number MAX DEFAULT PROMPT — sets CHOICE to a number from 1 to MAX, asking
# again on anything else. Enter gives DEFAULT, or cancels the install without one.
ask_number() {
  local ans
  tty_say ""
  while :; do
    printf '%b' "  $3 " > /dev/tty
    read -r ans < /dev/tty || abort "No selection — cancelled."
    ans="${ans:-$2}"
    [ -n "$ans" ] || abort "No selection — cancelled."
    case "$ans" in
      *[!0-9]*) ;;
      *) if [ "$((10#$ans))" -ge 1 ] && [ "$((10#$ans))" -le "$1" ]; then CHOICE=$((10#$ans)); return 0; fi ;;
    esac
    tty_say "  ${YELLOW}Enter a number from 1 to $1.${NC}"
  done
}

# may_install_docker — whether Docker Engine may be installed: asks (default yes)
# unless --install-docker was passed, and is false when it may not ask.
may_install_docker() {
  [ "$INSTALL_DOCKER" != 1 ] || return 0
  [ "$TTY_OK" = 1 ] || return 1
  local ans=""
  status_stop
  printf '%b' "Docker Engine isn't installed. Install it from Docker's official packages? [Y/n] " > /dev/tty
  read -r ans < /dev/tty || return 1
  case "$ans" in ''|[yY]|[yY][eE][sS]) return 0 ;; *) return 1 ;; esac
}

# install_docker installs Docker Engine with Docker's own install script, which adds
# Docker's package repository: distro packages are often older than Engine 27 or lack
# the Compose plugin. Its output goes to $LOG_FILE.
install_docker() {
  command -v curl >/dev/null 2>&1 || abort "curl not found — it is required to download Docker's install script. Install curl, then re-run."
  step "Installing Docker Engine"
  local script
  script="$(mktemp)"
  curl -fsSL https://get.docker.com -o "$script" || { rm -f "$script"; abort "Could not download Docker's install script from https://get.docker.com."; }
  if ! (umask 077; sh "$script" >> "$LOG_FILE" 2>&1); then
    rm -f "$script"
    [ "$FANCY" = 1 ] || tail -n 15 "$LOG_FILE"
    abort "Docker's install script failed (full output: $LOG_FILE). Install Docker yourself: https://docs.docker.com/engine/install/"
  fi
  rm -f "$script"
  # docker_ready reports a Docker that installed but did not start.
  if command -v systemctl >/dev/null 2>&1; then systemctl enable --now docker >/dev/null 2>&1 || true; fi
  log "Docker Engine installed"
}

docker_ready() {
  docker compose version >/dev/null 2>&1 || abort "The Docker Compose plugin is not installed. Install the 'docker-compose-plugin' package, then re-run."
  docker info >/dev/null 2>&1 || abort "Cannot reach the Docker daemon. Is it running (systemctl start docker)?"
  # 27 is the first Engine that assigns the media sidecar's IPv6 network a subnet itself.
  DOCKER_VERSION="$(docker version --format '{{.Server.Version}}' 2>/dev/null)"
  [ "${DOCKER_VERSION%%.*}" -ge 27 ] 2>/dev/null || abort "Docker Engine 27 or newer is required (found ${DOCKER_VERSION:-unknown}). Upgrade it: https://docs.docker.com/engine/install/"
}

# ── Preflight: check; Docker is the one prerequisite it offers to install ──
step "Checking prerequisites"
[ "$(uname -s)" = "Linux" ] || abort "VS NVR runs on Linux only (this is $(uname -s))."
[ "$(id -u)" -eq 0 ] || abort "Run as root: sudo bash install.sh"
command -v realpath >/dev/null 2>&1 || abort "realpath not found (install coreutils) — it is required to canonicalize the recording path."
# A missing Docker is installed once the checks of where to record have passed.
# Picking a drive needs the RAID helper from the VS NVR image, so that question
# comes after its download, and the sidecars' downloads come after it.
DOCKER_MISSING=0
if command -v docker >/dev/null 2>&1; then
  docker_ready
  log "Linux, Docker, and Compose present"
else
  may_install_docker || abort "Docker Engine not found. Install it first (https://docs.docker.com/engine/install/), or re-run with --install-docker."
  DOCKER_MISSING=1
  log "Linux present. Docker Engine will be installed after checking where to record"
fi

RERUN=false
[ -f "$INSTALL_DIR/.env" ] && RERUN=true

# Sidecar enablement is persisted in .env (COMPOSE_PROFILES); a re-run preserves it.
if [ "$RERUN" = true ] && [ "$NO_AIDETECT" = 1 ]; then
  abort "This box is already installed; --no-aidetect cannot toggle the sidecar on a re-run. Remove the COMPOSE_PROFILES line from $INSTALL_DIR/.env and 'systemctl restart vs-nvr' to disable it."
fi

# has_intel_gpu — the host has an Intel GPU render node, the only kind hardware
# acceleration can use (the image ships Intel's VAAPI drivers; detection runs
# on OpenVINO). A host with only other GPUs installs as if it had none.
has_intel_gpu() {
  local n
  for n in /dev/dri/renderD*; do
    [ -c "$n" ] && [ "$(cat "/sys/class/drm/${n##*/}/device/vendor" 2>/dev/null)" = 0x8086 ] && return 0
  done
  return 1
}

# reserve_max_gb [HEADROOM] — the most a new reservation may take: the system
# disk's free space less 10% of the disk (at least 20 GB) and HEADROOM GB
# (default 10) for VS NVR's images and database. Checked again right before
# allocating with no headroom, as the images are on the disk by then.
reserve_max_gb() {
  local size avail margin headroom="${1:-10}"
  read -r size avail < <(df -P -B1M /var/lib | awk 'NR == 2 {print $2, $4}')
  size=$((size / 1024)); avail=$((avail / 1024))
  margin=$((size / 10)); [ "$margin" -ge 20 ] || margin=20
  echo $((avail - margin - headroom))
}
# kept_image_ok — a reservation an earlier uninstall kept: a plain ext4 file with
# VS NVR's label that nothing has attached.
kept_image_ok() {
  [ -f "$RESERVE_IMAGE" ] && [ ! -L "$RESERVE_IMAGE" ] &&
    [ "$(blkid -o value -s TYPE "$RESERVE_IMAGE" 2>/dev/null)" = ext4 ] &&
    [ "$(blkid -o value -s LABEL "$RESERVE_IMAGE" 2>/dev/null)" = vs-nvr-rec ] &&
    [ -z "$(losetup -j "$RESERVE_IMAGE" 2>/dev/null)" ]
}

# ── Drives the installer formats (docs/raid.md, docs/drive-setup.md) ──
# Two or more blank drives become one md array with XFS on it, and the USB
# stick's single blank drive (--format-drive) one XFS filesystem, mounted at the
# recording path. Which drives qualify, mdadm, mkfs.xfs, the host config and
# their manifest records are the RAID helper's setup steps (raid-helper.sh, run
# from the image this script pulled and verified, as the app runs them); this
# script keeps its own install bookkeeping. Nothing here erases a signature.
ARRAY_FSTAB_OPTS="defaults,nofail,x-systemd.device-timeout=60s,${VSNVR_FSTAB_OWN_MARK}"
MDADM_CONF=/etc/mdadm/mdadm.conf
ARRAY_UNIT=vs-nvr-array.service
ARRAY_UNIT_PATH="/etc/systemd/system/$ARRAY_UNIT"
ARRAY_WIPE_DOCS="https://vsnvr.com/docs/storage/reusing/#raid-wipe-drive"

# raid_helper MODE ARG... — the helper launch (docs/raid.md, Launch) from the
# verified image. Status 0 with its result in HELPER_*, 1 when it refused
# (HELPER_CODE, HELPER_MSG) or gave no usable result (HELPER_CODE empty). The
# helper takes the maintenance lock itself (docs/raid.md, The lock).
HELPER_DIR=""
HELPER_OUT=""; HELPER_OK=""; HELPER_CODE=""; HELPER_MSG=""; HELPER_ACTION=""; HELPER_DEVICE=""
HELPER_LEVEL=""; HELPER_USABLE=""; HELPER_SMALLEST=""; HELPER_WARNINGS=""
raid_helper() {
  local project="$INSTALL_DIR" fields propagation=rprivate leftover state created
  HELPER_OK="" HELPER_CODE="" HELPER_MSG="" HELPER_ACTION="" HELPER_DEVICE="" HELPER_LEVEL="" HELPER_USABLE="" HELPER_SMALLEST="" HELPER_WARNINGS=""
  if [ ! -d "$INSTALL_DIR" ]; then
    # A box with no install yet has nothing to serialise with: a read-only scan
    # leaves no trace on it.
    [ -n "$HELPER_DIR" ] || HELPER_DIR="$(mktemp -d)"
    project="$HELPER_DIR"
  fi
  mkdir -p "$RECORDING_PATH"
  # Docker's rslave needs a shared parent, which the rshared step below makes
  # only after the drive is chosen; the setup steps that mount run after it.
  if findmnt -no PROPAGATION --target "$RECORDING_PATH" 2>/dev/null | grep -q shared; then propagation=rslave; fi
  # A helper that exited without being removed (say the daemon restarted under
  # it), or was created and never started more than 10 minutes ago (the CLI
  # killed between the two), holds the name. Cleared as the app's launcher
  # does: by its ID, plain rm, so a running one is never touched.
  read -r leftover state created <<< "$(docker inspect -f '{{.Id}} {{.State.Status}} {{.Created}}' vs-nvr-raid-helper 2>/dev/null || true)"
  case "$state" in
    exited|dead) docker rm "$leftover" >/dev/null 2>&1 || true ;;
    created) [ "$(date -d "$created" +%s 2>/dev/null || echo "$EPOCHSECONDS")" -ge $((EPOCHSECONDS - 600)) ] ||
      docker rm "$leftover" >/dev/null 2>&1 || true ;;
  esac
  HELPER_OUT="$(docker run --rm --name vs-nvr-raid-helper --sig-proxy=false \
    --privileged --pid=host --uts=host --network none \
    -v /dev:/dev -v /run/udev:/run/udev:ro -v "$project:$project" \
    --mount "type=bind,source=$RECORDING_PATH,target=$RECORDING_PATH,bind-propagation=$propagation" \
    -e "VSNVR_PROJECT_DIR=$project" -e "VSNVR_RECORDING_DIR=$MOUNT_PATH" \
    --entrypoint /bin/bash "$IMAGE_ID" /app/raid-helper.sh "$@" < /dev/null 2>> "$LOG_FILE")" || true
  HELPER_OUT="${HELPER_OUT##*$'\n'}"
  fields="$(helper_jq --arg mode "$1" 'select(.mode == $mode) | [.ok, .error.code, .error.message, .action, .device,
    .level, .usable_bytes, .smallest_bytes, (.warnings // [] | join(" "))] | map(. // "" | tostring | gsub("[\u001f\n]"; " ")) | join("\u001f")')" || fields=""
  if [ -z "$fields" ]; then
    [ "$FANCY" = 1 ] || tail -n 15 "$LOG_FILE" >&2
    HELPER_MSG="The RAID helper gave no result for '$1' (full output: $LOG_FILE)."
    return 1
  fi
  IFS=$'\x1f' read -r HELPER_OK HELPER_CODE HELPER_MSG HELPER_ACTION HELPER_DEVICE HELPER_LEVEL HELPER_USABLE HELPER_SMALLEST HELPER_WARNINGS <<< "$fields"
  [ "$HELPER_OK" = true ]
}
# helper_jq [JQ ARGS...] FILTER — FILTER over HELPER_OUT, with the image's jq
# (the host may have none).
helper_jq() {
  printf '%s\n' "$HELPER_OUT" | docker run --rm -i --network none --entrypoint jq "$IMAGE_ID" -r "$@"
}

# Every whole disk the helper's scan lists, its identity and why it can't join an
# array (empty when it can), and the bound array's members. Filled by
# scan_disks; the indexes line up. scan_disks soft returns 1 with the reason in
# HELPER_MSG instead of stopping.
DISK_NAMES=(); DISK_SERIALS=(); DISK_WWNS=(); DISK_SIZES=(); DISK_MODELS=(); DISK_REASONS=(); DISK_SIGS=()
scan_disks() {
  local name serial wwn size model reasons sigs rows
  if raid_helper scan && rows="$(helper_jq '(.drives[] | [.device, .serial, .wwn, .size_bytes, .model,
      (if .spare then "spare" else .reasons | join(" ") end), (.signatures | join(" "))]),
    (.bound.members[]? | [.device, .serial, .wwn, .size_bytes, "", "in_use", ""])
    | map(tostring | gsub("[\u001f\n]"; " ")) | join("\u001f")')"; then
    :
  else
    [ -n "$HELPER_MSG" ] || HELPER_MSG="The RAID helper's drive list couldn't be read (full output: $LOG_FILE)."
    [ "${1:-}" = soft ] && return 1
    abort "Could not list the drives: $HELPER_MSG"
  fi
  DISK_NAMES=(); DISK_SERIALS=(); DISK_WWNS=(); DISK_SIZES=(); DISK_MODELS=(); DISK_REASONS=(); DISK_SIGS=()
  while IFS=$'\x1f' read -r name serial wwn size model reasons sigs; do
    [ -n "$name" ] || continue
    DISK_NAMES+=("$name"); DISK_SERIALS+=("$serial"); DISK_WWNS+=("$wwn"); DISK_SIZES+=("$size")
    DISK_MODELS+=("$model"); DISK_REASONS+=("$reasons"); DISK_SIGS+=("$sigs")
  done <<< "$rows"
}

disk_index() { local i; for i in "${!DISK_NAMES[@]}"; do [ "${DISK_NAMES[$i]}" = "$1" ] && { echo "$i"; return 0; }; done; return 1; }
disk_id() { printf '%s,%s,%s' "${DISK_SERIALS[$1]}" "${DISK_WWNS[$1]}" "${DISK_SIZES[$1]}"; }
# disk_by_id SERIAL,WWN,SIZE — the index of the one listed disk with exactly that identity.
disk_by_id() {
  local i found=""
  for i in "${!DISK_NAMES[@]}"; do
    [ -n "${DISK_SERIALS[$i]}" ] && [ "$(disk_id "$i")" = "$1" ] || continue
    [ -z "$found" ] || return 1
    found="$i"
  done
  [ -n "$found" ] && echo "$found"
}

reason_text() {
  case "$1" in
    usb) echo "is a USB drive" ;;
    removable) echo "is a removable drive" ;;
    read_only) echo "is read-only" ;;
    in_use) echo "is in use (mounted, swap, or part of an array, LVM or encryption)" ;;
    partitioned) echo "has a partition table" ;;
    signature) echo "isn't blank (it carries ${2:-a signature}). Wipe it by hand first ($ARRAY_WIPE_DOCS)" ;;
    probe_failed) echo "couldn't be read (a probe of it failed), so it can't be shown to be blank" ;;
    too_small) echo "is smaller than 4 GiB" ;;
    no_serial) echo "reports no usable serial number" ;;
    ambiguous_identity) echo "shares its serial number or WWN with another attached drive" ;;
    spare) echo "is a spare of the recording array" ;;
    *) echo "$1" ;;
  esac
}

human_size() { awk -v b="$1" 'BEGIN { if (b >= 1e12) printf "%.1f TB", b / 1e12; else printf "%.1f GB", b / 1e9 }'; }

# drive_arg NAME — the --create-array or --format-drive argument naming disk
# NAME, else /dev/NAME.
drive_arg() {
  local d a="/dev/$1" i
  i="$(disk_index "$1")" || { echo "$a"; return 0; }
  for d in "${DRIVE_ARGS[@]}"; do [ "${d##*=}" != "$i" ] || a="${d%=*}"; done
  echo "$a"
}

# setup_refused — the helper refused a setup step: a drive it won't take is the
# refusal (--create-array, --format-drive) or a stop naming each drive and its
# first reason; anything else stops with the helper's own message.
setup_refused() {
  local name code sigs lines=()
  if [ "$HELPER_CODE" = drive_ineligible ]; then
    while IFS=$'\x1f' read -r name code sigs; do
      lines+=("$(drive_arg "$name"): $code: $(reason_text "$code" "$sigs")")
    done < <(helper_jq '.error.drives[]? | [.device, .reasons[0], (.signatures | join(" "))] | join("\u001f")')
    if [ "${#lines[@]}" -gt 0 ]; then
      [ -n "$CREATE_ARRAY$FORMAT_DRIVE" ] && array_refuse "${lines[@]}"
      abort "Can't build the recording array:$(printf '\n  %s' "${lines[@]}")"
    fi
  fi
  case "$HELPER_CODE" in
    # The helper's message offers the app's Start over, which a fresh install
    # doesn't have yet; wiped by hand, a re-run builds it again with the plan.
    create_interrupted)
      abort "The recording array was interrupted while being created. Wipe its drives by hand ($ARRAY_WIPE_DOCS), then re-run." ;;
    mdadm_failed|mkfs_failed|config_failed|prereq_failed)
      [ "$FANCY" = 1 ] || tail -n 15 "$LOG_FILE" >&2
      abort "$HELPER_MSG (full output: $LOG_FILE)" ;;
  esac
  abort "$HELPER_MSG"
}

# setup_preflight ACTION --drive ID... — the helper's read-only check of these
# drives, at RAID_LEVEL (empty = by count) for an array, and of this host
# (docs/drive-setup.md, Helper steps). Status 1 when it refused.
setup_preflight() {
  local action="$1"; shift
  raid_helper setup --step=preflight --action "$action" ${RAID_LEVEL:+--level "$RAID_LEVEL"} "$@" --op-id install
}

# array_sizes INDEX... — the preflight of these drives as one new array:
# ARRAY_SUMMARY ("RAID 6 on 4 drives, about 48.0 TB usable") and
# ARRAY_MIXED_NOTE when the drives differ in size. Status 1 when the helper
# refused, its reason in HELPER_CODE and HELPER_MSG.
array_sizes() {
  local i ids=() mixed=0
  for i in "$@"; do
    ids+=(--drive "$(disk_id "$i")")
    [ "${DISK_SIZES[$i]}" = "${DISK_SIZES[$1]}" ] || mixed=1
  done
  setup_preflight array "${ids[@]}" || return 1
  ARRAY_SUMMARY="RAID $HELPER_LEVEL on $# drives, about $(human_size "$HELPER_USABLE") usable"
  ARRAY_MIXED_NOTE=""
  [ "$mixed" = 0 ] || ARRAY_MIXED_NOTE="The drives differ in size. Each counts as the smallest ($(human_size "$HELPER_SMALLEST")), so the extra space on larger drives goes unused."
}

# describe_array INDEX... — the confirmation's drive list, level and size.
describe_array() {
  local i
  for i in "$@"; do
    tty_say "$(printf '    /dev/%-10s %-9s %-24s serial %s' "${DISK_NAMES[$i]}" "$(human_size "${DISK_SIZES[$i]}")" "${DISK_MODELS[$i]:-—}" "${DISK_SERIALS[$i]}")"
  done
  tty_say "  • $ARRAY_SUMMARY."
  [ -z "$ARRAY_MIXED_NOTE" ] || tty_say "  • ${YELLOW}$ARRAY_MIXED_NOTE${NC}"
}

# logged CMD... — run CMD with its output in $LOG_FILE; on a failure a plain run
# shows the last of it (a terminal run shows it on exit).
logged() {
  "$@" >> "$LOG_FILE" 2>&1 && return 0
  local rc=$?
  [ "$FANCY" = 1 ] || tail -n 15 "$LOG_FILE" >&2
  return "$rc"
}

# ensure_mdadm ask|noask|warn — the host's mdadm, which assembles an array at
# every boot, through the helper's prereq step (host apt). ask: asks first;
# warn: an install with no drive, which leaves a host without apt alone and
# only warns on a failure (setting up an array in the app installs it then).
ensure_mdadm() {
  command -v mdadm >/dev/null 2>&1 && return 0
  if [ "$1" = warn ] && ! command -v apt-get >/dev/null 2>&1; then return 0; fi
  if [ "$1" = ask ]; then
    local ans=""
    status_stop
    printf '%b' "Building the array needs mdadm, which isn't installed. Install it with apt? [Y/n] " > /dev/tty
    read -r ans < /dev/tty || abort "Not confirmed — cancelled."
    case "$ans" in ''|[yY]|[yY][eE][sS]) ;; *) abort "mdadm is needed to build an array. Install it, then re-run." ;; esac
  fi
  step "Installing mdadm"
  if raid_helper setup --step=prereq; then
    log "Installed mdadm"
  elif [ "$1" = warn ]; then
    warn "Could not install mdadm: ${HELPER_MSG%.}. Setting up an array in the web app installs it then."
  else
    setup_refused
  fi
}

# A plan, as the manifest records it (docs/drive-setup.md, Manifest): ARRAY_PLAN
# "<md uuid> <fs uuid> <level> <serial,wwn,size>..." or SINGLE_PLAN
# "<fs uuid> xfs <serial,wwn,size>". PLAN_ACTION is the helper's action for it.
PLAN_ACTION=""; PLAN_MD=""; PLAN_FS=""; PLAN_LEVEL=""; PLAN_IDS=(); PLAN_IDX=(); DRIVE_ARGS=(); ARRAY_MD=""
plan_load() {
  local rest
  case "$1" in
    ARRAY_PLAN=*) PLAN_ACTION=array; read -r PLAN_MD PLAN_FS PLAN_LEVEL rest <<< "${1#*=}" ;;
    SINGLE_PLAN=*) PLAN_ACTION=single_fixed; PLAN_MD=""; PLAN_LEVEL=single; read -r PLAN_FS _ rest <<< "${1#*=}" ;;
  esac
  read -ra PLAN_IDS <<< "$rest"
}
plan_args() { local id; for id in "${PLAN_IDS[@]}"; do printf -- '--drive\n%s\n' "$id"; done; }

# current_plan — the manifest's current plan record (docs/drive-setup.md,
# Generations): the last ARRAY_PLAN, SINGLE_PLAN or DRIVE_PLAN, unless a
# RETIRED record with its fs UUID follows it.
current_plan() {
  [ -f "$MANIFEST_FILE" ] || return 0
  awk '/^(ARRAY|SINGLE|DRIVE)_PLAN=/ { p = $0; split(substr($0, index($0, "=") + 1), a, " "); g = ($0 ~ /^ARRAY/) ? a[2] : a[1] }
    /^RETIRED=/ && p != "" && substr($0, 9) == g { p = "" }
    END { if (p != "") print p }' "$MANIFEST_FILE"
}

# array_refuse LINE... — the non-interactive refusal: one line per drive on stderr.
array_refuse() {
  if [ "$FANCY" = 1 ]; then
    # stderr goes to the log on a terminal run; the lines belong on the terminal.
    status_stop; FAIL_SHOWN=1
    printf '%s\n' "$@" | tee -a "$LOG_FILE" >&3
  else
    printf '%s\n' "$@" >&2
  fi
  exit 1
}

# plan_resolve — PLAN_IDS resolved to the disks that carry them now (PLAN_IDX),
# or a stop naming the missing drive.
plan_resolve() {
  local id i
  PLAN_IDX=()
  for id in "${PLAN_IDS[@]}"; do
    i="$(disk_by_id "$id")" || abort "A drive an earlier install started setting up for recording isn't here: planned drive ${id%%,*} missing. Reconnect it, then re-run."
    PLAN_IDX+=("$i")
  done
}

# plan_match_args FLAG — on a resume, FLAG's disks (DRIVE_ARGS) must be exactly
# the plan's; an array plan's level wins over --raid-level.
plan_match_args() {
  local a i lines=()
  [ -z "$RAID_LEVEL" ] || [ "$RAID_LEVEL" = "$PLAN_LEVEL" ] ||
    warn "--raid-level $RAID_LEVEL is ignored: the recording array an earlier install started is RAID $PLAN_LEVEL, and it's finished at that level."
  for a in "${DRIVE_ARGS[@]}"; do
    case " ${PLAN_IDX[*]} " in *" ${a##*=} "*) ;; *) lines+=("${a%=*}: not_planned: isn't one of the drives an earlier install started setting up for recording") ;; esac
  done
  for i in "${!PLAN_IDX[@]}"; do
    case " ${DRIVE_ARGS[*]} " in *"=${PLAN_IDX[$i]} "*) ;; *) lines+=("/dev/${DISK_NAMES[${PLAN_IDX[$i]}]}: not_planned: planned drive ${PLAN_IDS[$i]%%,*} missing from $1") ;; esac
  done
  [ "${#lines[@]}" = 0 ] || array_refuse "${lines[@]}"
}

# resolve_drive_args LIST — LIST's comma-separated disks as "ARG=index" in
# DRIVE_ARGS; refuses a path that isn't a whole disk or names one twice.
resolve_drive_args() {
  local a p n i lines=() seen=" " args=()
  DRIVE_ARGS=()
  IFS=, read -ra args <<< "$1"
  for a in "${args[@]}"; do
    if ! p="$(realpath -e -- "$a" 2>/dev/null)"; then lines+=("$a: not_found: no such device"); continue; fi
    n="${p#/dev/}"
    if ! i="$(disk_index "$n")"; then lines+=("$a: not_a_disk: isn't a whole disk"); continue; fi
    case "$seen" in *" $i "*) lines+=("$a: duplicate: names a drive already listed"); continue ;; esac
    seen+="$i "
    DRIVE_ARGS+=("$a=$i")
  done
  [ "${#lines[@]}" = 0 ] || array_refuse "${lines[@]}"
}

# drives_eligible INDEX... — the helper's scan found every drive eligible to be
# formatted, else the refusal (--create-array, --format-drive) naming each drive
# and its first reason. Preflight judges them again, but a drive with no identity
# can't even be named to it.
drives_eligible() {
  local i code lines=()
  for i in "$@"; do
    read -r code _ <<< "${DISK_REASONS[$i]}"
    [ -n "$code" ] || continue
    lines+=("$(drive_arg "${DISK_NAMES[$i]}"): $code: $(reason_text "$code" "${DISK_SIGS[$i]}")")
  done
  [ "${#lines[@]}" = 0 ] || array_refuse "${lines[@]}"
}

# array_append FILE LINE — append LINE unless that exact line is already there.
array_append() {
  grep -qxF "$2" "$1" 2>/dev/null && return 0
  if [ -s "$1" ] && [ -n "$(tail -c1 "$1")" ]; then printf '\n' >> "$1"; fi
  printf '%s\n' "$2" >> "$1"
}
manifest_record_once() { manifest_has "$1" || manifest_add "$1"; }

# setup_step --step=STEP [ARG...] — one setup step on the plan; a refusal stops
# the install.
setup_step() {
  local ids=()
  mapfile -t ids < <(plan_args)
  raid_helper setup "$1" --action "$PLAN_ACTION" --level "$PLAN_LEVEL" ${PLAN_MD:+--md-uuid "$PLAN_MD"} --fs-uuid "$PLAN_FS" \
    "${ids[@]}" "${@:2}" || setup_refused
}

# provision — the plan's drives set up by the helper in Callers' order (plan,
# array, format, config, mount), each step resuming by its own rows, so a run
# after a crash finishes what an earlier one started. A new plan's UUIDs are
# generated here, once; the helper records everything it provisions.
provision() {
  local u what="recording drive"
  [ "$PLAN_ACTION" != array ] || what="recording array"
  manifest_start
  if [ -z "$PLAN_FS" ]; then
    if [ "$PLAN_ACTION" = array ]; then
      u="$(tr -d - < /proc/sys/kernel/random/uuid)"
      PLAN_MD="${u:0:8}:${u:8:8}:${u:16:8}:${u:24:8}"
    fi
    PLAN_FS="$(cat /proc/sys/kernel/random/uuid)"
  fi
  if [ "$PLAN_ACTION" = array ]; then
    step "Creating the recording array"
    setup_step --step=plan
    setup_step --step=array
    ARRAY_MD="$HELPER_DEVICE"
    log "Recording array /dev/$ARRAY_MD running (RAID $PLAN_LEVEL, ${#PLAN_IDS[@]} drives)"
    step "Formatting the recording array"
  else
    step "Formatting the recording drive"
    setup_step --step=plan
  fi
  setup_step --step=format
  if [ "$HELPER_ACTION" = kept ]; then log "The $what is already formatted"; else log "Formatted the $what (XFS)"; fi
  # The host's udev learns the new filesystem's UUID before its mount unit waits for it.
  udevadm settle 2>/dev/null || true
  step "Setting the $what to mount at boot"
  setup_step --step=config
  case " $HELPER_WARNINGS " in *" initramfs_failed "*)
    warn "update-initramfs failed (full output: $LOG_FILE), so the initramfs may not list the recording array. Free space in /boot if it's full, then run: update-initramfs -u" ;;
  esac
  case " $HELPER_WARNINGS " in *" no_update_initramfs "*) warn "update-initramfs not found, so the initramfs keeps its old copy of $MDADM_CONF." ;; esac
  step "Mounting the $what"
  setup_step --step=mount --op-id install
  log "Mounted the $what at $MOUNT_PATH"
}

# array_boot_config MD_UUID LINE [nounit] — the array's mdadm.conf LINE unless a
# line for that UUID is there already, the initramfs update and (without nounit)
# the degraded-start unit, each recorded before it is written, so the manifest
# never misses something this install added (docs/raid.md, Host config).
array_boot_config() {
  local md="$1" line="$2" existing unit
  step "Setting the array to start at boot"
  existing="$(awk -v want="$(printf '%s' "$md" | tr -cd '0-9a-fA-F' | tr A-F a-f)" 'toupper($1) == "ARRAY" {
      for (i = 2; i <= NF; i++) if (toupper(substr($i, 1, 5)) == "UUID=") {
        u = tolower(substr($i, 6)); gsub(/[^0-9a-f]/, "", u); if (u == want) { print; exit }
      } }' "$MDADM_CONF" 2>/dev/null || true)"
  if [ -z "$existing" ]; then
    manifest_record_once "MDADM_CONF_LINE=$line"
    mkdir -p "${MDADM_CONF%/*}"
    array_append "$MDADM_CONF" "$line" || abort "Could not add the recording array to $MDADM_CONF."
  elif [ "$(awk '{ print $2 }' <<< "$existing")" = "<ignore>" ]; then
    abort "$MDADM_CONF tells mdadm to ignore the recording array, so it wouldn't start at boot. Remove that line, then re-run."
  fi
  if command -v update-initramfs >/dev/null 2>&1; then
    # The initramfs's copy isn't what starts the array (docs/raid.md, Degraded boot).
    logged update-initramfs -u || warn "update-initramfs failed (full output: $LOG_FILE), so the initramfs may not list the recording array. Free space in /boot if it's full, then run: update-initramfs -u"
  else
    warn "update-initramfs not found, so the initramfs keeps its old copy of $MDADM_CONF."
  fi
  [ "${3:-}" != nounit ] || return 0
  unit="$(printf '%s\n' "[Unit]" \
    "Description=VS NVR: start the recording array, with a drive missing if need be" \
    "After=systemd-udev-trigger.service" "Before=vs-nvr.service" "" "[Service]" "Type=oneshot" \
    "RemainAfterExit=yes" "TimeoutStartSec=120" "ExecStart=$INSTALL_DIR/array-start.sh $md" "" \
    "[Install]" "WantedBy=multi-user.target")"
  if [ -e "$ARRAY_UNIT_PATH" ] && [ "$(cat "$ARRAY_UNIT_PATH")" != "$unit" ] && ! manifest_has "CREATED_UNIT=$ARRAY_UNIT"; then
    abort "$ARRAY_UNIT_PATH exists and isn't this install's. Remove it, then re-run."
  fi
  manifest_record_once "CREATED_UNIT=$ARRAY_UNIT"
  if [ "$(cat "$ARRAY_UNIT_PATH" 2>/dev/null)" != "$unit" ]; then
    printf '%s\n' "$unit" > "$ARRAY_UNIT_PATH.tmp" && mv -f "$ARRAY_UNIT_PATH.tmp" "$ARRAY_UNIT_PATH" ||
      abort "Could not write $ARRAY_UNIT_PATH."
  fi
  systemctl daemon-reload
  systemctl enable "$ARRAY_UNIT" || abort "Could not enable $ARRAY_UNIT."
  log "The recording array starts at boot, with a drive missing if need be"
}

# md_uuid MD — the UUID of md array MD (its kernel name, metadata 1.x; 0.90's
# bytes come out swapped) in mdadm's form, from sysfs: mdadm --detail --export
# leaves MD_UUID out when /run/mdadm/map has no entry for the array, as for one
# the helper built in its container.
md_uuid() {
  local u
  u="$(tr -d '-' 2>/dev/null < "/sys/block/$1/md/uuid")" || return 1
  [[ "$u" =~ ^[0-9a-f]{32}$ ]] || return 1
  printf '%s:%s:%s:%s\n' "${u:0:8}" "${u:8:8}" "${u:16:8}" "${u:24:8}"
}

# mounted_md — the kernel name of the md array the filesystem mounted at
# $MOUNT_PATH sits directly on; status 1 when there is none. Btrfs reports an
# anonymous device number, so its source is used, when it is its only device.
mounted_md() {
  local mm src
  mm="$(findmnt -no MAJ:MIN --mountpoint "$MOUNT_PATH" 2>/dev/null | tr -d ' ')"
  if [ "${mm%%:*}" = 0 ]; then
    src="$(findmnt --nofsroot -no SOURCE --mountpoint "$MOUNT_PATH" 2>/dev/null)"
    case "$src" in /dev/*) ;; *) return 1 ;; esac
    [ "$(ls "/sys/fs/btrfs/$(findmnt -no UUID --mountpoint "$MOUNT_PATH")/devices" 2>/dev/null | wc -l)" = 1 ] || return 1
    mm="$(lsblk -dno MAJ:MIN "$src" 2>/dev/null | tr -d ' ')"
  fi
  [ -n "$mm" ] && [ -d "/sys/dev/block/$mm/md" ] || return 1
  basename "$(readlink -f "/sys/dev/block/$mm")"
}

# adopt_array_boot — an existing filesystem this install records to that sits
# directly on an md array gets the boot setup an array it builds gets
# (docs/raid.md, Adopting an array).
adopt_array_boot() {
  local md src uuid meta level
  if ! md="$(mounted_md)"; then
    src="$(findmnt --nofsroot -no SOURCE --mountpoint "$MOUNT_PATH" 2>/dev/null || true)"
    if [ -n "$src" ] && lsblk -nrso TYPE "$src" 2>/dev/null | grep -q '^raid'; then
      warn "The recording filesystem is on an md array, but not directly (a partition, LVM, LUKS or a btrfs on several devices is in between), so VS NVR doesn't set that array to start with a drive missing."
    fi
    return 0
  fi
  command -v mdadm >/dev/null 2>&1 || abort "The recording drive is an md array but mdadm isn't installed on this host. Install mdadm, then re-run."
  uuid="$(md_uuid "$md")" || uuid=""
  meta="$(cat "/sys/block/$md/md/metadata_version" 2>/dev/null || true)"
  level="$(cat "/sys/block/$md/md/level" 2>/dev/null || true)"
  [ -n "$uuid" ] && [ -n "$meta" ] && [ -n "$level" ] ||
    abort "Could not read the recording array /dev/$md (UUID '$uuid', metadata '$meta', level '$level')."
  case "$meta" in
    1.0|1.1|1.2) ;;
    *) warn "The recording array has md metadata $meta. VS NVR only sets metadata 1.x arrays to start with a drive missing."; return 0 ;;
  esac
  case "$level" in
    raid0|linear)
      warn "The recording array is $level, with no redundancy, so it can't start with a drive missing."
      array_boot_config "$uuid" "ARRAY metadata=$meta UUID=$uuid" nounit ;;
    *) array_boot_config "$uuid" "ARRAY metadata=$meta UUID=$uuid" ;;
  esac
}

# pick_recording_drive — interactive level-B picker: choose an EXISTING formatted
# filesystem to mount at $MOUNT_PATH, combine every blank drive into one array,
# or leave the drive to the web app. Selection + safety checks ONLY; the actual
# mount or build happens later, after the sidecar downloads. Sets SELECTED_DEV /
# SELECTED_UUID / SELECTED_FSTYPE, ARRAY_PICKED and PLAN_IDS, or UNBOUND. Never
# formats a drive that carries anything.
pick_recording_drive() {
  command -v lsblk >/dev/null 2>&1 || abort "lsblk not found (install util-linux) — needed to list drives, or mount the drive yourself and pass --recording-mount."

  local dev type fstype uuid mnt size label model i idx prompt dup dup_skipped=0 b array_row=""
  local -a devs=() uuids=() fstypes=() rows=() details=() blank=()
  # Enumerate every block device by full path; query scalar fields ONE at a time
  # (never parse `lsblk -P` with eval — a crafted LABEL could inject). -d = do not
  # recurse, so each query returns a single value for exactly that device.
  while read -r dev type; do
    [ -n "$dev" ] || continue
    fstype="$(lsblk -dprno FSTYPE "$dev" 2>/dev/null)"
    [ -n "$fstype" ] || continue
    # Skip signatures that are not directly-mountable filesystems (level B does not
    # unlock/assemble LUKS, LVM, RAID, ZFS) and swap.
    case "$fstype" in
      swap|crypto_LUKS|LVM2_member|zfs_member|*_raid_member) continue ;;
    esac
    uuid="$(lsblk -dprno UUID "$dev" 2>/dev/null)"
    [ -n "$uuid" ] || continue                       # need a UUID to mount by it
    # A UUID shared by more than one attached device (e.g. a cloned disk) is
    # ambiguous for both `mount -U` and a boot-time `UUID=` fstab entry — skip it.
    # lsblk lists an assembled md once under each member, so devices are counted
    # once each.
    dup="$(lsblk -prno NAME,UUID 2>/dev/null | awk -v u="$uuid" '$2 == u && !seen[$1]++ { c++ } END { print c + 0 }')"
    if [ "${dup:-0}" -gt 1 ]; then dup_skipped=$((dup_skipped + 1)); continue; fi
    [ "$(lsblk -dprno RO "$dev" 2>/dev/null)" = "1" ] && continue   # read-only device
    mnt="$(lsblk -dprno MOUNTPOINT "$dev" 2>/dev/null)"
    [ -n "$mnt" ] && continue                        # already mounted (excludes / /boot swap)
    size="$(lsblk -dprno SIZE "$dev" 2>/dev/null)"
    label="$(lsblk -dprno LABEL "$dev" 2>/dev/null | tr -cd '[:print:]')"
    model="$(lsblk -dprno MODEL "$dev" 2>/dev/null | tr -cd '[:print:]')"
    devs+=("$dev"); uuids+=("$uuid"); fstypes+=("$fstype")
    rows+=("$(printf '%-14s %-8s %-6s %-16s %s' "$dev" "${size:-?}" "$fstype" "${label:-—}" "${model:-—}")"); details+=("")
  done < <(lsblk -prno NAME,TYPE 2>/dev/null | awk '!seen[$1]++')

  [ "$dup_skipped" -gt 0 ] && tty_say "Note: skipped $dup_skipped drive(s) with a duplicate UUID (e.g. a cloned disk) — they are ambiguous to mount by UUID; give one a fresh UUID or mount it yourself."

  # Two or more blank drives can be combined into one array, all of them. The
  # RAID helper's scan says which drives are blank and eligible; without it the
  # other rows are still offered.
  if scan_disks soft; then
    for b in "${!DISK_NAMES[@]}"; do [ -n "${DISK_REASONS[$b]}" ] || blank+=("$b"); done
  else
    warn "Couldn't check the drives for building an array: ${HELPER_MSG%.}. Offering existing filesystems and reserved space only."
  fi
  # A refusal there (the host or a drive) leaves the other rows.
  if [ "${#blank[@]}" -ge 2 ] && ! array_sizes "${blank[@]}"; then
    tty_say "Note: the blank drives can't be combined into an array: ${HELPER_MSG%.}."
  elif [ "${#blank[@]}" -ge 2 ]; then
    array_row="${#rows[@]}"
    rows+=("Combine ${#blank[@]} blank drives into one array"); details+=("$ARRAY_SUMMARY")
  elif [ "${#blank[@]}" = 1 ]; then
    tty_say "Note: /dev/${DISK_NAMES[${blank[0]}]} is blank. VS NVR combines two or more blank drives into an array. To record to this one alone, choose it in the web app after installing."
  fi

  # The last row records to space reserved on the system disk instead: a new
  # reservation, or the one an earlier install's uninstall kept, footage included.
  local reserve="" reserve_max
  reserve_max="$(reserve_max_gb)"
  if kept_image_ok; then
    reserve=kept
    rows+=("Recordings kept from an earlier install"); details+=("$(($(stat -c %s "$RESERVE_IMAGE") >> 30)) GB, on the system disk")
  elif [ -e "$RESERVE_IMAGE" ]; then
    tty_say "Note: $RESERVE_IMAGE exists but isn't usable VS NVR recording space, so it can't reserve space on the system disk. Move it away to get that option."
  elif [ "$reserve_max" -ge "$RESERVE_MIN_GB" ]; then
    reserve=new
    rows+=("Reserve space on the system disk"); details+=("Up to $reserve_max GB")
  fi
  if [ "${#rows[@]}" = 0 ]; then
    tty_say "Note: there's nothing the installer can record to here, and the system disk doesn't have room to reserve $RESERVE_MIN_GB GB (plus 10% of it, at least 20 GB, left free). VS NVR installs without a recording drive: choose one in the web app afterwards."
    UNBOUND=1
    return 0
  fi
  local later="${#rows[@]}"
  rows+=("Choose a drive in the web app later"); details+=("Installs without one. Nothing is recorded until a drive is chosen.")

  ask_title "Where should VS NVR record?" "What you pick is mounted at $MOUNT_PATH. An existing filesystem is not erased."
  [ "${#devs[@]}" -eq 0 ] || tty_say "${GRAY}$(printf '      %-14s %-8s %-6s %-16s %s' 'DEVICE' 'SIZE' 'FS' 'LABEL' 'MODEL')${NC}"
  for i in "${!rows[@]}"; do ask_option "$((i + 1))" "${rows[$i]}" "${details[$i]}"; done
  prompt="Choose 1-${#rows[@]}, or press Enter to cancel:"
  [ "${#rows[@]}" != 1 ] || prompt="Choose 1, or press Enter to cancel:"
  ask_number "${#rows[@]}" "" "$prompt"

  idx=$((CHOICE - 1))
  if [ "$idx" = "$later" ]; then
    UNBOUND=1
    return 0
  elif [ "$idx" -lt "${#devs[@]}" ]; then
    SELECTED_DEV="${devs[$idx]}"; SELECTED_UUID="${uuids[$idx]}"; SELECTED_FSTYPE="${fstypes[$idx]}"
  elif [ "$idx" = "$array_row" ]; then
    ARRAY_PICKED=1
  else
    RESERVE="$reserve"
    SELECTED_DEV="$RESERVE_IMAGE"; SELECTED_FSTYPE=ext4
  fi

  # A drive already in fstab (by UUID or by target) is likely provisioned for
  # something else — do not add a second, conflicting entry.
  if [ -z "$RESERVE$ARRAY_PICKED" ] && awk -v u="UUID=$SELECTED_UUID" '$1 !~ /^#/ && $1 == u {f=1} END{exit f?0:1}' /etc/fstab 2>/dev/null; then
    abort "$SELECTED_DEV (UUID=$SELECTED_UUID) already has an /etc/fstab entry. Resolve it and re-run, or mount it yourself and pass --recording-mount."
  fi
  check_mount_target

  if [ -n "$ARRAY_PICKED" ]; then
    [ "${#blank[@]}" -lt 4 ] || pick_array_level "${blank[@]}"
    # The row's preflight gave the level for fewer drives.
    PLAN_LEVEL="${RAID_LEVEL:-$HELPER_LEVEL}"
    ask_title "About to build the recording array from these blank drives:"
    describe_array "${blank[@]}"
    tty_say "  • They are formatted into one array, MOUNTED at $MOUNT_PATH and persisted to /etc/fstab (nofail)."
    tty_say "  • Its first sync runs in the background, for hours, or about 1.5 to 2.5 days on"
    tty_say "    24 TB drives. Recording works during it."
    confirm_typed_yes
    PLAN_ACTION=array; PLAN_IDS=(); for b in "${blank[@]}"; do PLAN_IDS+=("$(disk_id "$b")"); done
    return 0
  fi

  local ans=""
  if [ "$RESERVE" = new ]; then
    ask_title "How much of the system disk should VS NVR reserve?" "Reserved now, so other files can't take it later. The size is fixed. Uninstalling frees it."
    while :; do
      printf '%b' "  Size in GB ($RESERVE_MIN_GB-$reserve_max) [$reserve_max]: " > /dev/tty
      read -r ans < /dev/tty || abort "No size given — cancelled."
      RESERVE_GB="${ans:-$reserve_max}"
      case "$RESERVE_GB" in *[!0-9]*) ;; *) [ "$RESERVE_GB" -lt "$RESERVE_MIN_GB" ] || [ "$RESERVE_GB" -gt "$reserve_max" ] || break ;; esac
      tty_say "  ${YELLOW}Enter a whole number from $RESERVE_MIN_GB to $reserve_max.${NC}"
    done
    RESERVE_GB=$((10#$RESERVE_GB))
  fi
  if [ -n "$RESERVE" ]; then
    tty_say ""
    if [ "$RESERVE" = new ]; then
      printf '%b' "  Reserve $RESERVE_GB GB in $RESERVE_IMAGE for recordings? [Y/n] " > /dev/tty
    else
      printf '%b' "  Record to the kept space in $RESERVE_IMAGE again, footage included? [Y/n] " > /dev/tty
    fi
    read -r ans < /dev/tty || abort "Not confirmed — cancelled."
    case "$ans" in ''|[yY]|[yY][eE][sS]) return 0 ;; *) abort "Not confirmed — cancelled." ;; esac
  fi

  ask_title "About to use: $SELECTED_DEV  ($SELECTED_FSTYPE, UUID=$SELECTED_UUID)"
  tty_say "  • It will be MOUNTED at $MOUNT_PATH and persisted to /etc/fstab (nofail)."
  tty_say "  • It becomes the recording volume; VS NVR writes recordings and PRUNES"
  tty_say "    old ones on it to stay under the storage cap."
  tty_say "  • The drive is NOT erased — but any existing data on it shares the space."
  confirm_typed_yes
}

# pick_array_level INDEX... — RAID 6 (the default) or RAID 5 for 4 or more
# drives, each with the helper's usable size; RAID 6's is the picker row's check.
# Leaves RAID_LEVEL and ARRAY_SUMMARY on the choice.
pick_array_level() {
  local six="$ARRAY_SUMMARY" six_bytes="$HELPER_USABLE"
  RAID_LEVEL=5; array_sizes "$@" || setup_refused
  ask_title "Which RAID level?"
  ask_option 1 "RAID 6 (default)" "About $(human_size "$six_bytes") usable. Any 2 drives can fail."
  ask_option 2 "RAID 5" "About $(human_size "$HELPER_USABLE") usable. Any 1 drive can fail."
  tty_say "      ${GRAY}With large drives, a second failure during the days-long rebuild loses the array.${NC}"
  ask_number 2 1 "Choose 1 or 2 [1]:"
  [ "$CHOICE" = 2 ] || { RAID_LEVEL=6; ARRAY_SUMMARY="$six"; }
}

# check_mount_target — nothing else claims $MOUNT_PATH: no fstab entry, and no
# files a mount would hide.
check_mount_target() {
  if awk -v t="$MOUNT_PATH" '$1 !~ /^#/ && $2 == t {found=1} END{exit found?0:1}' /etc/fstab 2>/dev/null; then
    abort "/etc/fstab already has an entry for $MOUNT_PATH. Resolve it and re-run."
  fi
  if [ -e "$MOUNT_PATH" ] && [ -n "$(ls -A "$MOUNT_PATH" 2>/dev/null)" ]; then
    abort "$MOUNT_PATH already exists and is not empty. Mounting would hide its contents; empty it or pick another path."
  fi
}

# stage_mount_adoption — the recording drive is ALREADY mounted at $MOUNT_PATH on a
# fresh install. If a PRIOR VS NVR install left the /etc/fstab entry that auto-mounts
# it, re-claim that mount into THIS install's manifest so a future uninstall can
# reverse it — without this, an uninstall/reinstall cycle orphans the fstab line
# forever. Selection only: sets MOUNT_PLAN=adopt + ADOPT_UUID + ADOPT_FSTAB_LINE and
# defers the manifest write to the commit point. A drive the operator mounted
# themselves (no fstab line carrying the ownership marker) is left unclaimed.
stage_mount_adoption() {
  local src uuid dup n line opts
  src="$(findmnt -no SOURCE --mountpoint "$MOUNT_PATH" 2>/dev/null || true)"
  [ -n "$src" ] || return 0
  uuid="$(lsblk -dprno UUID "$src" 2>/dev/null || true)"
  [ -n "$uuid" ] || return 0
  # A UUID shared by more than one attached device is ambiguous to unmount by — skip.
  dup="$(lsblk -prno NAME,UUID 2>/dev/null | awk -v u="$uuid" '$2 == u && !seen[$1]++ { c++ } END { print c + 0 }')"
  [ "${dup:-0}" = 1 ] || return 0
  # Exactly one uncommented fstab line mounting THIS drive (by UUID) at $MOUNT_PATH.
  n="$(awk -v t="$MOUNT_PATH" -v u="UUID=$uuid" '$1 !~ /^#/ && $2==t && $1==u {c++} END{print c+0}' /etc/fstab 2>/dev/null || echo 0)"
  [ "$n" = 1 ] || return 0
  line="$(awk -v t="$MOUNT_PATH" -v u="UUID=$uuid" '$1 !~ /^#/ && $2==t && $1==u {print; exit}' /etc/fstab 2>/dev/null || true)"
  [ -n "$line" ] || return 0
  opts="$(printf '%s\n' "$line" | awk '{print $4}')"
  case ",${opts}," in
    *",${VSNVR_FSTAB_OWN_MARK},"*) ;;
    *) return 0 ;;
  esac
  MOUNT_PLAN=adopt
  ADOPT_UUID="$uuid"
  ADOPT_FSTAB_LINE="$line"
  log "Will adopt the existing VS NVR recording mount at $MOUNT_PATH into this install's manifest"
}

# ── Refuse to run alongside another VS NVR stack ───────────────────
# The compose file pins fixed container names (vs-nvr, vs-nvr-aidetect,
# vs-nvr-mediadc), which are global per host. A container by those names that this
# install does not own (a `deploy:dev` stack, another project, or a raw `docker run`)
# would collide at `docker compose create` — but only AFTER fstab/files/unit were
# changed. Detect it here, before any mutation. "Ours" requires BOTH compose
# ownership labels to match: project name AND canonicalized working directory
# (project alone or dir alone can be spoofed by a foreign `-p`/`--project-directory`
# combination).
canon() { realpath -m -- "$1" 2>/dev/null || printf '%s' "$1"; }
install_dir_canon="$(canon "$INSTALL_DIR")"

check_stack_conflicts() {
  local existing_names existing_vols name labels proj wd
  # Fail CLOSED: use one authoritative listing that aborts on a daemon/API error
  # rather than per-name `inspect || continue`, which would read any error (not just
  # "absent") as "no conflict" and fall through into the mutations. docker info
  # passed above, but the daemon can fail after it.
  if ! existing_names="$(docker ps -a --format '{{.Names}}')"; then
    abort "Could not list Docker containers to check for a conflicting VS NVR stack (Docker daemon error)."
  fi
  for name in vs-nvr vs-nvr-aidetect vs-nvr-mediadc; do
    printf '%s\n' "$existing_names" | grep -qxF "$name" || continue
    # Present per the listing above, so a failed inspect here is an error (or a
    # just-removed container), not proof of absence — abort rather than assume ours.
    if ! labels="$(docker inspect --type container -f '{{ index .Config.Labels "com.docker.compose.project" }}|{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$name" 2>/dev/null)"; then
      abort "A container named '$name' exists but could not be inspected to verify ownership — refusing to proceed."
    fi
    proj="${labels%%|*}"; wd="${labels#*|}"
    [ "$proj" = "<no value>" ] && proj=""
    [ "$wd" = "<no value>" ] && wd=""
    if [ "$proj" != "vs-nvr" ] || [ "$(canon "$wd")" != "$install_dir_canon" ]; then
      abort "A container named '$name' already exists and is not this installer's (project='${proj:-<none>}', dir='${wd:-<none>}'). VS NVR pins fixed container names, so it cannot run alongside another stack. Remove it first — 'docker compose down' from that stack's directory for a Compose stack, or 'docker rm -f $name' for a plain container you have confirmed is disposable — or install on a clean machine."
    fi
  done

  # A leftover data volume from a prior /opt/vs-nvr install with no .env is
  # ambiguous: a "fresh" install would silently adopt its old database. Only guard
  # when this is NOT a recognized re-run (RERUN=true means the .env intends reuse).
  # Fail closed on a list error, same as the container check.
  if [ "$RERUN" = false ]; then
    if ! existing_vols="$(docker volume ls --format '{{.Name}}')"; then
      abort "Could not list Docker volumes to check for leftover VS NVR data (Docker daemon error)."
    fi
    if printf '%s\n' "$existing_vols" | grep -qxF vs-nvr_vs-nvr-data; then
      abort "The data volume 'vs-nvr_vs-nvr-data' exists but $INSTALL_DIR/.env does not, so this is neither a clean install nor a recognized re-run. Restore the prior .env to re-run, or 'docker volume rm vs-nvr_vs-nvr-data' for a genuinely fresh install."
    fi
  fi
}
if [ "$DOCKER_MISSING" = 0 ]; then check_stack_conflicts; fi

# ── Recording mount: resolve a plan (no host mutation here) ────────
# Non-mutating: decide WHERE to record and, if interactive, WHICH drive to mount —
# but do not mount or write /etc/fstab yet. The actual mount is deferred until
# after the image is pulled and validated, so a bad image aborts having touched
# nothing on the host.
step "Choosing where to record"

# env_value KEY FILE — read .env as attest-mount.sh and Compose do: last assignment
# wins, then a trailing " # comment" and one layer of quotes are stripped.
env_value() {
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$2" | tail -n1 \
    | sed -e 's/[[:space:]]#.*$//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

# ── Install manifest: records ONLY what THIS installer changes on the host ──
# uninstall.sh reverses exactly these records and nothing else. Fresh install only
# (a re-run keeps the original, adding only the self-bind it makes), written as
# each change succeeds. A caller may
# have seeded it with its own changes (setup-nvr.sh's recording drive), so it is
# appended to, never truncated. A fresh install always writes one, so one with no
# records tells uninstall.sh there is nothing to reverse.
MANIFEST_FILE="$INSTALL_DIR/install-manifest"
MANIFEST_STARTED=""
[ -f "$MANIFEST_FILE" ] && MANIFEST_STARTED=1
manifest_start() { # fresh install only
  [ "$RERUN" = false ] && [ -z "$MANIFEST_STARTED" ] || return 0
  mkdir -p "$INSTALL_DIR"
  {
    echo "# VS NVR install manifest — host changes THIS installer made."
    echo "# uninstall.sh reverses ONLY what is recorded here. Do not edit."
    echo "SCHEMA=1"
  } > "$MANIFEST_FILE"
  MANIFEST_STARTED=1
}
manifest_add() { # manifest_add RECORD — append one verbatim record (fresh install only)
  [ "$RERUN" = true ] && return 0
  manifest_start
  printf '%s\n' "$1" >> "$MANIFEST_FILE"
  # On disk before the next command: a re-run after a crash reads it.
  sync -f "$MANIFEST_FILE"
}
manifest_has() { grep -qxF "$1" "$MANIFEST_FILE" 2>/dev/null; }
# manifest_claim RECORD — record a change this run made, unless recorded. A re-run
# appends to the manifest the install already has and never starts one.
manifest_claim() {
  manifest_has "$1" && return 0
  [ "$RERUN" = true ] || { manifest_add "$1"; return 0; }
  [ -f "$MANIFEST_FILE" ] || return 0
  printf '%s\n' "$1" >> "$MANIFEST_FILE"
  sync -f "$MANIFEST_FILE"
}

MOUNT_PLAN=none          # none = already mounted / rerun / no drive; mount = picker mounts; adopt = re-claim an existing VS NVR mount; setup = the RAID helper sets up the plan
SELECTED_DEV=""; SELECTED_UUID=""; SELECTED_FSTYPE=""
RESERVE=""; RESERVE_GB=""; NEW_IMAGE=""   # RESERVE: new | kept, when recording to reserved space
ADOPT_UUID=""; ADOPT_FSTAB_LINE=""
ARRAY_PICKED=""
UNBOUND=""               # 1: finishes with no recording drive, chosen in the web app later

if [ "$RERUN" = true ]; then
  # Preserve the existing recording location; an explicit change is a migration
  # this installer does not perform (it would strand the prior binding).
  RECORDING_PATH="$(env_value RECORDING_PATH "$INSTALL_DIR/.env")"
  [ -n "$RECORDING_PATH" ] || abort "Existing $INSTALL_DIR/.env has no RECORDING_PATH; refusing to guess."
  MOUNT_PATH="${RECORDING_PATH%/}/recordings"
  if [ -n "$RECORDING_MOUNT" ]; then
    req="$(realpath "$RECORDING_MOUNT" 2>/dev/null || echo "$RECORDING_MOUNT")"
    [ "$req" = "$MOUNT_PATH" ] || \
      abort "This install already records at $MOUNT_PATH. Changing the recording mount is not supported here; reinstall fresh to move it."
  fi
else
  MOUNT_PATH="$(realpath "${RECORDING_MOUNT:-$RECORDING_MOUNT_DEFAULT}" 2>/dev/null || echo "${RECORDING_MOUNT:-$RECORDING_MOUNT_DEFAULT}")"
  [ "$(basename "$MOUNT_PATH")" = "recordings" ] || \
    abort "The recording mount's last path component must be exactly 'recordings' (got: $MOUNT_PATH). Mount the drive at e.g. $RECORDING_MOUNT_DEFAULT."
  RECORDING_PATH="$(dirname "$MOUNT_PATH")"
fi

# Guards applied to BOTH paths, so a preserved .env value gets the same scrutiny
# as a flag. Reject a root parent (a self-bind of / is far too broad) and any
# whitespace (an fstab bind entry is whitespace-delimited and cannot represent it).
[ "$RECORDING_PATH" != "/" ] || abort "The recording mount cannot sit directly under / (got: $MOUNT_PATH). Use e.g. $RECORDING_MOUNT_DEFAULT."
case "$MOUNT_PATH" in
  *[[:space:]]*|*'\'*) abort "The recording path must not contain whitespace or backslashes (got: $MOUNT_PATH) — a boot-time fstab bind entry cannot represent it. Mount the drive somewhere without them." ;;
esac

# Read-only parent-suitability precheck: a parent the rshared step below refuses
# (a separate, non-shared mount) fails here, before the downloads.
check_recording_parent() {
  if mountpoint -q "$RECORDING_PATH" 2>/dev/null && ! findmnt -no PROPAGATION --target "$RECORDING_PATH" 2>/dev/null | grep -q shared; then
    abort "$RECORDING_PATH is itself a separate mounted filesystem without shared propagation; a recording drive mounted under it cannot be made live-recovery-safe. Use a plain parent directory (e.g. under /mnt)."
  fi
}

# mount_configured — something is set to mount at $MOUNT_PATH: an fstab entry, or
# a systemd mount unit for it (as attest-mount.sh asks).
mount_configured() {
  findmnt --fstab --mountpoint "$MOUNT_PATH" >/dev/null 2>&1 && return 0
  command -v systemctl >/dev/null 2>&1 &&
    [ "$(systemctl show -p LoadState --value "$(systemd-escape --path --suffix=mount "$MOUNT_PATH")" 2>/dev/null)" = loaded ]
}

# A finished install: --create-array or --format-drive is a no-op when what it
# names is what this install records to.
if [ "$RERUN" = true ] && [ -n "$CREATE_ARRAY$FORMAT_DRIVE" ]; then
  _plan="$(current_plan)"
  plan_load "$_plan"
  src="$(findmnt -no SOURCE --mountpoint "$MOUNT_PATH" 2>/dev/null || true)"
  if [ -n "$CREATE_ARRAY" ]; then
    { [ "$PLAN_ACTION" = array ] && [ -n "$src" ] && [ "$(md_uuid "$(basename "$(realpath "$src")")")" = "$PLAN_MD" ]; } ||
      abort "This box is already installed, and $MOUNT_PATH isn't the recording array it built. Re-run without --create-array."
    [ -z "$RAID_LEVEL" ] || [ "$RAID_LEVEL" = "$PLAN_LEVEL" ] ||
      warn "--raid-level $RAID_LEVEL is ignored: the recording array this install built is RAID $PLAN_LEVEL."
  else
    { [ "${_plan%%=*}" = SINGLE_PLAN ] && [ -n "$src" ] && [ "$(lsblk -dprno UUID "$src" 2>/dev/null)" = "$PLAN_FS" ] &&
      [ "$(realpath "$src")" = "$(realpath -e -- "$FORMAT_DRIVE" 2>/dev/null)" ]; } ||
      abort "This box is already installed, and $MOUNT_PATH isn't $FORMAT_DRIVE formatted by it. Re-run without --format-drive."
  fi
fi

# choose_drive — where to record, decided before the downloads. A choice that
# needs the drive list waits for the image (DRIVE_STEP, after the download): the
# RAID helper, run from that image, is what lists the drives.
choose_drive() {
  DRIVE_STEP=""
  # A fresh install an earlier run of which started building the recording array
  # or formatting the stick's drive finishes it (docs/drive-setup.md, Installer
  # and USB stick).
  # A DRIVE_PLAN is an ext4 drive set up before XFS, never resumed.
  PLAN_LINE=""
  if [ "$RERUN" = false ]; then
    PLAN_LINE="$(current_plan)"
    case "$PLAN_LINE" in ARRAY_PLAN=*|SINGLE_PLAN=*) ;; *) PLAN_LINE="" ;; esac
  fi
  if [ -n "$PLAN_LINE" ]; then
    plan_load "$PLAN_LINE"
    [ -z "$RECORDING_MOUNT" ] || abort "An earlier install started setting up the recording drive. Re-run without --recording-mount to finish it."
    if [ "$PLAN_ACTION" = array ]; then
      [ -z "$FORMAT_DRIVE" ] || abort "An earlier install started building the recording array. Re-run without --format-drive to finish it."
    else
      [ -z "$CREATE_ARRAY" ] || abort "An earlier install started formatting the recording drive. Re-run without --create-array to finish it."
    fi
    if findmnt --mountpoint "$MOUNT_PATH" >/dev/null 2>&1; then
      src="$(findmnt -no SOURCE --mountpoint "$MOUNT_PATH")"
      [ "$(lsblk -dprno UUID "$src" 2>/dev/null)" = "$PLAN_FS" ] ||
        abort "$MOUNT_PATH has something other than the recording drive an earlier install started setting up mounted on it. Unmount it, then re-run."
    fi
    check_recording_parent
    DRIVE_STEP=resume
  elif [ "$RERUN" = false ] && [ -n "$CREATE_ARRAY$FORMAT_DRIVE" ]; then
    if [ -n "$CREATE_ARRAY" ]; then
      ! findmnt --mountpoint "$MOUNT_PATH" >/dev/null 2>&1 || abort "$MOUNT_PATH is already mounted. --create-array mounts the new array there. Unmount it, then re-run."
      IFS=, read -ra _args <<< "$CREATE_ARRAY"
      [ "${#_args[@]}" -ge 2 ] || abort "--create-array needs at least two drives, comma-separated (got: $CREATE_ARRAY)."
      DRIVE_STEP=create_array
    else
      ! findmnt --mountpoint "$MOUNT_PATH" >/dev/null 2>&1 || abort "$MOUNT_PATH is already mounted. --format-drive mounts the drive there. Unmount it, then re-run."
      DRIVE_STEP=format_drive
    fi
    check_mount_target
    check_recording_parent
  elif findmnt --mountpoint "$MOUNT_PATH" >/dev/null 2>&1; then
    # Already mounted (a rerun, the operator mounted it themselves, or a prior VS NVR
    # install's fstab entry auto-mounted it): use as-is, never mounting anything. On a
    # fresh install, re-adopt a mount a prior VS NVR install left behind.
    log "Recording drive is already mounted at $MOUNT_PATH (parent: $RECORDING_PATH)"
    if ! mountpoint -q "$RECORDING_PATH" && ! findmnt -no PROPAGATION --target "$RECORDING_PATH" 2>/dev/null | grep -q shared; then
      abort "$RECORDING_PATH does not propagate mounts, so preparing it for drive recovery would hide the drive already mounted at $MOUNT_PATH. Unmount it and re-run from a terminal to pick the drive, or make the mount holding $RECORDING_PATH shared first (mount --make-rshared /)."
    fi
    if [ "$RERUN" = false ]; then stage_mount_adoption; fi
  elif [ "$RERUN" = false ] && [ "$TTY_OK" = 1 ] && [ -z "$RECORDING_MOUNT" ]; then
    # Nothing mounted at the default target and we have a terminal: the picker,
    # once the image is here. It selects + safety-checks a drive; the mount itself
    # is deferred (see below).
    check_mount_target
    check_recording_parent
    DRIVE_STEP=picker
  elif [ -n "$RECORDING_MOUNT" ]; then
    abort "$MOUNT_PATH is not a mounted drive. Mount your recording drive there first, then re-run, or leave out --recording-mount to install without a recording drive."
  elif mount_configured; then
    abort "$MOUNT_PATH is set to mount a recording drive (in /etc/fstab or a systemd mount unit), but nothing is mounted there. Connect the drive or fix its mount, then re-run."
  elif [ "$RERUN" = true ] && [ -n "$(current_plan)" ]; then
    abort "A recording drive setup is unfinished. Finish or abandon it under Settings > Recording, then re-run."
  else
    # No recording drive (docs/drive-setup.md, Installer and USB stick): the box
    # finishes unbound, and the owner chooses a drive in the web app. A re-run keeps
    # the recorded location and provisions nothing.
    check_recording_parent
    UNBOUND=1
    log "No recording drive: VS NVR installs without one, and a drive is chosen in the web app afterwards"
  fi
}
choose_drive

if [ "$DOCKER_MISSING" = 1 ]; then
  install_docker
  docker_ready
  check_stack_conflicts
fi

# ── AI-detection sidecar enablement ────────────────────────────────
# Auto-on by default: per-camera detection defaults OFF and the sidecar is
# request-driven, so it stays idle (RAM only) until a camera enables AI. amd64-only
# image. Fresh: --no-aidetect or a non-amd64 host disables it. Re-run: preserve
# whatever the existing .env's COMPOSE_PROFILES says (reconfig is a manual edit).
AIDETECT_ENABLED=0
if [ "$RERUN" = true ]; then
  # Exact, comma-delimited match so a value like "not-aidetect" does not count.
  case ",$(env_value COMPOSE_PROFILES "$INSTALL_DIR/.env")," in
    *,aidetect,*) AIDETECT_ENABLED=1 ;;
  esac
elif [ "$NO_AIDETECT" = 0 ]; then
  if [ "$(uname -m)" = "x86_64" ]; then
    AIDETECT_ENABLED=1
  else
    warn "The AI-detection sidecar is amd64-only; skipping it on this $(uname -m) host."
  fi
fi

# A pinned bundle must pin EVERY image from the same release. Warn if the main image
# is digest-pinned but a sidecar is left on a mutable tag (a mismatch risk); a
# hosted signed install bakes all paired digests. See docs/public-install.md.
case "$VS_NVR_IMAGE" in
  *@sha256:*)
    if [ "$AIDETECT_ENABLED" = 1 ]; then
      case "$VS_NVR_AIDETECT_IMAGE" in
        *@sha256:*) ;;
        *) warn "Main image is digest-pinned but the sidecar image is a mutable tag ($VS_NVR_AIDETECT_IMAGE). Pin BOTH from the same release (--aidetect-image ...@sha256:) to avoid a mismatched bundle." ;;
      esac
    fi
    case "$VS_NVR_MEDIADC_IMAGE" in
      *@sha256:*) ;;
      *) warn "Main image is digest-pinned but the media-plane sidecar image is a mutable tag ($VS_NVR_MEDIADC_IMAGE). Pin it from the same release (VS_NVR_MEDIADC_IMAGE=...@sha256:)." ;;
    esac ;;
esac

# resolve_repo_digest <image-ref> <repo-digests> — the canonical repo@sha256 ref
# cosign verifies, picked from the SAME inspect that yields the run identity
# (passed in, not re-read). If <image-ref> is already digest-pinned, use it;
# otherwise select the entry whose repository matches by EXACT prefix (not a
# substring), rejecting zero/ambiguous.
resolve_repo_digest() {
  local image_ref="$1" digests="$2"
  case "$image_ref" in
    *@sha256:*) printf '%s' "$image_ref"; return 0 ;;
  esac
  local repo last d match="" count=0
  repo="${image_ref%@*}"
  last="${repo##*/}"
  # Strip a tag only when the colon is in the last path segment, so a registry
  # port (host:5000/ns/image) is not mistaken for a tag.
  case "$last" in *:*) repo="${repo%:*}" ;; esac
  for d in $digests; do
    case "$d" in "${repo}@sha256:"*) match="$d"; count=$((count + 1)) ;; esac
  done
  [ "$count" = 1 ] || return 1
  printf '%s' "$match"
}

# verify_image <image-ref> <repo-digests> — enforce the image signature unless
# --no-verify. Fails CLOSED; the bypass warns loudly so an unverified install is
# never silent. The digest verified is resolved from the caller's single inspect,
# so it is bound to the same image that create/tag runs.
verify_image() {
  local image_ref="$1" repo_digests="$2"
  # The download is done; the rest of the step shows no byte count.
  DL_RX=""
  if [ "$NO_VERIFY" = 1 ]; then
    warn "Signature verification DISABLED via --no-verify — trusting $image_ref UNVERIFIED."
    return 0
  fi
  local ref
  ref="$(resolve_repo_digest "$image_ref" "$repo_digests")" || abort "Could not resolve a unique repo@digest for $image_ref to verify."
  status_note "checking its signature"
  docker run --rm "$COSIGN_IMAGE" verify \
    --certificate-identity-regexp "$COSIGN_IDENTITY_REGEXP" \
    --certificate-oidc-issuer "$COSIGN_OIDC_ISSUER" "$ref" >/dev/null \
    || abort "Signature verification FAILED for $ref — refusing to install."
  echo "Verified the signature of $ref"
  status_note ""
}

# pull_image <image-ref> — pull and verify it; PULLED_ID is its image ID. ONE
# inspect binds the run identity and the verified digest to the SAME image, so a
# concurrent pull can't retarget the tag between verify and create/tag; everything
# downstream (verify, create, extract, retag) uses that ID.
pull_image() {
  local info
  download_size "$1"
  docker pull "$1" || abort "Failed to pull $1."
  info="$(docker inspect -f '{{.Id}}|{{range .RepoDigests}}{{.}} {{end}}' "$1" 2>/dev/null)" || info=""
  PULLED_ID="${info%%|*}"
  [ -n "$PULLED_ID" ] || abort "Could not resolve the pulled image ID for $1."
  verify_image "$1" "${info#*|}"
}

# ── Pull + verify + extract + validate the stack files BEFORE any host mutation ──
# Before the fstab/parent-bind changes, so a bad image aborts having touched nothing
# on the host — only Docker's local image/tag state, which is benign and reversible.
COSIGN_PRESENT=0
docker image inspect "$COSIGN_IMAGE" >/dev/null 2>&1 && COSIGN_PRESENT=1
step "Downloading VS NVR"
pull_image "$VS_NVR_IMAGE"
IMAGE_ID="$PULLED_ID"
EXTRACT_DIR="$(mktemp -d)"
cid=""
# Trap set before `docker create` so even a failed create cleans up the temp dir.
cleanup_extract() {
  [ -n "${cid:-}" ] && docker rm -f "$cid" >/dev/null 2>&1 || true
  rm -rf "${EXTRACT_DIR:-}" "${HELPER_DIR:-}" 2>/dev/null || true
  return 0
}
trap 'rc=$?; cleanup_extract; ui_finish $rc' EXIT
cid="$(docker create "$IMAGE_ID")" || abort "Could not create a temporary container to extract the stack files."
docker cp "$cid:/app/docker-compose.yml" "$EXTRACT_DIR/docker-compose.yml" || abort "Could not extract docker-compose.yml — not a valid VS NVR image?"
docker cp "$cid:/app/attest-mount.sh"    "$EXTRACT_DIR/attest-mount.sh"    || abort "Could not extract attest-mount.sh — not a valid VS NVR image?"
docker cp "$cid:/app/vs-nvr.service"     "$EXTRACT_DIR/vs-nvr.service"     || abort "Could not extract vs-nvr.service — not a valid VS NVR image?"
docker cp "$cid:/app/uninstall.sh"       "$EXTRACT_DIR/uninstall.sh"       || abort "Could not extract uninstall.sh — not a valid VS NVR image?"
docker cp "$cid:/app/factory-reset.sh"   "$EXTRACT_DIR/factory-reset.sh"   || abort "Could not extract factory-reset.sh — not a valid VS NVR image?"
docker cp "$cid:/app/mediadc-egress-firewall.sh" "$EXTRACT_DIR/mediadc-egress-firewall.sh" || abort "Could not extract mediadc-egress-firewall.sh — not a valid VS NVR image?"
docker cp "$cid:/app/array-start.sh"     "$EXTRACT_DIR/array-start.sh"     || abort "Could not extract array-start.sh — not a valid VS NVR image?"
docker rm -f "$cid" >/dev/null 2>&1 || true
cid=""
# The retag below aims the compose reference at this image, so the vs-nvr service
# must actually resolve to that reference. Resolve it structurally (not a raw
# substring, which a comment or another service could satisfy) — else a rogue
# --image could run a different image than the one we pulled and validated.
svc_image="$(docker compose -f "$EXTRACT_DIR/docker-compose.yml" config --images vs-nvr 2>/dev/null)" || svc_image=""
[ "$svc_image" = "$COMPOSE_IMAGE_REF" ] || \
  abort "The image's compose runs service vs-nvr from '${svc_image:-<unresolved>}', not $COMPOSE_IMAGE_REF — refusing (unexpected image)."
log "Downloaded VS NVR"

# ── Choosing the recording drive, with the RAID helper from that image ──
case "$DRIVE_STEP" in
  resume)
    step "Checking the drives an earlier install started setting up"
    scan_disks
    plan_resolve
    if [ -n "$CREATE_ARRAY" ]; then resolve_drive_args "$CREATE_ARRAY"; plan_match_args --create-array; fi
    if [ -n "$FORMAT_DRIVE" ]; then resolve_drive_args "$FORMAT_DRIVE"; plan_match_args --format-drive; fi
    # No preflight: the drives carry the plan's own signatures.
    [ "$PLAN_ACTION" != array ] || ensure_mdadm noask
    if [ "$PLAN_ACTION" = array ]; then
      log "Finishing the recording array an earlier install started (RAID $PLAN_LEVEL on drives $(for id in "${PLAN_IDS[@]}"; do printf '%s ' "${id%%,*}"; done))"
    else
      log "Finishing the recording drive an earlier install started formatting (serial ${PLAN_IDS[0]%%,*})"
    fi
    MOUNT_PLAN=setup
    ;;
  create_array)
    step "Checking the drives for the recording array"
    scan_disks
    resolve_drive_args "$CREATE_ARRAY"
    PLAN_IDX=(); for a in "${DRIVE_ARGS[@]}"; do PLAN_IDX+=("${a##*=}"); done
    drives_eligible "${PLAN_IDX[@]}"
    PLAN_ACTION=array; PLAN_IDS=(); for i in "${PLAN_IDX[@]}"; do PLAN_IDS+=("$(disk_id "$i")"); done
    array_sizes "${PLAN_IDX[@]}" || setup_refused
    PLAN_LEVEL="$HELPER_LEVEL"
    ensure_mdadm noask
    MOUNT_PLAN=setup
    log "Will build the recording array ($ARRAY_SUMMARY) after the downloads"
    [ -z "$ARRAY_MIXED_NOTE" ] || warn "$ARRAY_MIXED_NOTE"
    ;;
  format_drive)
    # The USB stick's single drive (setup-nvr.sh): formatted by the helper with
    # the installer's single-drive rules (no USB), the flag being the consent.
    step "Checking the recording drive"
    scan_disks
    resolve_drive_args "$FORMAT_DRIVE"
    drives_eligible "${DRIVE_ARGS[0]##*=}"
    PLAN_ACTION=single_fixed; PLAN_LEVEL=single; PLAN_IDS=("$(disk_id "${DRIVE_ARGS[0]##*=}")")
    setup_preflight single_fixed --drive "${PLAN_IDS[0]}" || setup_refused
    MOUNT_PLAN=setup
    log "Will format $FORMAT_DRIVE (XFS) after the downloads"
    ;;
  picker)
    step "Choosing the recording drive"
    pick_recording_drive
    MOUNT_PLAN=mount
    if [ -n "$UNBOUND" ]; then
      MOUNT_PLAN=none
      log "No recording drive: choose one in the web app after installing"
    elif [ -n "$ARRAY_PICKED" ]; then
      ensure_mdadm ask
      MOUNT_PLAN=setup
      log "Will build the recording array after the downloads"
    else
      case "$RESERVE" in
        new)  log "Will reserve $RESERVE_GB GB on the system disk after the downloads" ;;
        kept) log "Will record to the kept space on the system disk after the downloads" ;;
        *)    log "Will mount $SELECTED_DEV at $MOUNT_PATH after the downloads" ;;
      esac
    fi
    ;;
esac

# ── Pull + verify the AI-detection sidecar (tagged after the quiesce below) ──
# amd64-only; pulled/verified/retagged exactly like the main image so the bundle is
# pinned coherently, then compose create (--pull never) finds it locally. The
# COMPOSE_PROFILES line written into .env below is what actually brings it up.
if [ "$AIDETECT_ENABLED" = 1 ]; then
  step "Downloading the AI-detection sidecar"
  pull_image "$VS_NVR_AIDETECT_IMAGE"
  AIDETECT_IMAGE_ID="$PULLED_ID"
  log "Downloaded the AI-detection sidecar"
fi

# ── Pull + verify the media-plane sidecar ──────────────────────────
# Not optional: it is the only transport for remote playback, so a failed pull
# aborts the install rather than shipping a box that cannot serve footage remotely.
step "Downloading the media sidecar"
pull_image "$VS_NVR_MEDIADC_IMAGE"
MEDIADC_IMAGE_ID="$PULLED_ID"
# Only the install checks signatures, so the checker it pulled goes again.
[ "$COSIGN_PRESENT" = 1 ] || docker image rm "$COSIGN_IMAGE" >/dev/null 2>&1 || true
log "Downloaded the media sidecar"

# ── Quiesce a running install before touching it (re-run only) ─────
# The in-app update and reset helpers run their own `docker compose` against this
# stack; two concurrent recreates collide on compose's temporary container names
# and leave the stack half-renamed. Let any helper finish, then stop the stack so
# the NVR cannot launch another one until the final restart below.
HELPERS="vs-nvr-update-helper vs-nvr-reset-helper"
running_helper() { # echo the first running helper; status 2 on a daemon error
  local names h
  names="$(docker ps --format '{{.Names}}')" || return 2
  for h in $HELPERS; do
    if printf '%s\n' "$names" | grep -qxF "$h"; then printf '%s' "$h"; return 0; fi
  done
}
wait_for_helpers() { # 0 once none runs, 1 after 15 minutes, 2 on a daemon error
  local helper waited=0
  while :; do
    helper="$(running_helper)" || return 2
    [ -n "$helper" ] || return 0
    [ "$waited" -ge 900 ] && return 1
    [ "$waited" -eq 0 ] && log "Waiting for the in-progress $helper to finish…"
    sleep 5; waited=$((waited + 5))
  done
}
HELPER_CHECK_FAILED="Could not list Docker containers to check for an in-progress update (Docker daemon error)."
check_helpers() { # abort unless no helper is running (waiting for one first)
  local rc=0
  wait_for_helpers || rc=$?
  [ "$rc" -ne 2 ] || abort "$HELPER_CHECK_FAILED"
  [ "$rc" -eq 0 ] || abort "An in-app update or reset is still running after 15 minutes; let it finish, then re-run."
}
# refuse_unfinished_setup — an unfinished recording drive setup holds a re-run,
# as it holds an update (docs/drive-setup.md, Refusals): read with this image's
# binary, which knows every kind; a record it can't read stops the re-run too.
refuse_unfinished_setup() {
  local vols hold
  vols="$(docker volume ls --format '{{.Name}}')" || abort "Could not list Docker volumes to check for a recording drive setup (Docker daemon error)."
  printf '%s\n' "$vols" | grep -qxF vs-nvr_vs-nvr-data || return 0
  hold="$(docker run --rm -v vs-nvr_vs-nvr-data:/app/data:ro --network none --entrypoint /app/vs-nvr "$IMAGE_ID" --operation-hold)" ||
    abort "Could not read the recording drive operation. Not re-running."
  [ "$hold" != setup ] || abort "A recording drive setup is unfinished. Finish or abandon it under Settings > Recording, then re-run."
}
STACK_STOPPED=false
restart_stack() { # EXIT hook: never leave a stopped install down after an abort
  [ "$STACK_STOPPED" = true ] || return 0
  STACK_STOPPED=false
  # A helper that slipped in may bring the stack back or fail first; start after it,
  # and leave the start to the operator if its state can't be confirmed.
  if ! wait_for_helpers; then
    warn "Install did not finish, and an in-app update or reset may still be running. Once it is done, run: sudo systemctl start vs-nvr"
    return 0
  fi
  warn "Install did not finish; starting the stack again."
  systemctl start vs-nvr.service || warn "Could not start it. Run: sudo systemctl start vs-nvr"
}
# A reservation this run made but never recorded in the manifest goes again.
discard_new_image() {
  [ -n "$NEW_IMAGE" ] || return 0
  if [ -n "$(losetup -j "$NEW_IMAGE" 2>/dev/null)" ] && ! umount "$MOUNT_PATH" 2>/dev/null && mountpoint -q "$MOUNT_PATH"; then
    warn "Left $NEW_IMAGE in place: it is still mounted at $MOUNT_PATH. Unmount that, then delete the file."
    return 0
  fi
  rm -f "$NEW_IMAGE"
  rmdir "${NEW_IMAGE%/*}" 2>/dev/null || true
}
trap 'rc=$?; cleanup_extract; restart_stack; discard_new_image; ui_finish $rc' EXIT
if [ "$RERUN" = true ]; then
  step "Stopping the running stack"
  check_helpers
  STACK_STOPPED=true
  systemctl stop vs-nvr.service
  (cd "$INSTALL_DIR" && docker compose --env-file .env stop)
  helper="$(running_helper)" || abort "$HELPER_CHECK_FAILED"
  [ -z "$helper" ] || abort "An in-app update or reset started while stopping the stack; let it finish, then re-run."
  log "Stack stopped"
  # Once the stack is down, so no setup can start.
  refuse_unfinished_setup
fi

# Tag only now: an update helper retags these same names, so tagging before the
# quiesce could let one that finished in between swap the images under us.
docker tag "$IMAGE_ID" "$COMPOSE_IMAGE_REF"
if [ "$AIDETECT_ENABLED" = 1 ]; then docker tag "$AIDETECT_IMAGE_ID" "$COMPOSE_AIDETECT_IMAGE_REF"; fi
docker tag "$MEDIADC_IMAGE_ID" "$COMPOSE_MEDIADC_IMAGE_REF"

# ── Recording-parent rshared bind (for live drive recovery) ────────
# Bind the PARENT with rshared so a drive remount propagates into the running
# container. systemd already makes / shared and children inherit it, so a
# self-bind onto an already-shared parent double-mounts — self-bind only when the
# propagation is missing, and otherwise drop a self-bind line the manifest shows
# this install did not create and restore one it did.
bind_recording_parent() {
  step "Preparing $RECORDING_PATH for drive recovery"
  mkdir -p "$MOUNT_PATH"
  local FSTAB_LINE="$RECORDING_PATH $RECORDING_PATH none bind,rshared 0 0"
  if findmnt -no PROPAGATION --target "$RECORDING_PATH" 2>/dev/null | grep -q shared; then
    if ! grep -qxF "$FSTAB_LINE" /etc/fstab 2>/dev/null; then
      if manifest_has "CREATED_SELFBIND=$RECORDING_PATH"; then
        # An older installer's re-run dropped our line while our self-bind kept the
        # path shared; without it the next boot is private.
        array_append /etc/fstab "$FSTAB_LINE"
        manifest_claim "FSTAB_LINE=$FSTAB_LINE"
        log "Restored the installer's self-bind of $RECORDING_PATH to /etc/fstab"
      else
        log "$RECORDING_PATH already propagates shared"
      fi
    elif manifest_has "CREATED_SELFBIND=$RECORDING_PATH"; then
      # After a reboot our own self-bind is what makes it shared; dropping it would
      # leave the next boot private.
      log "$RECORDING_PATH propagates shared through the installer's self-bind"
    elif [ "$RERUN" = true ] && [ ! -f "$MANIFEST_FILE" ]; then
      # With no manifest a re-run can't tell whether its own self-bind is what
      # makes the parent shared, and dropping it would leave the next boot private.
      log "Kept the self-bind of $RECORDING_PATH in /etc/fstab (no install manifest records who made it)"
    else
      # awk (not grep -v): filtering out every line still exits 0, while a real read
      # error exits non-zero so the && skips mv and never truncates fstab.
      awk -v drop="$FSTAB_LINE" '$0 != drop' /etc/fstab > /etc/fstab.vsnvr.tmp && mv /etc/fstab.vsnvr.tmp /etc/fstab
      log "Removed a stale self-bind of $RECORDING_PATH (parent already propagates shared)"
    fi
  elif mountpoint -q "$RECORDING_PATH"; then
    # The parent is itself a separate mount and does not propagate shared. rshared
    # cannot be persisted for it without editing the user's own fstab entry (which
    # the non-destructive contract forbids), and a self-bind line would collide with
    # that mount at boot. Refuse rather than write a fstab entry that breaks boot.
    abort "$RECORDING_PATH is itself a separate mounted filesystem that does not propagate shared. Mount the recording drive under a plain directory (e.g. $RECORDING_MOUNT_DEFAULT), not nested under another mount, then re-run."
  else
    mount --bind "$RECORDING_PATH" "$RECORDING_PATH"
    if ! mount --make-rshared "$RECORDING_PATH"; then
      umount "$RECORDING_PATH" || abort "Could not make $RECORDING_PATH propagate shared, and the installer's bind of it is still mounted. Run 'umount $RECORDING_PATH' once nothing is using it, then re-run."
      abort "Could not make $RECORDING_PATH propagate shared."
    fi
    # The installer created this self-bind, so uninstall.sh may remove it (the
    # "already shared" branch above creates nothing and records nothing). Record the
    # fstab line ONLY when we append it, so a pre-existing identical line is never
    # claimed for removal. Both are recorded before the append, so a run cut short
    # leaves a recorded self-bind whose line a re-run restores.
    manifest_claim "CREATED_SELFBIND=$RECORDING_PATH"
    if ! grep -qxF "$FSTAB_LINE" /etc/fstab 2>/dev/null; then
      manifest_claim "FSTAB_LINE=$FSTAB_LINE"
      printf '%s\n' "$FSTAB_LINE" >> /etc/fstab
    fi
    log "Established rshared self-bind on $RECORDING_PATH (persisted to /etc/fstab)"
  fi
}
bind_recording_parent

# ── Mount the selected recording drive ─────────────────────────────
# Deferred to here on purpose: the image is pulled + validated above, so a bad
# image aborts before we mount anything or touch /etc/fstab.
if [ "$MOUNT_PLAN" = setup ]; then
  # The helper takes the maintenance lock for each step and checks the drives
  # again under it, by identity, right before anything is written.
  provision
elif [ "$MOUNT_PLAN" = mount ]; then
  MOUNT_OWNER_OPTS=""
  if [ "$RESERVE" = new ]; then
    step "Reserving $RESERVE_GB GB for recordings"
    [ "$(reserve_max_gb 0)" -ge "$RESERVE_GB" ] || abort "The system disk no longer has room to reserve $RESERVE_GB GB and still leave space free. Re-run and pick a smaller size."
    [ ! -e "$RESERVE_IMAGE" ] || abort "$RESERVE_IMAGE appeared during the install. Move it away, then re-run."
    install -d -m 0700 "${RESERVE_IMAGE%/*}"
    NEW_IMAGE="$RESERVE_IMAGE"
    (umask 077; : > "$RESERVE_IMAGE")
    # On btrfs: no copy-on-write, so overwriting old footage stays in the reserved space.
    chattr +C "$RESERVE_IMAGE" 2>/dev/null || true
    fallocate -l "${RESERVE_GB}G" "$RESERVE_IMAGE" || abort "Could not reserve $RESERVE_GB GB in $RESERVE_IMAGE."
    # Discarding free blocks, or zeroing inode tables and the journal lazily after
    # mounting, would punch holes in the file and give that space back.
    mkfs.ext4 -q -F -m 0 -E nodiscard,lazy_itable_init=0,lazy_journal_init=0 -L vs-nvr-rec "$RESERVE_IMAGE" || abort "Could not format $RESERVE_IMAGE."
    [ $(($(stat -c '%b * %B' "$RESERVE_IMAGE"))) -ge $((RESERVE_GB << 30)) ] ||
      abort "The system disk's filesystem can't reserve space ($RESERVE_IMAGE came out sparse). Record to a drive instead."
    log "Reserved $RESERVE_GB GB in $RESERVE_IMAGE"
  elif [ "$RESERVE" = kept ]; then
    step "Mounting the kept recording space"
  else
    step "Mounting the recording drive"
  fi
  mkdir -p "$MOUNT_PATH"
  if [ -n "$RESERVE" ]; then
    SELECTED_UUID="$(blkid -o value -s UUID "$RESERVE_IMAGE" 2>/dev/null || true)"
    [ -n "$SELECTED_UUID" ] || abort "Could not read the filesystem UUID of $RESERVE_IMAGE."
    mount -o loop "$RESERVE_IMAGE" "$MOUNT_PATH" || abort "Failed to mount $RESERVE_IMAGE at $MOUNT_PATH."
    # lsblk reads the new loop device's UUID from udev.
    udevadm settle 2>/dev/null || true
  else
    # These filesystems have no Unix ownership; the mount sets it, for the app's uid.
    case "$SELECTED_FSTYPE" in vfat|exfat|ntfs|ntfs3) MOUNT_OWNER_OPTS="uid=65531,gid=65531" ;; esac
    mount -U "$SELECTED_UUID" ${MOUNT_OWNER_OPTS:+-o "$MOUNT_OWNER_OPTS"} "$MOUNT_PATH" || abort "Failed to mount $SELECTED_DEV (UUID=$SELECTED_UUID) at $MOUNT_PATH."
  fi
  # Past this point the drive IS mounted; a failed check unmounts it before aborting,
  # so a botched install never leaves a half-mounted target behind.
  abort_unmount() { umount "$MOUNT_PATH" 2>/dev/null || warn "Could not unmount $MOUNT_PATH during rollback — unmount it manually."; abort "$1"; }
  findmnt --mountpoint "$MOUNT_PATH" >/dev/null 2>&1 || abort_unmount "$MOUNT_PATH did not become a mountpoint after mount — aborting."
  # Verify the mounted source is the drive we picked (by UUID), not just "something
  # is mounted here", then confirm the recorder can actually write to it.
  mounted_src="$(findmnt -no SOURCE --mountpoint "$MOUNT_PATH" 2>/dev/null || true)"
  mounted_uuid="$(lsblk -dprno UUID "$mounted_src" 2>/dev/null || true)"
  [ "$mounted_uuid" = "$SELECTED_UUID" ] || abort_unmount "Mounted filesystem at $MOUNT_PATH is UUID='${mounted_uuid:-?}', expected $SELECTED_UUID — aborting."
  # Atomic, randomly-named probe (mktemp uses O_EXCL) so a pre-planted symlink on the
  # drive cannot trick root into truncating an arbitrary host file.
  probe="$(mktemp "$MOUNT_PATH/.vsnvr-write-test.XXXXXX" 2>/dev/null)" || abort_unmount "$MOUNT_PATH is not writable — the recorder needs write access. Check the filesystem and permissions."
  rm -f -- "$probe" 2>/dev/null || true
  # Record that the installer mounted this drive, so uninstall.sh may unmount it.
  # An operator-supplied (already-mounted) drive never reaches here, so uninstall
  # leaves it mounted. MOUNT_UUID is this drive's stable identity — uninstall uses
  # it to tell a swapped drive from this one before unmounting or clearing markers.
  manifest_record_once "CREATED_MOUNT=$MOUNT_PATH"
  manifest_record_once "MOUNT_UUID=$SELECTED_UUID"
  if [ -n "$RESERVE" ]; then
    manifest_add "CREATED_IMAGE=$RESERVE_IMAGE"
    NEW_IMAGE=""
    # X-fstrim.notrim: the weekly fstrim would otherwise hand the reserved free
    # blocks back to the system disk.
    FSTAB_MOUNT_LINE="$RESERVE_IMAGE $MOUNT_PATH ext4 loop,nofail,X-fstrim.notrim,$VSNVR_FSTAB_OWN_MARK 0 0"
  else
    # Persist by UUID (kernel device name is irrelevant). nofail + a bounded
    # device-timeout so an absent drive never blocks boot (attest-mount fails closed).
    # An existing array gets an array's timeout: it may start degraded about 35 s
    # into boot.
    # XFS has no boot-time fsck (fsck.xfs does nothing), so its pass is 0.
    fsck_pass=2; [ "$SELECTED_FSTYPE" != xfs ] || fsck_pass=0
    fstab_opts="$VSNVR_FSTAB_OPTS"; if mounted_md >/dev/null; then fstab_opts="$ARRAY_FSTAB_OPTS"; fi
    FSTAB_MOUNT_LINE="UUID=$SELECTED_UUID $MOUNT_PATH $SELECTED_FSTYPE $fstab_opts${MOUNT_OWNER_OPTS:+,$MOUNT_OWNER_OPTS} 0 $fsck_pass"
  fi
  if grep -qxF "$FSTAB_MOUNT_LINE" /etc/fstab 2>/dev/null; then
    log "Mounted $SELECTED_DEV at $MOUNT_PATH (fstab entry already present)"
  elif printf '%s\n' "$FSTAB_MOUNT_LINE" >> /etc/fstab; then
    manifest_add "FSTAB_LINE=$FSTAB_MOUNT_LINE"
    log "Mounted $SELECTED_DEV at $MOUNT_PATH and persisted it to /etc/fstab"
  else
    warn "Mounted $SELECTED_DEV at $MOUNT_PATH, but could NOT persist to /etc/fstab — it will not auto-mount on reboot. Add manually: $FSTAB_MOUNT_LINE"
  fi
elif [ "$MOUNT_PLAN" = adopt ]; then
  # Re-claim a prior VS NVR mount at the SAME commit point a freshly-created mount is
  # recorded (after image validation). No mount/fstab mutation: the drive is already
  # mounted and its fstab line already exists — we only record ownership so uninstall
  # reverses it.
  step "Adopting the existing recording mount"
  manifest_record_once "CREATED_MOUNT=$MOUNT_PATH"
  manifest_record_once "MOUNT_UUID=$ADOPT_UUID"
  manifest_record_once "FSTAB_LINE=$ADOPT_FSTAB_LINE"
  log "Recorded the existing $MOUNT_PATH mount as installer-owned (uninstall will reverse it)"
fi
if [ "$RERUN" = false ] && [ "$MOUNT_PLAN" != setup ]; then adopt_array_boot; fi
# With no drive, an apt host gets mdadm now, so an array chosen in the web app
# later assembles at boot before the app runs (docs/drive-setup.md, Installer and
# USB stick).
if [ "$RERUN" = false ] && [ -n "$UNBOUND" ]; then ensure_mdadm warn; fi

# ── Recover a drive that is unplugged and plugged back in ──────────
# On a yank the NVR still holds files open, so systemd's umount of the dead drive
# fails busy, and a nofail fstab mount is only started at boot: the reconnected
# drive was never mounted. Lazy unmount detaches the dead filesystem at once; the
# drive's device unit wanting the mount mounts it again (after fsck) when it
# reappears. Only for a mounted drive the manifest owns (picker, adopted,
# setup-nvr.sh, or the RAID helper in an earlier run: its config step writes the
# same two files, so a drive it set up in this one has them), and rewritten
# on a rerun so an existing install gets it too, but not for reserved space,
# which can't be unplugged. uninstall.sh removes both drop-ins with the mount.
if [ "$MOUNT_PLAN" != setup ] && grep -qxF "CREATED_MOUNT=$MOUNT_PATH" "$MANIFEST_FILE" 2>/dev/null &&
  ! grep -q '^CREATED_IMAGE=' "$MANIFEST_FILE" && findmnt --mountpoint "$MOUNT_PATH" >/dev/null 2>&1; then
  replug_uuid="$(lsblk -dprno UUID "$(findmnt -no SOURCE --mountpoint "$MOUNT_PATH")" 2>/dev/null || true)"
  mount_unit="$(systemd-escape --path --suffix=mount "$MOUNT_PATH")"
  mount_dropin="/etc/systemd/system/$mount_unit.d"
  device_dropin="/etc/systemd/system/$(systemd-escape --path --suffix=device "/dev/disk/by-uuid/$replug_uuid").d"
  if [ -n "$replug_uuid" ] && mkdir -p "$mount_dropin" "$device_dropin" &&
    printf '[Mount]\nLazyUnmount=yes\n' > "$mount_dropin/vs-nvr.conf" &&
    printf '[Unit]\nWants=%s\n' "$mount_unit" > "$device_dropin/vs-nvr.conf"; then
    log "A reconnected recording drive will be mounted again automatically"
  else
    warn "Could not set up automatic remounting; a recording drive that is unplugged and reconnected will need a reboot."
  fi
fi

# ── Install the validated stack files (extracted + checked above) ──
step "Installing VS NVR into $INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
manifest_start
cp "$EXTRACT_DIR/docker-compose.yml" "$INSTALL_DIR/docker-compose.yml"
cp "$EXTRACT_DIR/attest-mount.sh"    "$INSTALL_DIR/attest-mount.sh"
# Host lifecycle helpers, extracted from the image so the appliance can be reset
# or removed later with no network access and no second script to trust.
cp "$EXTRACT_DIR/uninstall.sh"       "$INSTALL_DIR/uninstall.sh"
cp "$EXTRACT_DIR/factory-reset.sh"   "$INSTALL_DIR/factory-reset.sh"
# Egress firewall for the isolated mediadc sidecar bridge; vs-nvr.service applies it
# via ExecStartPost (a no-op until Docker has created the bridge).
cp "$EXTRACT_DIR/mediadc-egress-firewall.sh" "$INSTALL_DIR/mediadc-egress-firewall.sh"
# Started by vs-nvr-array.service at boot when the recording drive is an array.
cp "$EXTRACT_DIR/array-start.sh"     "$INSTALL_DIR/array-start.sh"
chmod +x "$INSTALL_DIR/attest-mount.sh" "$INSTALL_DIR/uninstall.sh" "$INSTALL_DIR/factory-reset.sh" "$INSTALL_DIR/mediadc-egress-firewall.sh" "$INSTALL_DIR/array-start.sh"
cp "$EXTRACT_DIR/vs-nvr.service"     /etc/systemd/system/vs-nvr.service
systemctl daemon-reload
# Holds the VS hardware key of a recorder VS sold, bound read-only into the
# container. An existing key is never touched; uninstall.sh keeps one.
install -d -m 0755 "$INSTALL_DIR/vs-hardware"

# ── .env ───────────────────────────────────────────────────────────
# Minimal by design. No SITE_MANAGER_URL (compiled in) and NEVER
# RECORDING_VOLUME_ATTESTED (see docker-compose.yml).

if [ "$RERUN" = false ]; then
  cat > "$INSTALL_DIR/.env" <<EOF
# Parent bound into the container as /mnt (rshared); the recording drive mounts
# beneath it at /mnt/recordings. Never add RECORDING_VOLUME_ATTESTED here: it is
# recomputed on every start (see docker-compose.yml).
RECORDING_PATH=$RECORDING_PATH
HOST_COMPOSE_DIR=$INSTALL_DIR
UPDATE_URL=${UPDATE_URL_ARG:-$UPDATE_URL_DEFAULT}
EOF
  if has_intel_gpu; then
    # Lets AI decode and detection use the GPU (Settings > Hardware turns it off).
    printf '\n# GPU passthrough for AI decode and detection.\nAIDETECT_DRI_DEVICE=/dev/dri\n' >> "$INSTALL_DIR/.env"
  fi
  if [ "$AIDETECT_ENABLED" = 1 ]; then
    # Activates the aidetect compose profile for every stack command that passes
    # --env-file .env (systemd unit, updater) and for `docker compose` run from
    # this dir (install create). Removing this line + restart disables the sidecar.
    printf '\n# AI-detection sidecar (auto-on). Remove to disable, then restart.\nCOMPOSE_PROFILES=aidetect\n' >> "$INSTALL_DIR/.env"
  fi
  log "Wrote $INSTALL_DIR/.env"
else
  # Preserve the operator's .env; only update the update URL if asked.
  if [ -n "$UPDATE_URL_ARG" ]; then
    # Delete any existing UPDATE_URL line(s), then append via printf. The sed
    # pattern holds no user input; the value goes through printf, so a URL with
    # sed-significant chars (& | \) cannot corrupt the rewrite.
    sed -i '/^[[:space:]]*UPDATE_URL[[:space:]]*=/d' "$INSTALL_DIR/.env"
    printf 'UPDATE_URL=%s\n' "$UPDATE_URL_ARG" >> "$INSTALL_DIR/.env"
  fi
  log "Preserved existing $INSTALL_DIR/.env"
fi
# Docker can't create the media sidecar's IPv6 network on a kernel booted without
# IPv6, and the whole stack would fail to start.
if [ ! -d /proc/sys/net/ipv6 ] && [ -z "$(env_value MEDIA_DC_IPV6 "$INSTALL_DIR/.env")" ]; then
  printf '\n# This kernel has no IPv6, so the media sidecar network is IPv4 only.\nMEDIA_DC_IPV6=false\n' >> "$INSTALL_DIR/.env"
fi
host_tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
if [ -n "$host_tz" ] && [ -z "$(env_value HOST_TIME_ZONE "$INSTALL_DIR/.env")" ]; then
  printf '\n# Used until a time zone is chosen in Settings.\nHOST_TIME_ZONE=%s\n' "$host_tz" >> "$INSTALL_DIR/.env"
fi

# ── config.json (Tier-1 user values); recording_dir omitted so the compose
# RECORDING_DIR=/mnt/recordings override stays in force. Seeded once; preserved
# on re-run. ──────────────────────────────────────────────────────────
if [ ! -f "$INSTALL_DIR/config.json" ]; then
  cat > "$INSTALL_DIR/config.json" <<EOF
{
  "max_storage_gb": $MAX_STORAGE_GB,
  "recording_retention_days": $RETENTION_DAYS
}
EOF
  log "Wrote $INSTALL_DIR/config.json"
fi

# ── Seed config into the data volume before first start ────────────
# The image is already pulled and retagged above, so compose create uses exactly
# that image (no second `docker compose pull` that could fetch a newer :latest).
# The entrypoint writes its default config only when /app/data/config.json is
# absent, so create the container (which creates the volume) and seed only if unset.
step "Creating the containers"
(
  cd "$INSTALL_DIR"
  # --pull never: the image is already pulled + retagged above, so create must use
  # that exact local image and never re-pull (which a future pull_policy could).
  docker compose create --pull never
  probe="$(mktemp)"
  if ! docker compose cp vs-nvr:/app/data/config.json "$probe" >/dev/null 2>&1; then
    docker compose cp config.json vs-nvr:/app/data/config.json
    echo "seeded config.json into the data volume"
  fi
  rm -f "$probe"
)

# ── Host clock: recordings are stamped with it ─────────────────────
# vs-nvr.service waits up to 90s for network time at each start. A hardware clock
# kept in local time boots hours off, so offer to keep it in UTC — only once
# synced, because the switch writes the current system time into it.
CLOCK_SYNCED=false
if [ -e /run/systemd/timesync/synchronized ] || [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ]; then
  CLOCK_SYNCED=true
else
  warn "The system clock is not synchronized to network time. Recordings are stamped with this box's clock, and each start waits up to 90s for sync. Enable it with: sudo timedatectl set-ntp true"
fi
if [ "$(timedatectl show -p LocalRTC --value 2>/dev/null)" = yes ]; then
  if [ "$CLOCK_SYNCED" = true ] && [ "$TTY_OK" = 1 ]; then
    if ask_yesno "This box keeps its hardware clock in local time, so it boots with the wrong time until network sync corrects it. Keep it in UTC instead? Answer no if it dual-boots Windows. [y/N] "; then
      if timedatectl set-local-rtc 0; then
        log "Hardware clock now kept in UTC"
      else
        warn "Could not switch the hardware clock to UTC. Run: sudo timedatectl set-local-rtc 0"
      fi
    else
      warn "Hardware clock left in local time. Each boot waits up to 90s for network time before recording."
    fi
  else
    warn "The hardware clock is kept in local time, so this box boots with the wrong time. Once the clock is correct, fix it with: sudo timedatectl set-local-rtc 0"
  fi
fi

# ── Hand the lifecycle to systemd ──────────────────────────────────
# restart (not enable --now): on a re-run the oneshot+RemainAfterExit unit is
# already active, so `enable --now` would no-op and ExecStart would never re-run.
# ExecStartPre runs attest-mount.sh before the stack binds, so a drive-missing
# start comes up unbound rather than binding the OS disk.
step "Starting VS NVR"
systemctl enable vs-nvr.service
systemctl restart vs-nvr.service
STACK_STOPPED=false
log "vs-nvr.service enabled and started"

# ── Report: server liveness and recording-volume readiness, separately ──
# curl is only needed for this end-of-run report, not for the install itself, so a
# missing curl degrades the report rather than aborting.
LIVE=false
if command -v curl >/dev/null 2>&1; then
  status_note "waiting for it to answer"
  echo "Waiting up to a minute for http://localhost:8080/api/health"
  health_deadline=$((SECONDS + 60))
  while [ "$SECONDS" -lt "$health_deadline" ]; do
    if curl -sf --max-time 5 http://localhost:8080/api/health >/dev/null 2>&1; then LIVE=true; break; fi
    sleep 2
  done
  status_note ""
else
  warn "curl not found — skipping the liveness check; verify manually at http://localhost:8080"
fi
if [ "$LIVE" = true ]; then
  log "Server is up (http://localhost:8080)"
else
  warn "Server did not answer /api/health yet — check: docker compose -f $INSTALL_DIR/docker-compose.yml logs -f"
fi

# Recording-volume readiness is best-effort from THIS container start's logs (the
# gate snapshot API needs an authenticated capability we do not have at install).
# Scope to the current start so a prior container's 'ready' is never reported as now.
started_at="$(docker inspect -f '{{.State.StartedAt}}' vs-nvr 2>/dev/null || true)"
gate_line=""
if [ -n "$started_at" ]; then
  gate_line="$(docker logs --since "$started_at" vs-nvr 2>&1 | grep -E 'recording volume gate (ready|blocking)' | tail -n1 || true)"
fi
# Nothing mounted: there is no recording drive to be ready, whatever the gate says.
NO_DRIVE=false
findmnt --mountpoint "$MOUNT_PATH" >/dev/null 2>&1 || NO_DRIVE=true
if [ "$NO_DRIVE" = true ]; then
  warn "Recording volume: no recording drive yet — not recording. Open the web app and choose one (Settings > Recording)."
elif [ "$LIVE" = true ] && printf '%s' "$gate_line" | grep -q 'gate ready'; then
  log "Recording volume: READY — recording is active."
elif printf '%s' "$gate_line" | grep -q 'blocking'; then
  state="$(printf '%s' "$gate_line" | grep -oE '"state":"[a-z_]+"|state=[a-z_]+' | head -n1 | tr -d '"' | sed 's/^state[:=]/state=/' || true)"
  warn "Recording volume: ${state:-not ready} — not recording yet. If the drive is connected, open the web UI and choose \"Set up recording here\"."
else
  # No current-start gate line, or the gate said ready but the server isn't
  # answering — report unknown rather than a possibly-stale READY.
  warn "Recording volume: could not confirm readiness — check the web UI's storage status (and that the server is up)."
fi

STEP_LABEL=""
status_stop
lan_ip="$(primary_ip)"; lan_ip="${lan_ip:-<IP address>}"
say ""
if [ "$LIVE" = true ]; then say "${GREEN}  VS NVR is running.${NC}"; else say "${YELLOW}  VS NVR is installed, but isn't answering yet.${NC}"; fi
say "    On this computer:  http://localhost:8080"
say "    Other devices:     http://$lan_ip:8080"
say ""
if [ "$NO_DRIVE" = true ]; then
  say "  ${YELLOW}No recording drive yet.${NC} Sign in to the web app and choose one; nothing is"
  say "  recorded until then."
  say ""
fi
say "  Remote playback uses UDP port $MEDIA_DC_PORT, which VS NVR opens on the router with"
say "  UPnP or NAT-PMP. If the router has neither, forward that port to this computer"
say "  and add MEDIA_DC_ADVERTISE_IP=<your public IP> to $INSTALL_DIR/.env."
say ""
if [ "$MOUNT_PLAN" = setup ] && [ "$PLAN_ACTION" = array ]; then
  say "  The recording array's first sync runs in the background, for hours, or about 1.5"
  say "  to 2.5 days on 24 TB drives. Recording works during it."
  say ""
fi
say "${GRAY}  To remove it later: sudo $INSTALL_DIR/uninstall.sh${NC}"
if [ "$FANCY" = 1 ]; then
  printf -v took '%d:%02d' $((SECONDS / 60)) $((SECONDS % 60))
  say "${GRAY}  Installed in $took. Full output: $LOG_FILE${NC}"
fi
}
