#!/usr/bin/env bash
#
# Safely install or uninstall Cloudflare’s WARP and cloudflared on Ubuntu
# using official repositories, constraining apt to the host architecture.
#
# - Idempotent: only writes files when content changes; backs up old files.
# - Non-interactive: --yes to skip prompts; --dry-run to preview.
# - Selective: --no-warp / --no-cloudflared to skip either package.
# - Uninstall: --uninstall removes packages, repo files, and keyrings.
#
# Tested on Ubuntu 24.04 only. Requires root.
#
# Author: Artur Martins <arturmartins@gmail.com>
# Version: 1.0
#
# shellcheck shell=bash

set -euo pipefail
IFS=$'\n\t'

# ─────────────────────────────────────────────────────────────────────────────
# Colours (disabled if not a TTY)
# ─────────────────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[1;34m'; BOLD=$'\033[1m'; RESET=$'\033[0m'
else
  RED=""; GREEN=""; YELLOW=""; BLUE=""; BOLD=""; RESET=""
fi

log()  { printf '%s\n' "${*}"; }
info() { log "${BLUE}${*}${RESET}"; }
ok()   { log "${GREEN}${*}${RESET}"; }
warn() { log "${YELLOW}${*}${RESET}"; }
err()  { log "${RED}${BOLD}ERROR:${RESET} ${*}" >&2; }

# ─────────────────────────────────────────────────────────────────────────────
# Options
# ─────────────────────────────────────────────────────────────────────────────
YES=0
DRYRUN=0
DO_WARP=1
DO_CF=1
UNINSTALL=0

usage() {
  cat <<'EOF'
Usage: sudo ./apt-install-cloudflare.sh [options]

Options:
  --yes                 Non-interactive; assume "yes".
  --dry-run             Show what would change, but don't change anything.
  --no-warp             Don't install cloudflare-warp.
  --no-cloudflared      Don't install cloudflared.
  --uninstall           Remove packages, repo files, and keyrings.
  -h, --help            Show this help.

EOF
}

while (($#)); do
  case "${1:-}" in
    --yes) YES=1 ;;
    --dry-run) DRYRUN=1 ;;
    --no-warp) DO_WARP=0 ;;
    --no-cloudflared) DO_CF=0 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help) usage; exit 0 ;;
    *) err "Unknown option: $1"; usage; exit 2 ;;
  esac
  shift
done

# ─────────────────────────────────────────────────────────────────────────────
# Preconditions
# ─────────────────────────────────────────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then err "Run as root (use sudo)."; exit 1; fi
if ! grep -qi '^ID=ubuntu' /etc/os-release; then err "This script targets Ubuntu."; exit 1; fi

