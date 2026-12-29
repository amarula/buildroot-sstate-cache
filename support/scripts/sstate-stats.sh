#!/usr/bin/env bash
# Report sstate-cache statistics for the current build and cache directory.

set -uo pipefail

usage() {
    cat >&2 <<'HELP'
Usage: sstate-stats.sh --build-dir <dir> --cache-dir <dir> \
           [--hash-dir <dir>] [--timing-log <file>] \
           [--format text|json|tsv] [--summary]
HELP
}

BUILD_DIR=""
CACHE_DIR=""
HASH_DIR=""
TIMING_LOG=""
FORMAT="text"
SUMMARY=0

while [ $# -gt 0 ]; do
    case "$1" in
        --build-dir)  BUILD_DIR="$2"; shift 2 ;;
        --cache-dir)  CACHE_DIR="$2"; shift 2 ;;
        --hash-dir)   HASH_DIR="$2"; shift 2 ;;
        --timing-log) TIMING_LOG="$2"; shift 2 ;;
        --format)     FORMAT="$2"; shift 2 ;;
        --summary)    SUMMARY=1; shift ;;
        -h|--help)    usage; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage; exit 1 ;;
    esac
done

case "$FORMAT" in
    text|json|tsv) ;;
    *) echo "ERROR: invalid format: $FORMAT" >&2; usage; exit 1 ;;
esac

if [ -z "$BUILD_DIR" ] || [ -z "$CACHE_DIR" ]; then
    echo "ERROR: --build-dir and --cache-dir are required" >&2
    usage
    exit 1
fi
[ -n "$HASH_DIR" ] || HASH_DIR="$CACHE_DIR/hashes"
[ -n "$TIMING_LOG" ] || TIMING_LOG="$BUILD_DIR/sstate-timing.tsv"

count_files() {
    local dir="$1" pattern="$2"
    if [ -d "$dir" ]; then
        find "$dir" -maxdepth 1 -type f -name "$pattern" 2>/dev/null | wc -l | tr -d ' '
    else
        printf '0\n'
    fi
}

json_escape() {
    printf '%s' "$1" | sed \
        -e 's/\\/\\\\/g' \
        -e 's/"/\\"/g' \
        -e 's/\t/\\t/g' \
        -e 's/\r/\\r/g'
}

json_package_list() {
    local first=1 line pkg hash
    printf '['
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        pkg="${line%% *}"
        hash=""
        case "$line" in
            *" "*) hash="${line#* }" ;;
        esac
        [ "$first" -eq 1 ] || printf ','
        first=0
        printf '{"name":"%s","hash":"%s"}' \
            "$(json_escape "$pkg")" "$(json_escape "$hash")"
    done
    printf ']'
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
            excluded_lines+=("$pkg")
            excluded_count=$((excluded_count + 1))
        elif [ -f "$dir/.sstate-hit" ]; then
            hit_lines+=("$pkg${hash:+ $hash}")
            hit_count=$((hit_count + 1))
        elif [ -f "$dir/.sstate-hash" ]; then
            miss_lines+=("$pkg${hash:+ $hash}")
            miss_count=$((miss_count + 1))
        fi
    done
fi

total_count=$((hit_count + miss_count + excluded_count))

# Optional per-package timing data emitted when SSTATE_TIMING=1.
timing_present=0
check_n=0; check_hash=0; check_lock=0; check_verify=0
check_prepare=0; check_restore=0; check_relocate=0; check_total=0
check_hits=0; check_misses=0; check_forced=0; check_excluded=0
capture_n=0; capture_lock=0; capture_capture=0; capture_publish=0; capture_total=0
filelist_n=0; filelist_ms=0

