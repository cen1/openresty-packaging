#!/bin/bash
# Run OpenResty's LuaJIT test suite against the packaged LuaJIT, in the
# luajit-tests stage of Dockerfile.runtime, on the runner host.
# Usage: luajit-tests.sh <base image> <package directory> [variant]
# The variant (main by default) selects the packages; see Dockerfile.runtime.
set -euo pipefail
image=$1
packages=$(realpath "$2")
variant=${3:-main}
here=$(dirname "$(realpath "$0")")
docker build --build-arg IMAGE="$image" --build-arg VARIANT="$variant" \
    --build-context packages="$packages" \
    --target luajit-tests -t openresty-luajit-tests \
    -f "$here/Dockerfile.runtime" "$here"
docker run --rm openresty-luajit-tests
