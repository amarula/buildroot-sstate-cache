#!/usr/bin/env bash
# sstate-cache artifact capture, restore and manifest helper.
#
# Subcommands:
#   restore --tarball --dest       Extract cached artifact to destination
#   restore --manifest --dir --package --hash --host-dir --staging-dir \
#       --target-dir --binaries-dir [--ppd] [--images-lock <file>]
#                                  Restore all phases of a package manifest
#   capture --file-list --output --dest  File-list-based tarball creation
#   filelist --tarball --package --output
#                                  Reconstruct a pkg_size file list from a tarball
#   manifest-publish --dir --package --hash --phases --base-dir --host-dir \
#       --staging-dir --target-dir --binaries-dir [--deletions <phase>:<file>]
#                                  Atomically publish the completion manifest
#   manifest-verify --manifest --package --hash --phases --dir
#                                  Verify a cache entry is complete
#
# Usage:
#   sstate-artifacts.sh restore --tarball <file> --dest <dir>
#   sstate-artifacts.sh restore --manifest <file> --dir <dir> --package <name> \
#       --hash <hash> --host-dir <dir> --staging-dir <dir> \
#       --target-dir <dir> --binaries-dir <dir> [--ppd] \
#       [--images-lock <file>]
#   sstate-artifacts.sh capture --file-list <file> --output <file> --dest <dir>
#   sstate-artifacts.sh manifest-publish --dir <dir> --package <name> \
#       --hash <hash> --phases "<phase> ..." --base-dir <dir> --host-dir <dir> \
#       --staging-dir <dir> --target-dir <dir> --binaries-dir <dir> \
#       [--deletions <phase>:<file> ...]
#   sstate-artifacts.sh manifest-verify --manifest <file> --package <name> \
#       --hash <hash> --phases "<phase> ..." --dir <dir>

set -e

CMD="${1:-}"
[ $# -gt 0 ] && shift

sstate_restore() {
    local tarball="$1" dest="$2"

    if [ ! -f "$tarball" ]; then
        # Package declared this phase but produced no files. Skip.
        return 0
    fi

    if [ ! -s "$tarball" ]; then
        # Empty tarball: nothing to restore
        return 0
    fi

    mkdir -p "$dest"
    if ! tar xzf "$tarball" -C "$dest"; then
        echo "ERROR: failed to extract sstate tarball: $tarball" >&2
        echo "The cache artifact may be corrupted. Rebuilding package." >&2
        rm -f "$tarball"
        return 1
    fi
}

sstate_restore_location() {
    local loc="$1" host_dir="$2" staging_dir="$3" target_dir="$4" binaries_dir="$5"
    case "$loc" in
        host)     printf '%s\n' "$host_dir" ;;
        staging)  printf '%s\n' "$staging_dir" ;;
        target)   printf '%s\n' "$target_dir" ;;
        images)   printf '%s\n' "$binaries_dir" ;;
        *)        return 1 ;;
    esac
}