if [ -f "$TIMING_LOG" ]; then
    timing_present=1
    timing_values=$(awk -F'\t' '
        $1 == "sstate-check" {
            check_n++
            check_hash += $5
            check_lock += $6
            check_verify += $7
            check_prepare += $8
            check_restore += $9
            check_relocate += $10
            check_total += $11
            if ($4 == "hit") check_hits++
            else if ($4 == "miss") check_misses++
            else if ($4 == "forced-miss") check_forced++
            else if ($4 == "excluded") check_excluded++
        }
        $1 == "sstate-capture" {
            capture_n++
            capture_lock += $4
            capture_capture += $5
            capture_publish += $6
            capture_total += $7
        }
        $1 == "sstate-filelist" {
            filelist_n++
            filelist_ms += $4
        }
        END {
            printf "%d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d %d\n", \
                check_n, check_hash, check_lock, check_verify, check_prepare, \
                check_restore, check_relocate, check_total, check_hits, \
                check_misses, check_forced, check_excluded, capture_n, \
                capture_lock, capture_capture, capture_publish, capture_total, \
                filelist_n, filelist_ms
        }
    ' "$TIMING_LOG" 2>/dev/null || true)
    if [ -n "$timing_values" ]; then
        read -r check_n check_hash check_lock check_verify check_prepare \
            check_restore check_relocate check_total check_hits check_misses \
            check_forced check_excluded capture_n capture_lock capture_capture \
            capture_publish capture_total filelist_n filelist_ms <<< "$timing_values"
    fi
fi

hit_json="[]"
miss_json="[]"
excluded_json="[]"
if [ "$hit_count" -gt 0 ]; then
    hit_json=$(printf '%s\n' "${hit_lines[@]}" | LC_ALL=C sort | json_package_list)
fi
if [ "$miss_count" -gt 0 ]; then
    miss_json=$(printf '%s\n' "${miss_lines[@]}" | LC_ALL=C sort | json_package_list)
fi
if [ "$excluded_count" -gt 0 ]; then
    excluded_json=$(printf '%s\n' "${excluded_lines[@]}" | LC_ALL=C sort | \
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            printf '%s\n' "$line"
        done | json_package_list)
fi

case "$FORMAT" in
text)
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
    if [ "$timing_present" -eq 1 ]; then
        printf 'timing-log: %s\n' "$TIMING_LOG"
        printf 'timing-check-count: %s\n' "$check_n"
        printf 'timing-check-hash-ms: %s\n' "$check_hash"
        printf 'timing-check-lock-ms: %s\n' "$check_lock"
        printf 'timing-check-verify-ms: %s\n' "$check_verify"
        printf 'timing-check-prepare-ms: %s\n' "$check_prepare"
        printf 'timing-check-restore-ms: %s\n' "$check_restore"
        printf 'timing-check-relocate-ms: %s\n' "$check_relocate"
        printf 'timing-check-total-ms: %s\n' "$check_total"
        printf 'timing-capture-count: %s\n' "$capture_n"
        printf 'timing-capture-total-ms: %s\n' "$capture_total"
        printf 'timing-filelist-count: %s\n' "$filelist_n"
        printf 'timing-filelist-ms: %s\n' "$filelist_ms"
    fi
    if [ "$SUMMARY" -eq 0 ]; then
        printf 'restored-packages:\n'
        if [ "${#hit_lines[@]}" -gt 0 ]; then
            printf '%s\n' "${hit_lines[@]}" | LC_ALL=C sort | sed 's/^/  /'
        fi
        printf 'missed-packages:\n'
        if [ "${#miss_lines[@]}" -gt 0 ]; then
            printf '%s\n' "${miss_lines[@]}" | LC_ALL=C sort | sed 's/^/  /'
        fi
        printf 'excluded-packages:\n'
        if [ "${#excluded_lines[@]}" -gt 0 ]; then
            printf '%s\n' "${excluded_lines[@]}" | LC_ALL=C sort | sed 's/^/  /'
        fi
    fi
    ;;
