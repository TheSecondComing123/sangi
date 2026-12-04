#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/vendor-versions.sh

export MACOSX_DEPLOYMENT_TARGET=26.0
export TMPDIR=${TMPDIR:-/private/tmp}
if [[ -z ${DEVELOPER_DIR:-} && $(xcode-select -p) == */CommandLineTools ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
scripts/build-deps.sh
export SANGI_VENDOR=1
work=$(mktemp -d "$PWD/.build/bundle.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
# Build fresh so a replaced static archive cannot reuse a cached link.
swift_args=(--disable-sandbox --arch arm64 -c release --scratch-path "$work/swiftpm")
swift build "${swift_args[@]}"
bin=$(swift build "${swift_args[@]}" --show-bin-path)

app=$work/Sangi.app
exe=$app/Contents/MacOS/Sangi
resources=$app/Contents/Resources
licenses=$resources/Licenses
src=.build/vendor/src
mkdir -p "$app/Contents/MacOS" "$licenses"
cp scripts/Info.plist "$app/Contents/Info.plist"
cp "$bin/Sangi" "$exe"
cp Sources/Sangi/Resources/Icon/AppIcon.icns Sources/Sangi/Resources/constants.json "$resources/"
cp -R .build/vendor/prefix/share/qalculate "$resources/qalculate"

cp LICENSE "$licenses/Sangi-GPL-3.0.txt"
tar -xOf "$src/$qalc.tar.gz" "$qalc/COPYING" > "$licenses/libqalculate-GPL-2.0.txt"
tar -xOf "$src/$gmp.tar.xz" "$gmp/COPYINGv2" > "$licenses/GMP-GPL-2.0.txt"
tar -xOf "$src/$gmp.tar.xz" "$gmp/COPYINGv3" > "$licenses/GMP-GPL-3.0.txt"
tar -xOf "$src/$gmp.tar.xz" "$gmp/COPYING.LESSERv3" > "$licenses/GMP-LGPL-3.0.txt"
tar -xOf "$src/$mpfr.tar.xz" "$mpfr/COPYING" > "$licenses/MPFR-GPL-3.0.txt"
tar -xOf "$src/$mpfr.tar.xz" "$mpfr/COPYING.LESSER" > "$licenses/MPFR-LGPL-3.0.txt"
tar -xOf "$src/$flint.tar.gz" "$flint/COPYING.LESSER" > "$licenses/FLINT-LGPL-3.0.txt"
version=$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")
cat > "$licenses/SOURCE.txt" <<EOF
Sangi $version — GPL-3.0-or-later
libqalculate $qalc_version — GPL-2.0-or-later
GMP $gmp_version and MPFR $mpfr_version — LGPL-3.0-or-later
FLINT $flint_version — LGPL-3.0-or-later

Corresponding source, dependency archives, and build scripts are in
Sangi-$version-source.tar.gz alongside the app download at
https://github.com/TheSecondComing123/sangi/releases/tag/v$version
EOF

plutil -lint "$app/Contents/Info.plist"
strip -S "$exe"
codesign --force --sign - --options runtime "$app"
codesign --verify --strict "$app"

links=$(otool -L "$exe")
printf '%s\n' "$links"
if ! awk 'NR > 1 && $1 !~ /^\/(System\/Library|usr\/lib)\// { exit 1 }' <<< "$links"; then
    echo 'Found a non-system dynamic dependency.' >&2
    exit 1
fi
if strings - "$exe" | grep -E '/opt/homebrew|/Users/'; then
    echo 'Found a local build path in the executable.' >&2
    exit 1
fi
archs=$(lipo -archs "$exe")
printf 'Architecture: %s\n' "$archs"
[[ $archs == arm64 ]]
build=$(vtool -show-build "$exe")
printf '%s\n' "$build"
awk '$1 == "minos" && $2 == "26.0" { found = 1 } END { exit !found }' <<< "$build"

# Give the bundle a bogus inherited definitions path and an empty user-data directory.
mkdir "$work/qalc-user"
if ! answers=$(QALCULATE_DEFINITIONS_DIR="$work/missing" QALCULATE_USER_DIR="$work/qalc-user" \
        SANGI_LOG_DATA=1 "$exe" --eval '2+2' '1 ft to in' 'atom(H, number)' 2>"$work/eval.log"); then
    cat "$work/eval.log" >&2
    exit 1
fi
cat "$work/eval.log"
grep -Fxq "qalculate definitions loaded: $resources/qalculate" "$work/eval.log"
printf '%s\n' "$answers"
diff -u <(printf '4\n12 in\n1\n') - <<< "$answers"

rm -rf .build/Sangi.app
mv "$app" .build/Sangi.app
printf 'Built %s/.build/Sangi.app\n' "$PWD"
