#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ${1:-} == --dry-run && $# == 1 ]]; then
    cat <<'EOF'
Build and verify the arm64 bundle with scripts/bundle.sh.
Stage Sangi.app and archive the corresponding source, vendor archives and build scripts.
Sign the staged app with SANGI_SIGN_ID, hardened runtime and a secure timestamp.
Submit a temporary zip with notarytool --keychain-profile SANGI_NOTARY_PROFILE --wait.
Require Accepted, staple the app and verify its ticket and signature.
Write the stapled app zip, source archive and SHA256SUMS to .build/dist/.
EOF
    exit 0
fi
if (( $# != 0 )); then
    echo 'Usage: scripts/release.sh [--dry-run]' >&2
    exit 2
fi
: "${SANGI_SIGN_ID:?Set SANGI_SIGN_ID to your Developer ID Application identity}"
: "${SANGI_NOTARY_PROFILE:?Set SANGI_NOTARY_PROFILE to your notarytool keychain profile}"

scripts/bundle.sh
source scripts/vendor-versions.sh
# Use Xcode's notarytool and stapler.
if [[ -z ${DEVELOPER_DIR:-} && $(xcode-select -p) == */CommandLineTools ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
version=$(plutil -extract CFBundleShortVersionString raw -o - .build/Sangi.app/Contents/Info.plist)
zip=Sangi-$version-arm64.zip
source=Sangi-$version-source
out=$PWD/.build/dist
mkdir -p "$out"
work=$(mktemp -d "$out/.stage.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app=$work/Sangi.app
ditto .build/Sangi.app "$app"

vendor=$work/$source/.build/vendor/src
mkdir -p "$vendor"
cp -R Package.swift Sources Tests scripts Casks README.md LICENSE "$work/$source/"
(cd .build/vendor/src && cp "${vendor_archives[@]}" SHA256SUMS "$vendor/")
COPYFILE_DISABLE=1 tar -czf "$work/$source.tar.gz" -C "$work" "$source"

codesign --force --sign "$SANGI_SIGN_ID" --options runtime --timestamp "$app"
ditto -c -k --keepParent "$app" "$work/notary.zip"
if ! xcrun notarytool submit "$work/notary.zip" --keychain-profile "$SANGI_NOTARY_PROFILE" \
        --wait --output-format plist > "$work/notary.plist" ||
        [[ $(plutil -extract status raw -o - "$work/notary.plist") != Accepted ]]; then
    cat "$work/notary.plist" >&2
    exit 1
fi
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --strict "$app"

ditto -c -k --keepParent "$app" "$work/$zip"
(cd "$work" && shasum -a 256 "$zip" "$source.tar.gz" > SHA256SUMS)
mv "$work/$zip" "$work/$source.tar.gz" "$work/SHA256SUMS" "$out/"
printf 'Release files written to %s\n' "$out"
