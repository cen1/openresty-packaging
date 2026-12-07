#!/bin/bash
# Shared package build instructions for each Debian/Ubuntu matrix job.
set -euo pipefail
distro=$1
OUTPUT=$(realpath -m "$OUTPUT")
# shellcheck source=/dev/null
. /etc/os-release
test "$VERSION_CODENAME" = "$distro"
cd "$GITHUB_WORKSPACE/deb"
mkdir -p "$OUTPUT"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends build-essential debhelper devscripts \
    libtemplate-perl lsb-release ca-certificates wget sudo

echo "Building packages for $distro"
if ! make build DIST="$OUTPUT" OPTS='-us -uc' \
    > "$OUTPUT/build.log" 2>&1; then
    tail -100 "$OUTPUT/build.log"
    exit 1
fi

# Check that the generated source packages can be unpacked independently of
# this checkout, including the patches and generated distribution changelog.
mkdir /source-check
for source in "$OUTPUT"/*.dsc; do
    name=$(basename "$source" .dsc)
    dpkg-source -x "$source" "/source-check/$name"
done
dpkg-query -W > "$OUTPUT/build-packages.txt"
(cd "$OUTPUT" && sha256sum ./*.deb ./*.dsc ./*.tar.* > SHA256SUMS)
