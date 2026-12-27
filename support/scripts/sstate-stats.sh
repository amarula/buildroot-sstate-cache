#!/usr/bin/env bash
# Report sstate-cache statistics for the current build and cache directory.

set -uo pipefail

usage() {
    cat >&2 <<'HELP'
Usage: sstate-stats.sh --build-dir <dir> --cache-dir <dir> [--hash-dir <dir>] [--summary]
HELP
}

BUILD_DIR=""
CACHE_DIR=""
HASH_DIR=""
SUMMARY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --build-dir) BUILD_DIR="$2"; shift 2 ;;
        --cache-dir) CACHE_DIR="$2"; shift 2 ;;
        --hash-dir)  HASH_DIR="$2"; shift 2 ;;
        --summary)   SUMMARY=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage; exit 1 ;;
    esac
done

if [ -z "$BUILD_DIR" ] || [ -z "$CACHE_DIR" ]; then
    echo "ERROR: --build-dir and --cache-dir are required" >&2
    usage
    exit 1
fi
[ -n "$HASH_DIR" ] || HASH_DIR="$CACHE_DIR/hashes"

count_files() {
    local dir="$1" pattern="$2"
    if [ -d "$dir" ]; then
        find "$dir" -maxdepth 1 -type f -name "$pattern" 2>/dev/null | wc -l | tr -d ' '
    else
        printf '0\n'
    fi
}

cache_size_human=$(du -sh "$CACHE_DIR" 2>/dev/null | awk '{print $1}')
[ -n "$cache_size_human" ] || cache_size_human="0"
cache_size_kb=$(du -sk "$CACHE_DIR" 2>/dev/null | awk '{print $1}')
[ -n "$cache_size_kb" ] || cache_size_kb=0

manifest_count=$(count_files "$CACHE_DIR" '*.manifest')
artifact_count=$(count_files "$CACHE_DIR" '*.tar.gz')
hash_count=$(count_files "$HASH_DIR" '*.hash')

declare -a hit_lines=()
declare -a miss_lines=()
declare -a excluded_lines=()
hit_count=0
miss_count=0
excluded_count=0

if [ -d "$BUILD_DIR" ]; then
    for dir in "$BUILD_DIR"/*; do
        [ -d "$dir" ] || continue
        if [ ! -e "$dir/.sstate-hit" ] && \
           [ ! -e "$dir/.sstate-excluded" ] && \
           [ ! -e "$dir/.sstate-hash" ]; then
            continue
        fi
        pkg=""
        if [ -f "$dir/.sstate-pkgname" ]; then
            pkg=$(sed -n '1p' "$dir/.sstate-pkgname")
        fi
        [ -n "$pkg" ] || pkg=$(basename "$dir")
        hash=""
        if [ -f "$dir/.sstate-hash" ]; then
            hash=$(tr -d '[:space:]' < "$dir/.sstate-hash")
        fi
        if [ -f "$dir/.sstate-excluded" ]; then
            excluded_lines+=("  $pkg")
            excluded_count=$((excluded_count + 1))
        elif [ -f "$dir/.sstate-hit" ]; then
            hit_lines+=("  $pkg${hash:+ $hash}")
            hit_count=$((hit_count + 1))
        elif [ -f "$dir/.sstate-hash" ]; then
            miss_lines+=("  $pkg${hash:+ $hash}")
            miss_count=$((miss_count + 1))
        fi
    done
fi

total_count=$((hit_count + miss_count + excluded_count))

printf 'sstate-cache statistics\n'
printf 'cache-dir: %s\n' "$CACHE_DIR"
printf 'cache-manifests: %s\n' "$manifest_count"
printf 'cache-artifacts: %s\n' "$artifact_count"
printf 'cache-size: %s\n' "$cache_size_human"
printf 'cache-size-kb: %s\n' "$cache_size_kb"
printf 'hash-files: %s\n' "$hash_count"
printf 'build-dir: %s\n' "$BUILD_DIR"
printf 'packages: %s\n' "$total_count"
printf 'hits: %s\n' "$hit_count"
printf 'misses: %s\n' "$miss_count"
printf 'excluded: %s\n' "$excluded_count"

if [ "$SUMMARY" -eq 0 ]; then
    printf 'restored-packages:\n'
    if [ "${#hit_lines[@]}" -gt 0 ]; then
        printf '%s\n' "${hit_lines[@]}" | LC_ALL=C sort
    fi
    printf 'missed-packages:\n'
    if [ "${#miss_lines[@]}" -gt 0 ]; then
        printf '%s\n' "${miss_lines[@]}" | LC_ALL=C sort
    fi
    printf 'excluded-packages:\n'
    if [ "${#excluded_lines[@]}" -gt 0 ]; then
        printf '%s\n' "${excluded_lines[@]}" | LC_ALL=C sort
    fi
fi