sstate_restore_package() {
    local manifest="$1" pkg="$2" hash="$3" dir="$4"
    local host_dir="$5" staging_dir="$6" target_dir="$7" binaries_dir="$8"
    local ppd="$9" images_lock="${10}"

    if [ ! -f "$manifest" ]; then
        echo "ERROR: sstate manifest not found: $manifest" >&2
        return 1
    fi

    local tag loc sha size file dest
    if [ "$ppd" = "1" ]; then
        # Staging is nested inside host under PPD, so restore host first.
        for loc in host staging target images; do
            while read -r tag loc_m sha size file; do
                [ "$tag" = "phase" ] || continue
                [ "$loc_m" = "$loc" ] || continue
                dest=$(sstate_restore_location "$loc" "$host_dir" "$staging_dir" \
                    "$target_dir" "$binaries_dir") || return 1
                if [ "$loc" = "images" ] && [ -n "$images_lock" ]; then
                    ( exec 7>"$images_lock"; flock -x 7; \
                      sstate_restore "$dir/$file" "$dest" ) || return 1
                elif ! sstate_restore "$dir/$file" "$dest"; then
                    return 1
                fi
            done < "$manifest"
        done
    else
        local -a pids=()
        while read -r tag loc sha size file; do
            [ "$tag" = "phase" ] || continue
            case "$loc" in
                host|staging|target|images) ;;
                *) echo "WARNING: unknown sstate location '$loc'" >&2; return 1 ;;
            esac
            dest=$(sstate_restore_location "$loc" "$host_dir" "$staging_dir" \
                "$target_dir" "$binaries_dir") || return 1
            if [ "$loc" = "images" ] && [ -n "$images_lock" ]; then
                ( exec 7>"$images_lock"; flock -x 7; \
                  sstate_restore "$dir/$file" "$dest" ) &
            else
                sstate_restore "$dir/$file" "$dest" &
            fi
            pids+=($!)
        done < "$manifest"
        local pid failed=0
        for pid in "${pids[@]}"; do
            wait "$pid" || failed=1
        done
        [ "$failed" -eq 0 ] || return 1
    fi

    while read -r tag loc rest; do
        [ "$tag" = "deleted" ] || continue
        case "$rest" in
            ""|/*|*..*) continue ;;
        esac
        dest=$(sstate_restore_location "$loc" "$host_dir" "$staging_dir" \
            "$target_dir" "$binaries_dir") || continue
        [ -n "$dest" ] || continue
        rm -f -- "$dest/$rest"
    done < "$manifest"
    return 0
}

sstate_filelist() {
    local tarball="$1" pkg="$2" output="$3"
    local tmpout list

    mkdir -p "$(dirname "$output")"
    tmpout=$(mktemp "${output}.tmp.XXXXXX")
    # shellcheck disable=SC2064
    trap 'rm -f "$tmpout"' EXIT

    if [ ! -f "$tarball" ]; then
        echo "ERROR: sstate tarball not found: $tarball" >&2
        return 1
    fi

    list=$(mktemp /tmp/sstate-tar-list.XXXXXX)
    # shellcheck disable=SC2064
    trap 'rm -f "$tmpout" "$list"' EXIT

    if ! tar tzf "$tarball" > "$list"; then
        echo "ERROR: failed to list sstate tarball: $tarball" >&2
        return 1
    fi

    if ! awk -v p="$pkg" '$0 !~ /\/$/ { print p "," $0 }' "$list" > "$tmpout"; then
        echo "ERROR: failed to write file list: $output" >&2
        return 1
    fi

    mv -f "$tmpout" "$output"
}

sstate_capture_filelist() {
    local file_list="$1" output="$2" dest="$3"

    mkdir -p "$(dirname "$output")"
    local output_abs
    output_abs="$(cd "$(dirname "$output")" && pwd)/$(basename "$output")"

    local tmpfile
    tmpfile=$(mktemp "${output_abs}.tmp.XXXXXX")
    # shellcheck disable=SC2064
    trap 'rm -f "$tmpfile"' EXIT

    if [ ! -f "$file_list" ] || [ ! -s "$file_list" ]; then
        tar czf "$tmpfile" --files-from /dev/null
        mv -f "$tmpfile" "$output_abs"
        return 0
    fi

    local paths
    paths=$(mktemp /tmp/sstate-filelist.XXXXXX)
    # shellcheck disable=SC2064
    trap 'rm -f "$tmpfile" "$paths"' EXIT

    sed -n 's/^[^,]*,//p' "$file_list" > "$paths"

    if [ ! -s "$paths" ]; then
        tar czf "$tmpfile" --files-from /dev/null
        mv -f "$tmpfile" "$output_abs"
        return 0
    fi

    # Tar from within DEST so relative paths resolve correctly. Explicit
    # directory entries must not recurse (files are listed separately).
    if ( cd "$dest" && tar czf "$tmpfile" --no-recursion --files-from "$paths" ); then
        mv -f "$tmpfile" "$output_abs"
    else
        rm -f "$tmpfile"
        echo "ERROR: failed to create sstate tarball: $output" >&2
        return 1
    fi
}

sstate_manifest_publish() {
    local dir="$1" pkg="$2" hash="$3" phases="$4"
    shift 4
    local manifest="$dir/$pkg-$hash.manifest"
    local tmp="$manifest.tmp.$$"

    local base_dir="" host_dir="" staging_dir="" target_dir="" binaries_dir=""
    local -a deletions=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --base-dir)     base_dir="$2"; shift 2 ;;
            --host-dir)     host_dir="$2"; shift 2 ;;
            --staging-dir)  staging_dir="$2"; shift 2 ;;
            --target-dir)   target_dir="$2"; shift 2 ;;
            --binaries-dir) binaries_dir="$2"; shift 2 ;;
            --deletions)    deletions+=("$2"); shift 2 ;;
            *) echo "ERROR: unknown manifest-publish option: $1" >&2; return 1 ;;
        esac
    done

    mkdir -p "$dir"
    {
        printf 'sstate-manifest-v2\n'
        printf 'package %s\n' "$pkg"
        printf 'hash %s\n' "$hash"
        printf 'origin-base-dir %s\n' "$base_dir"
        printf 'origin-host-dir %s\n' "$host_dir"
        printf 'origin-staging-dir %s\n' "$staging_dir"
        printf 'origin-target-dir %s\n' "$target_dir"
        printf 'origin-binaries-dir %s\n' "$binaries_dir"
    } > "$tmp"

    local phase
    for phase in $phases; do
        local file="$dir/$pkg-$hash-$phase.tar.gz"
        if [ ! -f "$file" ]; then
            echo "ERROR: missing sstate artifact for phase '$phase': $file" >&2
            rm -f "$tmp"
            return 1
        fi
        local sha size
        sha=$(sha256sum -- "$file" | awk '{print $1}')
        size=$(stat -c %s -- "$file")
        printf 'phase %s %s %s %s-%s-%s.tar.gz\n' \
            "$phase" "$sha" "$size" "$pkg" "$hash" "$phase" >> "$tmp"
    done

    local item del_phase del_file path
    for item in "${deletions[@]}"; do
        del_phase="${item%%:*}"
        del_file="${item#*:}"
        [ -f "$del_file" ] || continue
        while IFS= read -r path; do
            [ -n "$path" ] || continue
            printf 'deleted %s %s\n' "$del_phase" "$path" >> "$tmp"
        done < "$del_file"
    done

    mv -f "$tmp" "$manifest"
}

sstate_manifest_verify() {
    local manifest="$1" pkg="$2" hash="$3" phases="$4" dir="$5"

    [ -f "$manifest" ] || return 1
    grep -qx 'sstate-manifest-v2' "$manifest" || return 1
    grep -qx "package $pkg" "$manifest" || return 1
    grep -qx "hash $hash" "$manifest" || return 1
    grep -q '^origin-base-dir ' "$manifest" || return 1
    grep -q '^origin-host-dir ' "$manifest" || return 1
    grep -q '^origin-staging-dir ' "$manifest" || return 1
    grep -q '^origin-target-dir ' "$manifest" || return 1
    grep -q '^origin-binaries-dir ' "$manifest" || return 1

    local phase line
    for phase in $phases; do
        line=$(awk -v p="$phase" '$1 == "phase" && $2 == p { print; exit }' "$manifest")
        [ -n "$line" ] || return 1
        # shellcheck disable=SC2086
        set -- $line
        [ "$1" = "phase" ] || return 1
        [ "$2" = "$phase" ] || return 1
        [ -n "$3" ] || return 1
        [ -n "$4" ] || return 1
        [ "$5" = "$pkg-$hash-$phase.tar.gz" ] || return 1
        local file="$dir/$5"
        [ -f "$file" ] || return 1
        local size
        size=$(stat -c %s -- "$file")
        [ "$size" = "$4" ] || return 1
    done
    return 0
}

case "$CMD" in

restore)
    TARBALL=""
    DEST=""
    MANIFEST=""
    DIR=""
    PACKAGE=""
    HASH=""
    HOST_DIR=""
    STAGING_DIR=""
    TARGET_DIR=""
    BINARIES_DIR=""
    PPD=0
    IMAGES_LOCK=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --tarball)      TARBALL="$2"; shift 2 ;;
            --dest)         DEST="$2"; shift 2 ;;
            --manifest)     MANIFEST="$2"; shift 2 ;;
            --dir)          DIR="$2"; shift 2 ;;
            --package)      PACKAGE="$2"; shift 2 ;;
            --hash)         HASH="$2"; shift 2 ;;
            --host-dir)     HOST_DIR="$2"; shift 2 ;;
            --staging-dir)  STAGING_DIR="$2"; shift 2 ;;
            --target-dir)   TARGET_DIR="$2"; shift 2 ;;
            --binaries-dir) BINARIES_DIR="$2"; shift 2 ;;
            --images-lock)  IMAGES_LOCK="$2"; shift 2 ;;
            --ppd)          PPD=1; shift ;;
            *) echo "ERROR: unknown restore arg: $1" >&2; exit 1 ;;
        esac
    done
    if [ -n "$MANIFEST" ]; then
        [ -z "$DIR" ] && { echo "ERROR: --dir required" >&2; exit 1; }
        [ -z "$PACKAGE" ] && { echo "ERROR: --package required" >&2; exit 1; }
        [ -z "$HASH" ] && { echo "ERROR: --hash required" >&2; exit 1; }
        [ -z "$HOST_DIR" ] && { echo "ERROR: --host-dir required" >&2; exit 1; }
        [ -z "$STAGING_DIR" ] && { echo "ERROR: --staging-dir required" >&2; exit 1; }
        [ -z "$TARGET_DIR" ] && { echo "ERROR: --target-dir required" >&2; exit 1; }
        [ -z "$BINARIES_DIR" ] && { echo "ERROR: --binaries-dir required" >&2; exit 1; }
        sstate_restore_package "$MANIFEST" "$PACKAGE" "$HASH" "$DIR" \
            "$HOST_DIR" "$STAGING_DIR" "$TARGET_DIR" "$BINARIES_DIR" \
            "$PPD" "$IMAGES_LOCK"
    else
        [ -z "$TARBALL" ] && { echo "ERROR: --tarball required" >&2; exit 1; }
        [ -z "$DEST" ] && { echo "ERROR: --dest required" >&2; exit 1; }
        sstate_restore "$TARBALL" "$DEST"
    fi
    ;;

capture)
    FILE_LIST=""
    OUTPUT=""
    DEST=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --file-list) FILE_LIST="$2"; shift 2 ;;
            --output)    OUTPUT="$2"; shift 2 ;;
            --dest)      DEST="$2"; shift 2 ;;
            *) echo "ERROR: unknown capture arg: $1" >&2; exit 1 ;;
        esac
    done
    [ -z "$FILE_LIST" ] && { echo "ERROR: --file-list required" >&2; exit 1; }
    [ -z "$OUTPUT" ] && { echo "ERROR: --output required" >&2; exit 1; }
    [ -z "$DEST" ] && { echo "ERROR: --dest required" >&2; exit 1; }
    sstate_capture_filelist "$FILE_LIST" "$OUTPUT" "$DEST"
    ;;

filelist)
    TARBALL=""
    PACKAGE=""
    OUTPUT=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --tarball) TARBALL="$2"; shift 2 ;;
            --package) PACKAGE="$2"; shift 2 ;;
            --output)  OUTPUT="$2"; shift 2 ;;
            *) echo "ERROR: unknown filelist arg: $1" >&2; exit 1 ;;
        esac
    done
    [ -z "$TARBALL" ] && { echo "ERROR: --tarball required" >&2; exit 1; }
    [ -z "$PACKAGE" ] && { echo "ERROR: --package required" >&2; exit 1; }
    [ -z "$OUTPUT" ] && { echo "ERROR: --output required" >&2; exit 1; }
    sstate_filelist "$TARBALL" "$PACKAGE" "$OUTPUT"
    ;;

manifest-publish)
    DIR=""
    PACKAGE=""
    HASH=""
    PHASES=""
    PUBLISH_OPTS=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --dir)          DIR="$2"; shift 2 ;;
            --package)      PACKAGE="$2"; shift 2 ;;
            --hash)         HASH="$2"; shift 2 ;;
            --phases)       PHASES="$2"; shift 2 ;;
            --base-dir|--host-dir|--staging-dir|--target-dir|--binaries-dir|--deletions)
                            PUBLISH_OPTS+=("$1" "$2"); shift 2 ;;
            *) echo "ERROR: unknown manifest-publish arg: $1" >&2; exit 1 ;;
        esac
    done
    [ -z "$DIR" ] && { echo "ERROR: --dir required" >&2; exit 1; }
    [ -z "$PACKAGE" ] && { echo "ERROR: --package required" >&2; exit 1; }
    [ -z "$HASH" ] && { echo "ERROR: --hash required" >&2; exit 1; }
    if [ ${#PUBLISH_OPTS[@]} -eq 0 ]; then
        sstate_manifest_publish "$DIR" "$PACKAGE" "$HASH" "$PHASES"
    else
        sstate_manifest_publish "$DIR" "$PACKAGE" "$HASH" "$PHASES" \
            "${PUBLISH_OPTS[@]}"
    fi
    ;;

manifest-verify)
    MANIFEST=""
    PACKAGE=""
    HASH=""
    PHASES=""
    DIR=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --manifest) MANIFEST="$2"; shift 2 ;;
            --package)  PACKAGE="$2"; shift 2 ;;
            --hash)     HASH="$2"; shift 2 ;;
            --phases)   PHASES="$2"; shift 2 ;;
            --dir)      DIR="$2"; shift 2 ;;
            *) echo "ERROR: unknown manifest-verify arg: $1" >&2; exit 1 ;;
        esac
    done
    [ -z "$MANIFEST" ] && { echo "ERROR: --manifest required" >&2; exit 1; }
    [ -z "$PACKAGE" ] && { echo "ERROR: --package required" >&2; exit 1; }
    [ -z "$HASH" ] && { echo "ERROR: --hash required" >&2; exit 1; }
    [ -z "$DIR" ] && { echo "ERROR: --dir required" >&2; exit 1; }
    sstate_manifest_verify "$MANIFEST" "$PACKAGE" "$HASH" "$PHASES" "$DIR"
    ;;

*)
    echo "ERROR: unknown subcommand: $CMD" >&2
    echo "Usage: $0 {restore|capture|filelist|manifest-publish|manifest-verify}" >&2
    exit 1
    ;;
esac
