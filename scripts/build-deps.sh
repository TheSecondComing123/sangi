#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/vendor-versions.sh

export MACOSX_DEPLOYMENT_TARGET=26.0
export TMPDIR=${TMPDIR:-/private/tmp}
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
if [[ -z ${DEVELOPER_DIR:-} && $(xcode-select -p) == */CommandLineTools ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
[[ $(uname -m) == arm64 ]] || { echo 'Build dependencies on Apple Silicon.' >&2; exit 1; }

vendor=$(cd .build/vendor && pwd -P)
src=$vendor/src
prefix=/usr/local/sangi
installed=$vendor/prefix
expected=$({ awk 'NF {print $1, $2}' "$src/SHA256SUMS"; printf '%s %s\n' "$flint_sha256" "$flint.tar.gz"; } | sort)
actual=$(cd "$src" && shasum -a 256 "${vendor_archives[@]}" | awk '{print $1, $2}' | sort)
if [[ $actual != "$expected" ]]; then
    echo 'Vendor archive checksums do not match the pinned checksums.' >&2
    exit 1
fi

stamp=$(cat scripts/build-deps.sh scripts/vendor-versions.sh "$src/SHA256SUMS" | shasum -a 256)
if [[ -f $installed/.build-stamp && $(cat "$installed/.build-stamp") == "$stamp" &&
      -f $installed/lib/libgmp.a && -f $installed/lib/libgmpxx.a &&
      -f $installed/lib/libmpfr.a && -f $installed/lib/libqalculate.a && -f $installed/lib/libflint.a &&
      -f $installed/share/qalculate/functions.xml ]]; then
    echo 'Vendor dependencies are up to date (source checksums verified).'
    exit 0
fi

SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
export SDKROOT
export CC=/usr/bin/clang CXX=/usr/bin/clang++
export CFLAGS='-arch arm64 -O2' CXXFLAGS='-arch arm64 -O2'
unset CPPFLAGS LDFLAGS LIBS CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH
jobs=$(sysctl -n hw.logicalcpu 2>/dev/null || echo 4)
work=$(mktemp -d "$vendor/work.XXXXXXXX")
dest=$work/install
staged=$dest$prefix
log=$vendor/build.log
trap 'status=$?; rm -rf "$work"; if (( status != 0 )); then
    tail -n 30 "$log" >&2
    printf "Dependency build failed. See %s\n" "$log" >&2
fi' EXIT

build() (
    cd "$work/$1"
    shift
    ./configure --prefix="$prefix" --disable-shared --enable-static "$@"
    make -j "$jobs"
    make DESTDIR="$dest" install
)

echo 'Building static GMP, MPFR, FLINT and libqalculate (arm64, macOS 26.0).'
(
    for archive in "${vendor_archives[@]}"; do
        tar -xf "$src/$archive" -C "$work"
    done
    build "$gmp" --enable-cxx
    # The .la files point to the final install path, which does not exist during staging.
    rm "$staged/lib/libgmp.la" "$staged/lib/libgmpxx.la"
    build "$mpfr" --with-gmp="$staged"
    rm "$staged/lib/libmpfr.la"
    CFLAGS="$CFLAGS -ffile-prefix-map=$work/$flint=$flint" \
        build "$flint" --with-gmp="$staged" --with-mpfr="$staged"
    # The host iconv probe rejects macOS's legacy-character transliteration.
    # Use the SDK's iconv as requested. Curl headers are already on the SDK include path.
    CPPFLAGS="-I$staged/include" LDFLAGS="-L$staged/lib" \
        LIBXML_CFLAGS='-iwithsysroot /usr/include/libxml2' LIBXML_LIBS=-lxml2 \
        LIBCURL_CFLAGS=' ' LIBCURL_LIBS=-lcurl am_cv_func_iconv_works=yes \
        build "$qalc" --disable-nls --disable-textport --disable-unittests \
        --disable-compiled-definitions --without-gnuplot-call --without-icu
    rm "$staged/lib/libqalculate.la"
    printf '%s\n' "$stamp" > "$staged/.build-stamp"
    rm -rf "$installed"
    mv "$staged" "$installed"
) > "$log" 2>&1
printf 'Vendor dependencies installed at %s\n' "$installed"
