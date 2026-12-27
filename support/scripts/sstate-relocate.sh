#!/usr/bin/env bash
# Relocate restored sstate artifacts from their original build directory to
# the current one.
#
# For every file listed in the restored phase artifacts:
#   - ELF files have their RPATH/RUNPATH rewritten using the origin paths
#     recorded in the manifest and then sanitised with patchelf
#     (host: $ORIGIN-relative, staging/target: sanitised relative to root)
#   - text files containing an origin path have it replaced in place
#   - absolute symlinks pointing under an origin directory are rewritten to
#     point under the corresponding new directory (relative symlinks are kept)
#
# When all origin paths match the current paths (warm hit in the same output
# directory) the script returns immediately without touching anything.
#
# Usage:
#   sstate-relocate.sh --manifest <file> \
#       --new-base-dir <dir> --new-host-dir <dir> --new-staging-dir <dir> \
#       --new-target-dir <dir> --new-binaries-dir <dir> \
#       [--patchelf <file>]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ "${SSTATE_RELOCATE_BASH:-0}" != "1" ] && \
   command -v python3 >/dev/null 2>&1 && \
   [ -f "$SCRIPT_DIR/sstate-relocate.py" ]; then
    exec python3 "$SCRIPT_DIR/sstate-relocate.py" "$@"
fi

MANIFEST=""
NEW_BASE_DIR=""
NEW_HOST_DIR=""
NEW_STAGING_DIR=""
NEW_TARGET_DIR=""
NEW_BINARIES_DIR=""
PATCHELF=""

while [ $# -gt 0 ]; do
    case "$1" in
        --manifest)         MANIFEST="$2"; shift 2 ;;
        --new-base-dir)     NEW_BASE_DIR="$2"; shift 2 ;;
        --new-host-dir)     NEW_HOST_DIR="$2"; shift 2 ;;
        --new-staging-dir)  NEW_STAGING_DIR="$2"; shift 2 ;;
        --new-target-dir)   NEW_TARGET_DIR="$2"; shift 2 ;;
        --new-binaries-dir) NEW_BINARIES_DIR="$2"; shift 2 ;;
        --patchelf)         PATCHELF="$2"; shift 2 ;;
        *)
            echo "ERROR: unknown sstate-relocate argument: $1" >&2
            exit 1
            ;;
    esac
done

if [ -z "$MANIFEST" ] || [ -z "$NEW_BASE_DIR" ] || [ -z "$NEW_HOST_DIR" ] || \
   [ -z "$NEW_STAGING_DIR" ] || [ -z "$NEW_TARGET_DIR" ] || \
   [ -z "$NEW_BINARIES_DIR" ]; then
    echo "ERROR: sstate-relocate: missing required argument" >&2
    exit 1
fi

if [ ! -f "$MANIFEST" ]; then
    echo "ERROR: sstate-relocate: manifest not found: $MANIFEST" >&2
    exit 1
fi

: "${PATCHELF:=${NEW_HOST_DIR}/bin/patchelf}"

read_origin() {
    awk -v key="$1" 'index($0, key " ") == 1 {
        print substr($0, length(key) + 2); exit
    }' "$MANIFEST"
}

OLD_BASE_DIR=$(read_origin origin-base-dir)
OLD_HOST_DIR=$(read_origin origin-host-dir)
OLD_STAGING_DIR=$(read_origin origin-staging-dir)
OLD_TARGET_DIR=$(read_origin origin-target-dir)
OLD_BINARIES_DIR=$(read_origin origin-binaries-dir)

if [ -z "$OLD_BASE_DIR" ] || [ -z "$OLD_HOST_DIR" ] || \
   [ -z "$OLD_STAGING_DIR" ] || [ -z "$OLD_TARGET_DIR" ] || \
   [ -z "$OLD_BINARIES_DIR" ]; then
    echo "ERROR: sstate-relocate: manifest lacks origin paths: $MANIFEST" >&2
    exit 1
fi

# Same output directory: nothing to relocate.
if [ "$OLD_BASE_DIR" = "$NEW_BASE_DIR" ] && \
   [ "$OLD_HOST_DIR" = "$NEW_HOST_DIR" ] && \
   [ "$OLD_STAGING_DIR" = "$NEW_STAGING_DIR" ] && \
   [ "$OLD_TARGET_DIR" = "$NEW_TARGET_DIR" ] && \
   [ "$OLD_BINARIES_DIR" = "$NEW_BINARIES_DIR" ]; then
    exit 0
