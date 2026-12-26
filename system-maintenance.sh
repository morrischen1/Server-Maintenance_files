#!/usr/bin/env bash
set -Eeuo pipefail

readonly LOCK_FILE="${SYSTEM_MAINTENANCE_LOCK_FILE:-/run/lock/system-maintenance.lock}"
readonly DOCKER_LOCK_FILE="${DOCKER_MAINTENANCE_LOCK_FILE:-/run/lock/docker-maintenance.lock}"
readonly REBOOT_REQUIRED_FILE="/var/run/reboot-required"

usage() {
    cat <<'EOF'
Usage: system-maintenance

Update package lists, install all available upgrades, remove unused packages,
and clean obsolete package archives. Refresh Snap and Flatpak packages when
available. Reboot automatically if the operating system requires it.

  -h, --help  Show this help text.
EOF
}

log() {
    printf '%s %s\n' "$(date --iso-8601=seconds)" "$*"
}

fail() {
    log "ERROR: $*" >&2
    exit 1
}

trap 'log "ERROR: Command failed (line $LINENO): $BASH_COMMAND" >&2' ERR

while (($#)); do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
done

((EUID == 0)) || fail "Run this script as root (for example, with sudo)."
[[ -r /etc/os-release ]] || fail "Cannot identify the operating system: /etc/os-release is not readable."

. /etc/os-release
case "${ID:-}" in
    debian|ubuntu|raspbian)
        ;;
    *)
        fail "Unsupported operating system: ${PRETTY_NAME:-${ID:-unknown}}. This script supports Debian, Ubuntu and Raspberry Pi OS."
        ;;
esac

for required_command in apt-get dpkg flock date systemctl; do
    command -v "$required_command" >/dev/null 2>&1 || fail "Required command not found: $required_command"
done

exec 9>"$LOCK_FILE" || fail "Cannot open lock file: $LOCK_FILE"
if ! flock -n 9; then
    log "Another system maintenance run is already active; exiting."
    exit 0
fi

export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none
export NEEDRESTART_MODE=a

apt_options=(
    -y
    -o "DPkg::Lock::Timeout=300"
    -o "Dpkg::Options::=--force-confdef"
    -o "Dpkg::Options::=--force-confold"
)

warnings=0

# Recover from an upgrade that was cut off, for example by a power loss.
if ! dpkg --force-confdef --force-confold --configure -a; then
    ((warnings += 1))
    log "WARNING: Could not finish configuring interrupted packages; continuing." >&2
fi

# By default apt-get update exits 0 even when repositories are unreachable.
# Still upgrade from the repositories that worked, but report the failure.
log "Updating package lists."
if ! apt-get "${apt_options[@]}" -o "APT::Update::Error-Mode=any" update; then
    ((warnings += 1))
    log "WARNING: At least one package repository could not be updated; continuing." >&2
fi

log "Installing available package upgrades, including dependency changes."
apt-get "${apt_options[@]}" full-upgrade

log "Removing packages that are no longer required."
apt-get "${apt_options[@]}" autoremove

log "Cleaning obsolete package archives."
apt-get "${apt_options[@]}" autoclean

if command -v snap >/dev/null 2>&1; then
    log "Refreshing Snap packages."
    if ! snap refresh; then
        ((warnings += 1))
        log "WARNING: Snap refresh failed; continuing." >&2
    fi
fi

if command -v flatpak >/dev/null 2>&1; then
    log "Updating Flatpak packages."
    if ! flatpak update -y --noninteractive; then
        ((warnings += 1))
        log "WARNING: Flatpak update failed; continuing." >&2
    fi
fi

if [[ -f "$REBOOT_REQUIRED_FILE" ]]; then
    # Do not cut off a Docker maintenance run that is still active.
    exec 8>>"$DOCKER_LOCK_FILE"
    if ! flock -w 1800 8; then
        log "WARNING: Docker maintenance is still active after 30 minutes; rebooting anyway." >&2
    fi
    log "System maintenance finished with $warnings warning(s); a reboot is required. Rebooting now."
    systemctl reboot || fail "Could not initiate the required system reboot."
elif ((warnings > 0)); then
    fail "System maintenance finished with $warnings warning(s); review the output above."
else
    log "System maintenance completed successfully; no reboot is required."
fi
