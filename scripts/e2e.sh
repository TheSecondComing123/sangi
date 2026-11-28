#!/bin/bash
set -euo pipefail
shopt -s nullglob
cd "$(dirname "$0")/.."

update=false
if [[ ${1:-} == --update ]]; then
    update=true
    shift
fi
compare=true
if [[ ${1:-} == --no-compare ]]; then
    if $update; then
        printf '%s\n' '--update and --no-compare cannot be combined' >&2
        exit 2
    fi
    compare=false
    shift
fi
suite=Tests/E2E
scenarios=()
for name in "$@"; do
    name=${name##*/}
    if [[ ! ${name%.json} =~ ^[a-z0-9][a-z0-9-]*$ || ! -f $suite/${name%.json}.json ]]; then
        printf 'Unknown scenario %s\n' "$name" >&2
        exit 2
    fi
    scenarios+=("$suite/${name%.json}.json")
done
if (( $# == 0 )); then
    scenarios=("$suite"/*.json)
fi
if (( ${#scenarios[@]} == 0 )); then
    printf 'No E2E scenarios found\n' >&2
    exit 2
fi
if $compare && ! $update && ! command -v magick >/dev/null; then
    printf 'ImageMagick (magick) is required\n' >&2
    exit 2
fi

# Some restricted sessions cannot resolve the per-user Darwin temporary directory.
export TMPDIR=${TMPDIR:-/private/tmp}
swift build --disable-sandbox
mkdir -p .build/e2e
run=$(mktemp -d .build/e2e/run.XXXXXXXX)
failed=0
printf '\n%-16s %-10s %s\n' Scenario Appearance Result
for scenario in "${scenarios[@]}"; do
    name=${scenario##*/}
    name=${name%.json}
    for appearance in light dark; do
        actual=$run/$name/$appearance
        baseline=$suite/baselines/$name/$appearance
        mkdir -p "$actual"
        result=PASS
        # Leave headroom for loaded AppKit rendering and scenarios with a real 30-second factor timeout.
        # exec preserves the alarm, so a stuck app cannot block the suite indefinitely.
        if ! /usr/bin/perl -e 'alarm shift; exec @ARGV or die $!' 90 \
            .build/debug/Sangi --e2e "$scenario" --out "$actual" --appearance "$appearance" \
            >"$actual/run.log" 2>&1; then
            result=FAIL
            tail -n 4 "$actual/run.log" >&2
        elif $compare && ! $update; then
            for png in "$actual"/*.png; do
                file=${png##*/}
                if [[ ! -f $baseline/$file ]]; then
                    result=FAIL
                    printf '  Missing baseline %s/%s\n' "$baseline" "$file" >&2
                elif ! magick compare -metric AE -fuzz 1% "$baseline/$file" "$png" \
                    "$actual/${file%.png}.diff.png" 2>"$actual/${file%.png}.compare.log"; then
                    result=FAIL
                    printf '  Snapshot differs %s\n' "$png" >&2
                else
                    rm -f "$actual/${file%.png}.diff.png" "$actual/${file%.png}.compare.log"
                fi
            done
            for png in "$baseline"/*.png; do
                if [[ ! -f $actual/${png##*/} ]]; then
                    result=FAIL
                    printf '  Missing capture %s/%s\n' "$actual" "${png##*/}" >&2
                fi
            done
        fi
        printf '%-16s %-10s %s\n' "$name" "$appearance" "$result"
        if [[ $result == FAIL ]]; then failed=1; fi
    done
done
printf '\nArtifacts %s\n' "$run"

if $update && (( failed == 0 )); then
    for actual in "$run"/*/*; do
        baseline=$suite/baselines/${actual#"$run"/}
        mkdir -p "$baseline"
        for png in "$baseline"/*.png; do
            if [[ ! -f $actual/${png##*/} ]]; then rm "$png"; fi
        done
        for png in "$actual"/*.png; do cp "$png" "$baseline/"; done
    done
    printf 'Updated baselines in %s/baselines\n' "$suite"
fi
exit "$failed"