fi

declare -a MAP_OLD=()
declare -a MAP_NEW=()

add_mapping() {
    local old="$1" new="$2"
    [ -n "$old" ] && [ -n "$new" ] && [ "$old" != "$new" ] || return 0
    MAP_OLD+=("$old")
    MAP_NEW+=("$new")
}

add_mapping "$OLD_STAGING_DIR" "$NEW_STAGING_DIR"
add_mapping "$OLD_HOST_DIR" "$NEW_HOST_DIR"
add_mapping "$OLD_TARGET_DIR" "$NEW_TARGET_DIR"
add_mapping "$OLD_BINARIES_DIR" "$NEW_BINARIES_DIR"
add_mapping "$OLD_BASE_DIR" "$NEW_BASE_DIR"

# Sort mappings longest-old-first so nested paths (e.g. staging under host
# under base) are replaced before their parents.
declare -a SORTED_OLD=()
declare -a SORTED_NEW=()
if [ ${#MAP_OLD[@]} -gt 0 ]; then
    while IFS=$'\t' read -r old new; do
        [ -n "$old" ] || continue
        SORTED_OLD+=("$old")
        SORTED_NEW+=("$new")
    done < <(
        for i in "${!MAP_OLD[@]}"; do
            printf '%d\t%s\t%s\n' "${#MAP_OLD[$i]}" "${MAP_OLD[$i]}" "${MAP_NEW[$i]}"
        done | LC_ALL=C sort -t $'\t' -k1,1nr | cut -f2-
    )
fi

if [ ${#SORTED_OLD[@]} -eq 0 ]; then
    exit 0
fi

replace_paths() {
    local rest="$1" result="" i old matched
    while [ -n "$rest" ]; do
        matched=0
        for i in "${!SORTED_OLD[@]}"; do
            old="${SORTED_OLD[$i]}"
            if [[ "$rest" == "$old"* ]]; then
                result+="${SORTED_NEW[$i]}"
                rest="${rest#"$old"}"
                matched=1
                break
            fi
        done
        if [ "$matched" -eq 0 ]; then
            result+="${rest:0:1}"
            rest="${rest:1}"
        fi
    done
    printf '%s' "$result"
}

escape_sed() {
    printf '%s' "$1" | sed 's/[\\&|]/\\&/g'
}

declare -a SED_ARGS=()
declare -a RELOC_PLACEHOLDERS=()
declare -a OLD_PATH_GREP_ARGS=()
for i in "${!SORTED_OLD[@]}"; do
    placeholder="__SSTATE_RELOC_PH_${i}_${BASHPID}__"
    RELOC_PLACEHOLDERS+=("$placeholder")
    SED_ARGS+=(-e "s|$(escape_sed "${SORTED_OLD[$i]}")|${placeholder}|g")
    OLD_PATH_GREP_ARGS+=(-e "${SORTED_OLD[$i]}")
done
for i in "${!SORTED_OLD[@]}"; do
    SED_ARGS+=(-e "s|${RELOC_PLACEHOLDERS[$i]}|$(escape_sed "${SORTED_NEW[$i]}")|g")
done

is_elf() {
    local magic
    LC_ALL=C IFS= read -r -d '' -n 4 magic < "$1" || return 1
    [ "$magic" = $'\x7fELF' ]
}

file_has_old_path() {
    local path="$1"
    LC_ALL=C grep -IqF "${OLD_PATH_GREP_ARGS[@]}" -- "$path" 2>/dev/null
}

elf_has_old_path() {
    local path="$1"
    LC_ALL=C grep -aqF "${OLD_PATH_GREP_ARGS[@]}" -- "$path" 2>/dev/null
}

process_text_file() {
    local path="$1"

    file_has_old_path "$path" || return 0

    # GNU sed -i preserves file modes and can replace read-only files when
    # their directory is writable. Only touch permissions when the file is
    # not writable, avoiding three process spawns for the common case.
    local mode=""
    if [ ! -w "$path" ]; then
        mode=$(stat -c %a -- "$path") || return 1
        chmod u+w -- "$path" || return 1
    fi
    if ! sed -i "${SED_ARGS[@]}" "$path"; then
        [ -z "$mode" ] || chmod "$mode" -- "$path"
        return 1
    fi
    [ -z "$mode" ] || chmod "$mode" -- "$path"
}

process_elf_file() {
    local phase="$1" path="$2"

    case "$phase" in
        host|staging|target) ;;
        *) return 0 ;;
    esac

    # Avoid spawning patchelf for ELF files that cannot reference an origin
    # path (the vast majority of restored binaries).
    elf_has_old_path "$path" || return 0

    local patchelf_bin="$PATCHELF"
    local tmp_patchelf=""
    if [ -n "$PATCHELF" ] && [ "$path" -ef "$PATCHELF" ]; then
        # patchelf is about to be rewritten: use a temporary copy as the tool
        # so that the executable being run is not modified in place.
        tmp_patchelf=$(mktemp /tmp/sstate-patchelf.XXXXXX)
        cp -- "$PATCHELF" "$tmp_patchelf"
        chmod u+x -- "$tmp_patchelf"
        patchelf_bin="$tmp_patchelf"
    fi

    local rc=0
    if [ ! -x "$patchelf_bin" ]; then
        echo "ERROR: sstate-relocate: patchelf not executable: $patchelf_bin" >&2
        rc=1
    else
        local rpath=""
        if rpath=$("$patchelf_bin" --print-rpath "$path" 2>/dev/null) && \
           [ -n "$rpath" ]; then
            local new_rpath
            new_rpath=$(replace_paths "$rpath")
            if [ "$new_rpath" != "$rpath" ]; then
                local mode
                mode=$(stat -c %a -- "$path")
                chmod u+w -- "$path"
                if "$patchelf_bin" --set-rpath "$new_rpath" "$path"; then
                    case "$phase" in
                        host)
                            "$patchelf_bin" --make-rpath-relative "$NEW_HOST_DIR" \
                                --relative-to-file "$path" || rc=1
                            ;;
                        staging)
                            "$patchelf_bin" --make-rpath-relative "$NEW_STAGING_DIR" \
                                --no-standard-lib-dirs "$path" || rc=1
                            ;;
                        target)
                            "$patchelf_bin" --make-rpath-relative "$NEW_TARGET_DIR" \
                                --no-standard-lib-dirs "$path" || rc=1
                            ;;
                    esac
                else
                    rc=1
                fi
                chmod "$mode" -- "$path"
            fi
        fi
    fi

    [ -z "$tmp_patchelf" ] || rm -f -- "$tmp_patchelf"
    return $rc
}

