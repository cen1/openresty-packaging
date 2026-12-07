#!/bin/bash
# Rebuild the packages and check that they are bit-for-bit identical to the
# original build. Where libfaketime works, the rebuild runs 400 days in the
# future. On a mismatch, explain each differing file with diffoscope.
# Usage: reproducible.sh <distro> <original package directory>
set -euo pipefail
distro=$1
original=$(realpath "$2")
here=$(dirname "$(realpath "$0")")
OUTPUT=$(realpath -m "${OUTPUT:-rebuild-packages}")
export OUTPUT
export DEBIAN_FRONTEND=noninteractive
apt-get update
case "$distro" in
jammy)
    apt-get install -y --no-install-recommends faketime

    # Only debuild runs in the future: the source downloads before it use TLS,
    # and certificates would look expired. debuild clears the environment, so
    # keep the variables libfaketime needs for dpkg-buildpackage and the
    # compilers. NO_FAKE_STAT stops libfaketime from also shifting the file
    # timestamps stat() reports, which would make copies of upstream files look
    # newer than SOURCE_DATE_EPOCH: only the clock should move.
    export NO_FAKE_STAT=1
    export DEBUILD="faketime --exclude-monotonic '+400 days' debuild \
--preserve-envvar=LD_PRELOAD --preserve-envvar=FAKETIME \
--preserve-envvar=FAKETIME_SHARED --preserve-envvar=FAKETIME_DONT_FAKE_MONOTONIC \
--preserve-envvar=NO_FAKE_STAT"
    ;;
*)
    # libfaketime 0.9.10 up to its 2026-03 fixes (e8a1c1fd3b, 097ce79771)
    echo "Rebuilding without a time shift: this release's libfaketime is broken." >&2
    ;;
esac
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