json)
    printf '{\n'
    printf '  "schema": "sstate-stats-v1",\n'
    printf '  "cache": {\n'
    printf '    "dir": "%s",\n' "$(json_escape "$CACHE_DIR")"
    printf '    "manifests": %s,\n' "$manifest_count"
    printf '    "artifacts": %s,\n' "$artifact_count"
    printf '    "size_human": "%s",\n' "$(json_escape "$cache_size_human")"
    printf '    "size_kb": %s,\n' "$cache_size_kb"
    printf '    "hash_files": %s\n' "$hash_count"
    printf '  },\n'
    printf '  "build": {\n'
    printf '    "dir": "%s",\n' "$(json_escape "$BUILD_DIR")"
    printf '    "packages": %s,\n' "$total_count"
    printf '    "hits": %s,\n' "$hit_count"
    printf '    "misses": %s,\n' "$miss_count"
    printf '    "excluded": %s,\n' "$excluded_count"
    if [ "$SUMMARY" -eq 1 ]; then
        printf '    "restored_packages": [],\n'
        printf '    "missed_packages": [],\n'
        printf '    "excluded_packages": []\n'
    else
        printf '    "restored_packages": %s,\n' "$hit_json"
        printf '    "missed_packages": %s,\n' "$miss_json"
        printf '    "excluded_packages": %s\n' "$excluded_json"
    fi
    printf '  },\n'
    printf '  "timing": {\n'
    printf '    "log": "%s",\n' "$(json_escape "$TIMING_LOG")"
    printf '    "present": %s,\n' "$([ "$timing_present" -eq 1 ] && printf true || printf false)"
    printf '    "check": {"count": %s, "hash_ms": %s, "lock_ms": %s, "verify_ms": %s, "prepare_ms": %s, "restore_ms": %s, "relocate_ms": %s, "total_ms": %s, "hits": %s, "misses": %s, "forced_misses": %s, "excluded": %s},\n' \
        "$check_n" "$check_hash" "$check_lock" "$check_verify" "$check_prepare" \
        "$check_restore" "$check_relocate" "$check_total" "$check_hits" \
        "$check_misses" "$check_forced" "$check_excluded"
    printf '    "capture": {"count": %s, "lock_ms": %s, "capture_ms": %s, "publish_ms": %s, "total_ms": %s},\n' \
        "$capture_n" "$capture_lock" "$capture_capture" "$capture_publish" "$capture_total"
    printf '    "filelist": {"count": %s, "ms": %s}\n' "$filelist_n" "$filelist_ms"
    printf '  }\n'
    printf '}\n'
    ;;
tsv)
    printf 'key\tvalue\n'
    printf 'cache-dir\t%s\n' "$CACHE_DIR"
    printf 'cache-manifests\t%s\n' "$manifest_count"
    printf 'cache-artifacts\t%s\n' "$artifact_count"
    printf 'cache-size\t%s\n' "$cache_size_human"
    printf 'cache-size-kb\t%s\n' "$cache_size_kb"
    printf 'hash-files\t%s\n' "$hash_count"
    printf 'build-dir\t%s\n' "$BUILD_DIR"
    printf 'packages\t%s\n' "$total_count"
    printf 'hits\t%s\n' "$hit_count"
    printf 'misses\t%s\n' "$miss_count"
    printf 'excluded\t%s\n' "$excluded_count"
    printf 'timing-log\t%s\n' "$TIMING_LOG"
    printf 'timing-present\t%s\n' "$timing_present"
    printf 'timing-check-count\t%s\n' "$check_n"
    printf 'timing-check-hash-ms\t%s\n' "$check_hash"
    printf 'timing-check-lock-ms\t%s\n' "$check_lock"
    printf 'timing-check-verify-ms\t%s\n' "$check_verify"
    printf 'timing-check-prepare-ms\t%s\n' "$check_prepare"
    printf 'timing-check-restore-ms\t%s\n' "$check_restore"
    printf 'timing-check-relocate-ms\t%s\n' "$check_relocate"
    printf 'timing-check-total-ms\t%s\n' "$check_total"
    printf 'timing-capture-count\t%s\n' "$capture_n"
    printf 'timing-capture-total-ms\t%s\n' "$capture_total"
    printf 'timing-filelist-count\t%s\n' "$filelist_n"
    printf 'timing-filelist-ms\t%s\n' "$filelist_ms"
    if [ "$SUMMARY" -eq 0 ]; then
        if [ "${#hit_lines[@]}" -gt 0 ]; then
            while IFS= read -r line; do
                pkg="${line%% *}"; hash=""
                case "$line" in *" "*) hash="${line#* }" ;; esac
                printf 'restored-package\t%s\t%s\n' "$pkg" "$hash"
            done < <(printf '%s\n' "${hit_lines[@]}" | LC_ALL=C sort)
        fi
        if [ "${#miss_lines[@]}" -gt 0 ]; then
            while IFS= read -r line; do
                pkg="${line%% *}"; hash=""
                case "$line" in *" "*) hash="${line#* }" ;; esac
                printf 'missed-package\t%s\t%s\n' "$pkg" "$hash"
            done < <(printf '%s\n' "${miss_lines[@]}" | LC_ALL=C sort)
        fi
        if [ "${#excluded_lines[@]}" -gt 0 ]; then
            while IFS= read -r line; do
                printf 'excluded-package\t%s\n' "$line"
            done < <(printf '%s\n' "${excluded_lines[@]}" | LC_ALL=C sort)
        fi
    fi
    ;;
esac
