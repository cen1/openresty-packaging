#!/bin/bash
# Build the OpenResty runtime image from the built packages and boot it with
# systemd. The integration tests then run inside it.
# Usage: runtime-container.sh <base image> <package directory> [variant]
# The variant (main by default) selects the packages; see Dockerfile.runtime.
set -euo pipefail
image=$1
packages=$(realpath "$2")
variant=${3:-main}
here=$(dirname "$(realpath "$0")")
name=openresty-runtime
docker build --build-arg IMAGE="$image" --build-arg VARIANT="$variant" \
    --build-context packages="$packages" \
    --target runtime -t "$name" -f "$here/Dockerfile.runtime" "$here"
docker run -d --name "$name" --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /run/lock "$name"
for _ in {1..60}; do
    state=$(docker exec "$name" systemctl is-system-running 2>/dev/null || true)
    case "$state" in
    running) exit 0 ;;
    degraded) docker exec "$name" systemctl --failed --no-pager; exit 0 ;;
    esac
    sleep 1
done
echo "systemd did not finish booting (state: ${state:-unknown})" >&2
docker logs "$name" >&2
exit 1