process_symlink() {
    local path="$1"
    local target new_target

    target=$(readlink -- "$path") || return 1
    case "$target" in
        /*) ;;
        *) return 0 ;;
    esac

    new_target=$(replace_paths "$target")
    if [ "$new_target" != "$target" ]; then
        ln -sfn -- "$new_target" "$path" || return 1
    fi
    return 0
}

process_file() {
    local phase="$1" dest="$2" rel="$3"
    local path="$dest/$rel"

    if [ -L "$path" ]; then
        process_symlink "$path"
        return 0
    fi
    [ -f "$path" ] || return 0

    if is_elf "$path"; then
        process_elf_file "$phase" "$path"
    else
        process_text_file "$path"
    fi
}

CACHE_DIR=$(cd "$(dirname "$MANIFEST")" && pwd)
TMP_LIST=$(mktemp /tmp/sstate-relocate.XXXXXX)
# shellcheck disable=SC2064
trap 'rm -f "$TMP_LIST"' EXIT

while IFS= read -r line; do
    case "$line" in
        "phase "*) ;;
        *) continue ;;
    esac
    read -r _tag phase _sha _size filename <<< "$line"
    case "$phase" in
        host)     dest="$NEW_HOST_DIR" ;;
        staging)  dest="$NEW_STAGING_DIR" ;;
        target)   dest="$NEW_TARGET_DIR" ;;
        images)   dest="$NEW_BINARIES_DIR" ;;
        *) continue ;;
    esac
    tarball="$CACHE_DIR/$filename"
    if [ ! -f "$tarball" ]; then
        echo "ERROR: sstate-relocate: missing artifact: $tarball" >&2
        exit 1
    fi
    if ! tar tzf "$tarball" > "$TMP_LIST"; then
        echo "ERROR: sstate-relocate: cannot list artifact: $tarball" >&2
        exit 1
    fi
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        rel="${entry#./}"
        case "$rel" in
            ""|/*|*..*) continue ;;
        esac
        process_file "$phase" "$dest" "$rel"
    done < "$TMP_LIST"
done < "$MANIFEST"
