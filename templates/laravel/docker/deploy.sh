#!/usr/bin/env bash
# Releases one commit on the VPS. .github/workflows/deploy.yml pipes this script over SSH,
# prefixed with REGISTRY_USER and REGISTRY_TOKEN (the job's own short-lived token), so no
# secret reaches a command line or a file:
#
#   bash -s -- <commit sha>
#
# Everything runs inside main(), so bash has read the whole script before the first command:
# docker compose run and exec forward stdin and would otherwise swallow the lines after them.
set -euo pipefail

app_dir=/opt/infrastructure/apps/{{APP_NAME}}
host={{APP_DOMAIN}}
images=(ghcr.io/phnxco-solution/{{APP_NAME}} ghcr.io/phnxco-solution/{{APP_NAME}}-nginx)
previous=()
registry_config=

# A failed release puts the previous one back, so the site keeps serving it and a later
# `docker compose up` never starts an image whose release failed.
finish() {
    local status=$?
    if [ -n "$registry_config" ]; then
        rm -rf "$registry_config"
    fi

    if [ "$status" -ne 0 ] && [ -n "${previous[0]:-}" ]; then
        echo "The release failed; putting the previous one back." >&2
        for i in "${!images[@]}"; do
            if [ -n "${previous[$i]}" ]; then
                docker tag "${previous[$i]}" "${images[$i]}:latest" || true
            else
                docker image rm "${images[$i]}:latest" >/dev/null 2>&1 || true
            fi
        done
        (cd "$app_dir" && docker compose up -d --no-deps app nginx worker scheduler) || true
    fi
}
trap finish EXIT

main() {
    local commit="$1"

    for image in "${images[@]}"; do
        previous+=("$(docker image inspect --format '{{.Id}}' "$image:latest" 2>/dev/null || true)")
    done

    # Pull with the job's token in a throwaway Docker config, leaving the VPS's own GHCR login alone.
    registry_config=$(mktemp -d)
    printf '%s' "$REGISTRY_TOKEN" \
        | DOCKER_CONFIG="$registry_config" docker login ghcr.io -u "$REGISTRY_USER" --password-stdin >/dev/null
    for image in "${images[@]}"; do
        DOCKER_CONFIG="$registry_config" docker pull --quiet "$image:$commit"
        docker tag "$image:$commit" "$image:latest"
    done

    cd "$app_dir"

    # Migrate with the new image while the old containers keep serving. -T disables the TTY
    # (required over non-interactive SSH). The one-off container has the app's health check but no
    # php-fpm, so autoheal=False keeps autoheal from killing a slow migration. No --isolated: a
    # stale lock makes it exit 0 and skip the migrations, and the workflow keeps releases apart.
    # A rollback doesn't undo it: keep every migration compatible with the release before it.
    docker compose run --rm -T --label autoheal=False app php artisan migrate --force

    docker compose up -d --no-deps --wait --wait-timeout 90 app
    docker compose up -d --no-deps --wait --wait-timeout 30 nginx

    # The worker finishes its running job before it stops (stop_grace_period 120s), and the
    # scheduler's first health check runs a minute after it starts.
    docker compose up -d --no-deps --wait --wait-timeout 240 --remove-orphans worker scheduler

    docker compose exec -T app php artisan about --only=environment
    curl -fsS -o /dev/null -k --retry 5 --retry-delay 3 --retry-all-errors \
        --resolve "$host:443:127.0.0.1" "https://$host/up"
    echo "Released $commit, answering through Traefik."

    docker compose ps
    docker image prune -af --filter "until=168h"
}

main "$@"
