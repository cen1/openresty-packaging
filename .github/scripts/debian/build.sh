#!/bin/bash
# Shared package build instructions for each Debian/Ubuntu matrix job.
set -euo pipefail
distro=$1
# Both are relative to the workspace (the starting directory) in CI: resolve
# them before changing directory.
OUTPUT=$(realpath -m "$OUTPUT")
if [ -n "${CCACHE_DIR:-}" ]; then
    CCACHE_DIR=$(realpath -m "$CCACHE_DIR")
    export CCACHE_DIR
fi
# shellcheck source=/dev/null
. /etc/os-release
test "$VERSION_CODENAME" = "$distro"
cd "$GITHUB_WORKSPACE/deb"
mkdir -p "$OUTPUT"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends build-essential debhelper devscripts \
    libtemplate-perl lsb-release ca-certificates wget sudo

# debuild clears the environment: keep DEB_BUILD_MAINT_OPTIONS, which the
# workflow uses to switch LTO off.
DEBUILD="${DEBUILD:-debuild} --preserve-envvar=DEB_BUILD_MAINT_OPTIONS"
# With CCACHE_DIR set, every compiler call goes through ccache, whose cache the
# workflow keeps between runs.
if [ -n "${CCACHE_DIR:-}" ]; then
    apt-get install -y --no-install-recommends ccache
    DEBUILD="$DEBUILD --prepend-path=/usr/lib/ccache \
--preserve-envvar=CCACHE_DIR --preserve-envvar=CCACHE_MAXSIZE"
    ccache --zero-stats
fi
export DEBUILD

# BUILD_STEPS, if set, replaces the Makefile's list of packages to build.
echo "Building packages for $distro"
if ! make build DIST="$OUTPUT" OPTS='-us -uc' \
    ${BUILD_STEPS:+BUILD_STEPS="$BUILD_STEPS"} \
    > "$OUTPUT/build.log" 2>&1; then
    tail -100 "$OUTPUT/build.log"
    exit 1
fi
if [ -n "${CCACHE_DIR:-}" ]; then
    ccache --show-stats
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
