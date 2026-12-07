#!/bin/bash
# Rebuild the packages and check that they are bit-for-bit identical to the
# original build. On a mismatch, explain each differing file with diffoscope.
# Usage: reproducible.sh <distro> <original package directory>
set -euo pipefail
distro=$1
original=$(realpath "$2")
here=$(dirname "$(realpath "$0")")
OUTPUT=$(realpath -m "${OUTPUT:-rebuild-packages}")
export OUTPUT
export DEBIAN_FRONTEND=noninteractive

# The rebuild must compile everything itself, also where a package's rules call
# ccache directly: with CCACHE_DISABLE, ccache just runs the compiler. debuild
# clears the environment, so keep the variable (build.sh adds to DEBUILD).
export CCACHE_DISABLE=1
export DEBUILD="debuild --preserve-envvar=CCACHE_DISABLE"
"$here/build.sh" "$distro"

if diff -u "$original/SHA256SUMS" "$OUTPUT/SHA256SUMS"; then
    echo "Reproducible: all $(wc -l < "$OUTPUT/SHA256SUMS") files are identical."
    exit 0
fi

echo "Not reproducible; comparing the differing files with diffoscope." >&2
# xz-utils, binutils and file let diffoscope look inside packages and binaries.
apt-get install -y --no-install-recommends diffoscope-minimal xz-utils binutils file
reports=$OUTPUT/diffoscope
mkdir -p "$reports"
# Files whose checksum differs or that only one build produced.
mapfile -t files < <(sort "$original/SHA256SUMS" "$OUTPUT/SHA256SUMS" |
    uniq -u | awk '{ sub(/^\.\//, "", $2); print $2 }' | sort -u)
for file in "${files[@]}"; do
    if [ ! -e "$original/$file" ] || [ ! -e "$OUTPUT/$file" ]; then
        echo "Only one build produced $file" >&2
        continue
    fi
    echo "=== $file"
    diffoscope --text "$reports/$file.txt" --html "$reports/$file.html" \
        "$original/$file" "$OUTPUT/$file" || true
    head -50 "$reports/$file.txt"
done
exit 1
