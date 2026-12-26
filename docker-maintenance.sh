#!/usr/bin/env bash
set -Eeuo pipefail

readonly PRUNE_AGE="${PRUNE_AGE:-72h}"
readonly PRUNE_CONTAINERS="${PRUNE_CONTAINERS:-false}"
readonly PRUNE_ALL_IMAGES="${PRUNE_ALL_IMAGES:-false}"
readonly SKIP_IMAGES="${SKIP_IMAGES:-}"
readonly STATE_DIR="${DOCKER_MAINTENANCE_STATE_DIR:-/var/lib/docker-maintenance}"
readonly LAST_RUN_FILE="${STATE_DIR}/last-run"
readonly LOCK_FILE="${DOCKER_MAINTENANCE_LOCK_FILE:-/run/lock/docker-maintenance.lock}"

scheduled=false

usage() {
    cat <<'EOF'
Usage: docker-maintenance [--scheduled]

Without arguments, pull all registry images, list containers that need
recreating, and remove old untagged images now.
  --scheduled  Run only when no previous attempt is recorded, or at least
               three calendar days have passed since the previous attempt.
  -h, --help   Show this help text.

Environment:
  PRUNE_AGE         Cleanup cutoff (default: 72h).
  PRUNE_CONTAINERS  true also deletes old stopped containers (default: false).
  PRUNE_ALL_IMAGES  true also deletes tagged unused images (default: false).
  SKIP_IMAGES       Space-separated image patterns not to pull.
EOF
}

log() {
    printf '%s %s\n' "$(date --iso-8601=seconds)" "$*"
}

is_skipped() {
    local pattern
    local -a patterns
    read -ra patterns <<< "$SKIP_IMAGES"
    for pattern in "${patterns[@]}"; do
        # shellcheck disable=SC2053  # Patterns are meant to match as globs.
        [[ "$1" == $pattern ]] && return 0
    done
    return 1
}

fail() {
    log "ERROR: $*" >&2
    exit 1
}

skip_if_not_due() {
    [[ "$scheduled" == true && -f "$LAST_RUN_FILE" ]] || return 0

    local today last_run next_run
    today="$(date +%F)"
    last_run="$(<"$LAST_RUN_FILE")"

    if [[ ! "$last_run" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || [[ "$last_run" > "$today" ]]; then
        log "Ignoring invalid last-run date '$last_run'."
        return 0
    fi

    # Do not add a time here: "12:00:00 + 3 days" is read as UTC+3 plus one day.
    if ! next_run="$(date --utc --date="$last_run + 3 days" +%F)"; then
        log "Ignoring unreadable last-run date '$last_run'."
        return 0
    fi

    if [[ "$today" < "$next_run" ]]; then
        log "Skipping maintenance; the next scheduled attempt is $next_run at 03:00."
        exit 0
    fi
}

while (($#)); do
    case "$1" in
        --scheduled)
            scheduled=true
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
    shift
done

((EUID == 0)) || fail "Run this script as root (for example, with sudo)."

for required_command in docker flock date; do
    command -v "$required_command" >/dev/null 2>&1 || fail "Required command not found: $required_command"
done

skip_if_not_due

exec 9>"$LOCK_FILE" || fail "Cannot open lock file: $LOCK_FILE"
if ! flock -n 9; then
    log "Another Docker maintenance run is already active; exiting."
    exit 0
fi

mkdir -p -- "$STATE_DIR"

if ! docker info >/dev/null; then
    fail "Cannot communicate with the Docker daemon. The attempt was not recorded."
fi

log "Starting Docker maintenance; cleanup cutoff is $PRUNE_AGE."

if ! image_list="$(docker image ls --format '{{.Repository}}:{{.Tag}}')"; then
    fail "Could not list Docker images."
fi

# Include images whose tag was deleted while a container was still using them.
container_ids="$(docker container ls --quiet)"
while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    image="$(docker container inspect --format '{{.Config.Image}}' "$id" 2>/dev/null)" || continue
    [[ "$image" != sha256:* && "$image" != *@sha256:* ]] || continue
    [[ "${image##*/}" == *:* ]] || image+=":latest"
    image_list+=$'\n'"$image"
done <<< "$container_ids"
image_list="$(sort -u <<< "$image_list")"

attempted=0
pulled=0
pull_failures=0

while IFS= read -r image; do
    [[ -n "$image" && "$image" != *"<none>"* ]] || continue

    if is_skipped "$image"; then
        log "Skipping $image (SKIP_IMAGES)."
        continue
    fi
    # Locally built images have no registry digest and cannot be pulled.
    if [[ "$(docker image inspect --format '{{len .RepoDigests}}' "$image" 2>/dev/null)" == 0 ]]; then
        log "Skipping $image (local image)."
        continue
    fi

    ((attempted += 1))
    log "Pulling $image"
    if docker pull "$image"; then
        ((pulled += 1))
    else
        ((pull_failures += 1))
        log "ERROR: Failed to pull $image; continuing." >&2
    fi
done <<< "$image_list"

log "Image pulls finished: $pulled succeeded, $pull_failures failed, $attempted attempted."

# Pulling never changes running containers, so list the ones that need recreating.
outdated=0
while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    details="$(docker container inspect --format '{{.Name}}|{{.Image}}|{{.Config.Image}}' "$id" 2>/dev/null)" || continue
    IFS='|' read -r name running_id image <<< "$details"
    [[ "$image" != sha256:* && "$image" != *@sha256:* ]] || continue
    current_id="$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null)" || current_id=""
    if [[ "$running_id" != "$current_id" ]]; then
        ((outdated += 1))
        log "NEEDS RECREATING: container ${name#/} is not running the current $image"
    fi
done <<< "$container_ids"
log "$outdated running container(s) need recreating to use their current image."

cleanup_failed=0

if [[ "$PRUNE_CONTAINERS" == true ]]; then
    log "Pruning stopped containers created before the $PRUNE_AGE cutoff."
    if ! docker container prune --force --filter "until=$PRUNE_AGE"; then
        cleanup_failed=1
        log "ERROR: Container cleanup failed." >&2
    fi
fi

image_prune=(docker image prune --force --filter "until=$PRUNE_AGE")
if [[ "$PRUNE_ALL_IMAGES" == true ]]; then
    image_prune+=(--all)
fi
log "Pruning unused images created before the $PRUNE_AGE cutoff (all: $PRUNE_ALL_IMAGES)."
if ! "${image_prune[@]}"; then
    cleanup_failed=1
    log "ERROR: Image cleanup failed." >&2
fi

# Recorded last, so a run cut off by a reboot is retried the next night.
today="$(date +%F)"
printf '%s\n' "$today" > "${LAST_RUN_FILE}.tmp"
mv -- "${LAST_RUN_FILE}.tmp" "$LAST_RUN_FILE"

if ((pull_failures > 0 || cleanup_failed > 0)); then
    log "Docker maintenance finished with errors; review the output above." >&2
    exit 1
fi

log "Docker maintenance completed successfully."