# Dependencies (install quietly if missing)
need_bin() { command -v "$1" >/dev/null 2>&1; }
MISSING=()
for b in curl gpg lsb_release tee; do need_bin "$b" || MISSING+=("$b"); done
if ((${#MISSING[@]})); then
  info "Installing prerequisites: ${MISSING[*]}"
  ((DRYRUN)) || apt-get update -qq
  ((DRYRUN)) || apt-get install -y -qq "${MISSING[@]}"
fi

ARCH="$(dpkg --print-architecture)"
CODENAME="$(lsb_release -cs 2>/dev/null || true)"
if [[ -z "${CODENAME}" ]]; then
  # Fallback to VERSION_CODENAME from /etc/os-release
  CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME:-}")"
fi
if [[ -z "${CODENAME}" ]]; then err "Unable to determine Ubuntu codename."; exit 1; fi

info "Architecture: ${BOLD}${ARCH}${RESET}"
info "Ubuntu codename: ${BOLD}${CODENAME}${RESET}"

# ─────────────────────────────────────────────────────────────────────────────
# Paths & repo lines
# ─────────────────────────────────────────────────────────────────────────────
WARP_GPG_URL="https://pkg.cloudflareclient.com/pubkey.gpg"
WARP_KEYRING="/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg"
WARP_LIST="/etc/apt/sources.list.d/cloudflare-client.list"
WARP_LINE="deb [arch=${ARCH} signed-by=${WARP_KEYRING}] https://pkg.cloudflareclient.com/ ${CODENAME} main"

CF_GPG_URL="https://pkg.cloudflare.com/cloudflare-main.gpg"
CF_KEYRING="/usr/share/keyrings/cloudflare-main.gpg"
CF_LIST="/etc/apt/sources.list.d/cloudflared.list"
CF_LINE="deb [arch=${ARCH} signed-by=${CF_KEYRING}] https://pkg.cloudflare.com/cloudflared ${CODENAME} main"

backup_if_exists() {
  local f="$1"
  if [[ -f "$f" ]]; then
    local ts; ts="$(date +%Y%m%d-%H%M%S)"
    cp -a -- "$f" "${f}.bak.${ts}"
    warn "Backed up ${f} -> ${f}.bak.${ts}"
  fi
}

write_if_changed() {
  # write_if_changed <target> <content>
  local target="$1" content="$2"
  if [[ -f "$target" ]] && cmp -s <(printf '%s\n' "$content") "$target"; then
    ok "No change to ${target}"
    return 0
  fi
  backup_if_exists "$target"
  if ((DRYRUN)); then
    warn "[dry-run] Would write ${target} with:"
    printf '-----8<-----\n%s\n----->8-----\n' "$content"
  else
    install -m 0644 -o root -g root /dev/null "$target"
    printf '%s\n' "$content" >"$target"
    ok "Wrote ${target}"
  fi
}

install_keyring() {
  # install_keyring <url> <dest>
  local url="$1" dest="$2"
  if [[ -s "$dest" ]]; then
    ok "Keyring already present: ${dest}"
    return 0
  fi
  if ((DRYRUN)); then
    warn "[dry-run] Would fetch key and write ${dest}"
    return 0
  fi
  info "Fetching key: ${url}"
  curl -fsSL --retry 3 --retry-connrefused "$url" \
    | gpg --dearmor > "${dest}.tmp"
  install -m 0644 -o root -g root "${dest}.tmp" "$dest"
  rm -f "${dest}.tmp"
  ok "Installed keyring: ${dest}"
}

confirm() {
  local prompt="$1"
  if ((YES)); then return 0; fi
  read -r -p "${prompt} [y/N] " ans
  [[ "${ans:-}" =~ ^[Yy]$ ]]
}

apt_update() {
  ((DRYRUN)) && { warn "[dry-run] Would apt-get update"; return 0; }
  info "Updating package lists…"
  apt-get -o Acquire::Retries=3 update
}

apt_install() {
  ((DRYRUN)) && { warn "[dry-run] Would apt-get install -y $*"; return 0; }
  DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
}

apt_purge() {
  ((DRYRUN)) && { warn "[dry-run] Would apt-get purge -y $*"; return 0; }
  DEBIAN_FRONTEND=noninteractive apt-get purge -y "$@"
}

# ─────────────────────────────────────────────────────────────────────────────
# Uninstall path
# ─────────────────────────────────────────────────────────────────────────────
if ((UNINSTALL)); then
  warn "Uninstall mode selected."
  if ! confirm "Proceed to remove Cloudflare packages, repos, and keyrings?"; then
    err "Aborting."
    exit 1
  fi

  # Remove packages if present
  PKGS_TO_REMOVE=()
  dpkg -s cloudflared >/dev/null 2>&1 && PKGS_TO_REMOVE+=("cloudflared")
  dpkg -s cloudflare-warp >/dev/null 2>&1 && PKGS_TO_REMOVE+=("cloudflare-warp")

  if ((${#PKGS_TO_REMOVE[@]})); then
    info "Purging packages: ${PKGS_TO_REMOVE[*]}"
    apt_purge "${PKGS_TO_REMOVE[@]}"
  else
    ok "No Cloudflare packages installed."
  fi

  # Remove repo files & keyrings
  for f in "$WARP_LIST" "$CF_LIST" "$WARP_KEYRING" "$CF_KEYRING"; do
    if [[ -e "$f" ]]; then
      if ((DRYRUN)); then
        warn "[dry-run] Would remove ${f}"
      else
        rm -f -- "$f"
        ok "Removed ${f}"
      fi
    fi
  done

  apt_update
  ok "Uninstall complete."
  exit 0
fi

# ─────────────────────────────────────────────────────────────────────────────
# Preview & confirm
# ─────────────────────────────────────────────────────────────────────────────
info "Planned apt source entries:"
printf '%s\n' "${BOLD}${WARP_LIST}${RESET}: ${WARP_LINE}"
printf '%s\n' "${BOLD}${CF_LIST}${RESET}:   ${CF_LINE}"
((DO_WARP)) || warn "WARP installation disabled (--no-warp)"
((DO_CF))   || warn "cloudflared installation disabled (--no-cloudflared)"

if ! ((YES)) && ! confirm "Proceed with adding these repositories and installing selected packages?"; then
  err "Aborting."
  exit 1
fi

# ─────────────────────────────────────────────────────────────────────────────
# Install keyrings & write repo files (idempotent)
# ─────────────────────────────────────────────────────────────────────────────
install_keyring "$WARP_GPG_URL" "$WARP_KEYRING"
write_if_changed "$WARP_LIST" "$WARP_LINE"

install_keyring "$CF_GPG_URL" "$CF_KEYRING"
write_if_changed "$CF_LIST" "$CF_LINE"

# ─────────────────────────────────────────────────────────────────────────────
# Install packages
# ─────────────────────────────────────────────────────────────────────────────
apt_update

if ((DO_CF)); then
  info "Installing cloudflared…"
  apt_install cloudflared
else
  warn "Skipping cloudflared."
fi

if ((DO_WARP)); then
  info "Installing cloudflare-warp…"
  apt_install cloudflare-warp
else
  warn "Skipping cloudflare-warp."
fi

ok "${BOLD}All done!${RESET}"
log "Use ${BOLD}cloudflared${RESET} and/or ${BOLD}warp-cli${RESET} as needed."
log "Tip: to uninstall later, run: sudo $0 --uninstall"

