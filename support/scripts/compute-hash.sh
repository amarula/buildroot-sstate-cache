#!/usr/bin/env bash
# Compute a package state signature (SHA256 hash) for sstate-cache.
#
# The hash is computed from a canonical, machine-independent description of
# the package inputs:
#   - the entire package directory tree (recipes, patches, configs, assets)
#     and the values of config options referenced by package recipe files
#   - all downloaded patches applied to the package
#   - extra files referenced by the package configuration (kconfig files,
#     fragments, DTS files, extra sources, external make files, ...)
#   - the Buildroot .config with package/target selection and path-only
#     options excluded, plus package-specific and recipe-referenced options
#   - the source tarball, extra downloads, a local site source tree, or an
#     override source directory
#   - the state signatures of the package dependencies
#   - for host packages, a fingerprint of the host build environment
#     (architecture, OS, libc and host compiler/linker versions)
#
# Only content hashes and logical (repository- or external-tree-relative)
# file names are written to the hashed stream; absolute build paths are
# deliberately kept out so that the same inputs produce the same signature
# on different machines or in different output directories.
#
# Usage:
#   compute-hash.sh --pkg-name <name> --pkg-dir <dir> --config <file> \
#       --state-dir <dir> --output <file> [--log-dir <dir>] [--host-env] \
#       [--source <file>] [--local-src <dir>] [--override-src <dir>] \
#       [--external-root <name>=<dir> ...] \
#       [--patch <file> ...] [--extra-file <file> ...] [--dep <name> ...] \
#       [--canonical-root <path>=<token> ...] [--package-vars <file>]
#
# Outputs:
#   - Writes hex hash to --output file (in package build dir)
#   - Writes hex hash to --state-dir/<pkg-name>.hash (for dependents in this
#     build)
#   - If --log-dir is given, writes <pkg-name>-<hash>.log and .hash there
#   - Echoes hex hash to stdout

set -euo pipefail

SSTATE_HASH_SCHEMA="sstate-hash-v10"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_ENV=0

PKG_NAME=""
PKG_DIR=""
CONFIG_FILE=""
STATE_DIR=""
LOG_DIR=""
OUTPUT_FILE=""
SOURCE_FILE=""
LOCAL_SRC=""
OVERRIDE_SRC=""
EXTERNAL_ROOT_NAMES=()
EXTERNAL_ROOT_PATHS=()
PATCH_FILES=()
EXTRA_FILES=()
EXTRA_SOURCES=()
DEPS=()
CANONICAL_ROOT_PATHS=()
CANONICAL_ROOT_TOKENS=()
PACKAGE_VARS_FILE=""

# Config options excluded from the default all-config hash.
#
# By default every option in .config is hashed, so newly added or uncommon
# global options that affect package output invalidate signatures without
# maintaining an allowlist. The options below are handled separately or do
# not affect package build output:
#   - package, target and rootfs selections: their effect on a package is
#     captured through dependency hashes, package-specific matching and the
#     recipe-referenced config scan below;
#   - path-only options (external tree paths/descriptions, global patch
#     directory, download/cache locations) do not change package contents;
#     applicable global patch files are hashed as --patch inputs instead.
#
# BR2_TARGET_OPTIMIZATION is a global build setting despite its prefix, so it
# is added back explicitly after filtering.
CONFIG_EXCLUDE_PATTERNS=(
    '^(# )?BR2_PACKAGE_'
    '^(# )?BR2_TARGET_'
    '^(# )?BR2_ROOTFS_'
    '^(# )?BR2_EXTERNAL_[A-Za-z0-9_]+_(PATH|DESC)='
    '^(# )?BR2_GLOBAL_PATCH_DIR='
    '^(# )?BR2_SSTATE_CACHE(_DIR)?='
    '^(# )?BR2_DL_DIR='
    '^(# )?BR2_CCACHE_DIR='
)

canonical_path() {
    local p="$1" i root rel
    p="${p#./}"
    case "$p" in
        /*)
            local best_len=0 best_root="" best_name=""
            for i in "${!EXTERNAL_ROOT_PATHS[@]}"; do
                root="${EXTERNAL_ROOT_PATHS[$i]}"
                case "$p" in
                    "$root"|"$root"/*)
                        if [ "${#root}" -gt "$best_len" ]; then
                            best_len=${#root}
                            best_root="$root"
                            best_name="${EXTERNAL_ROOT_NAMES[$i]}"
                        fi
                        ;;
                esac
            done
            if [ -n "$best_name" ]; then
                rel="${p#"$best_root"}"
                rel="${rel#/}"
                if [ -n "$rel" ]; then
                    printf '@EXTERNAL@/%s/%s\n' "$best_name" "$rel"
                else
                    printf '@EXTERNAL@/%s\n' "$best_name"
                fi
                return
            fi
            case "$p" in
                "$PWD"/*)
                    printf '%s\n' "${p#"$PWD"/}"
                    ;;
                *)
                    printf '%s\n' "$(basename "$p")"
                    ;;
            esac
            ;;
        *)
            printf '%s\n' "$p"
            ;;
    esac
}

sha256_file() {
    sha256sum -- "$1" | awk '{print $1}'
}

normalized_mode() {
    # Follow Git's owner-execute convention for regular files.
    case "$(( (8#$1 >> 6) & 1 ))" in
        1) printf '755\n' ;;
        *) printf '644\n' ;;
    esac
}

hash_tree() {
    local root="$1" prefix="$2"
    if [ ! -d "$root" ]; then
        printf 'missing-dir %s\n' "$prefix" >> "$INPUT_FILE"
        return
    fi
    local rel type mode path
    while IFS=$'\t' read -r rel type mode; do
        [ -n "$rel" ] || continue
        path="$root/$rel"
        case "$type" in
            f)
                printf 'file %s/%s %s %s\n' "$prefix" "$rel" \
                    "$(normalized_mode "$mode")" "$(sha256_file "$path")" \
                    >> "$INPUT_FILE" ;;
            l)
                printf 'link %s/%s -> %s\n' "$prefix" "$rel" \
                    "$(readlink "$path")" >> "$INPUT_FILE" ;;
            d)
                printf 'dir %s/%s 755\n' "$prefix" "$rel" >> "$INPUT_FILE" ;;
            *)
                printf 'node %s/%s %s\n' "$prefix" "$rel" "$type" \
                    >> "$INPUT_FILE" ;;
        esac
    done < <(cd "$root" && find . -mindepth 1 \
        \( -name .git -o -name .svn -o -name .hg -o -name .bzr -o -name CVS \) -prune -o \
        -printf '%p\t%y\t%m\n' | sed 's#^\./##' | LC_ALL=C sort)
}

# Parse arguments
while [ $# -gt 0 ]; do
    case "$1" in
        --pkg-name)
            PKG_NAME="$2"; shift 2 ;;
        --pkg-dir)
            PKG_DIR="$2"; shift 2 ;;
        --config)
            CONFIG_FILE="$2"; shift 2 ;;
        --state-dir)
            STATE_DIR="$2"; shift 2 ;;
        --log-dir|--hash-dir)
            LOG_DIR="$2"; shift 2 ;;
        --output)
            OUTPUT_FILE="$2"; shift 2 ;;
        --host-env)
            HOST_ENV=1; shift ;;
        --source)
            SOURCE_FILE="$2"; shift 2 ;;
        --local-src)
            LOCAL_SRC="$2"; shift 2 ;;
        --override-src)
            OVERRIDE_SRC="$2"; shift 2 ;;
        --external-root)
            external_value="$2"; shift 2
            case "$external_value" in
                *=*) ;;
                *) echo "ERROR: invalid --external-root value: $external_value" >&2; exit 1 ;;
            esac
            external_name="${external_value%%=*}"
            external_path="${external_value#*=}"
            while [ "${external_path%/}" != "$external_path" ] && [ "$external_path" != "/" ]; do
                external_path="${external_path%/}"
            done
            if [ -z "$external_name" ] || [ -z "$external_path" ]; then
                echo "ERROR: invalid --external-root value: $external_value" >&2
                exit 1
            fi
            EXTERNAL_ROOT_NAMES+=("$external_name")
            EXTERNAL_ROOT_PATHS+=("$external_path")
            ;;
        --patch)
            PATCH_FILES+=("$2"); shift 2 ;;
        --extra-file)
            EXTRA_FILES+=("$2"); shift 2 ;;
        --extra-source)
            EXTRA_SOURCES+=("$2"); shift 2 ;;
        --dep)
            DEPS+=("$2"); shift 2 ;;
        --canonical-root)
            canonical_value="$2"; shift 2
            case "$canonical_value" in
                *=*) ;;
                *) echo "ERROR: invalid --canonical-root value: $canonical_value" >&2; exit 1 ;;
            esac
            canonical_path_value="${canonical_value%%=*}"
            canonical_token="${canonical_value#*=}"
            while [ "${canonical_path_value%/}" != "$canonical_path_value" ] && [ "$canonical_path_value" != "/" ]; do
                canonical_path_value="${canonical_path_value%/}"
            done
            if [ -z "$canonical_path_value" ] || [ -z "$canonical_token" ]; then
                echo "ERROR: invalid --canonical-root value: $canonical_value" >&2
                exit 1
            fi
            CANONICAL_ROOT_PATHS+=("$canonical_path_value")
            CANONICAL_ROOT_TOKENS+=("$canonical_token")
            ;;
        --package-vars)
            PACKAGE_VARS_FILE="$2"; shift 2 ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            exit 1 ;;
    esac
done

# Validate required arguments
if [ -z "$PKG_NAME" ] || [ -z "$PKG_DIR" ] || [ -z "$CONFIG_FILE" ] || \
   [ -z "$STATE_DIR" ] || [ -z "$OUTPUT_FILE" ]; then
    echo "ERROR: missing required arguments" >&2
    echo "Usage: $0 --pkg-name <name> --pkg-dir <dir> --config <file> --state-dir <dir> --output <file> [--log-dir <dir>] [--source <file>] [--override-src <dir>] [--patch <file> ...] [--extra-file <file> ...] [--dep <name> ...]" >&2
    exit 1
fi

# Create temp directory for intermediate files
TMPDIR=$(mktemp -d /tmp/compute-hash.XXXXXX)
trap 'rm -rf "$TMPDIR"' EXIT

# Build path-to-token substitutions used to canonicalize package variable
# values. Sort roots by descending length so longer (nested) output paths are
# replaced before their parent directory.
VALUE_ROOT_PATHS=()
VALUE_ROOT_TOKENS=()
for i in "${!EXTERNAL_ROOT_PATHS[@]}"; do
    VALUE_ROOT_PATHS+=("${EXTERNAL_ROOT_PATHS[$i]}")
    VALUE_ROOT_TOKENS+=("@EXTERNAL@/${EXTERNAL_ROOT_NAMES[$i]}")
done
for i in "${!CANONICAL_ROOT_PATHS[@]}"; do
    VALUE_ROOT_PATHS+=("${CANONICAL_ROOT_PATHS[$i]}")
    VALUE_ROOT_TOKENS+=("${CANONICAL_ROOT_TOKENS[$i]}")
done
VALUE_ROOT_ORDER=()
if [ ${#VALUE_ROOT_PATHS[@]} -gt 0 ]; then
    mapfile -t VALUE_ROOT_ORDER < <(
        for i in "${!VALUE_ROOT_PATHS[@]}"; do
            printf '%d %d\n' "${#VALUE_ROOT_PATHS[$i]}" "$i"
        done | LC_ALL=C sort -rn | awk '{print $2}'
    )
fi

canonicalize_value() {
    local value="$1" i root token
    for i in "${VALUE_ROOT_ORDER[@]}"; do
        root="${VALUE_ROOT_PATHS[$i]}"
        token="${VALUE_ROOT_TOKENS[$i]}"
        [ -n "$root" ] || continue
        value="${value//"$root"/$token}"
    done
    printf '%s\n' "$value"
}

# Collect all input data into a single file for hashing
INPUT_FILE="$TMPDIR/input-data"
: >"$INPUT_FILE"  # Create/truncate

printf 'schema %s\n' "$SSTATE_HASH_SCHEMA" >> "$INPUT_FILE"

# 1. Recipe and all package-local assets: hash the whole package directory tree
echo "=== Package directory ===" >> "$INPUT_FILE"
printf 'section package-dir\n' >> "$INPUT_FILE"
if [ -d "$PKG_DIR" ]; then
    hash_tree "$PKG_DIR" "$(canonical_path "$PKG_DIR")"
else
    printf 'missing_pkg_dir %s\n' "$(canonical_path "$PKG_DIR")" >> "$INPUT_FILE"
fi

# 2. Patches (sorted for determinism)
echo "=== Patches ===" >> "$INPUT_FILE"
printf 'section patches\n' >> "$INPUT_FILE"
if [ ${#PATCH_FILES[@]} -gt 0 ]; then
    while IFS= read -r patch; do
        [ -n "$patch" ] || continue
        logical="$(canonical_path "$patch")"
        if [ -f "$patch" ]; then
            printf 'patch %s %s\n' "$logical" "$(sha256_file "$patch")" >> "$INPUT_FILE"
        elif [ -L "$patch" ]; then
            printf 'patch-link %s -> %s\n' "$logical" "$(readlink "$patch")" >> "$INPUT_FILE"
        else
            printf 'patch-missing %s\n' "$logical" >> "$INPUT_FILE"
        fi
    done < <(printf '%s\n' "${PATCH_FILES[@]}" | LC_ALL=C sort)
fi

# 3. Extra files referenced by the package configuration
#    (kconfig file/fragments, DTS files, board config, ...)
echo "=== Extra files ===" >> "$INPUT_FILE"
printf 'section extra-files\n' >> "$INPUT_FILE"
if [ ${#EXTRA_FILES[@]} -gt 0 ]; then
    while IFS= read -r extra; do
        [ -n "$extra" ] || continue
        logical="$(canonical_path "$extra")"
        if [ -d "$extra" ]; then
            hash_tree "$extra" "$logical"
        elif [ -L "$extra" ]; then
            printf 'link %s -> %s\n' "$logical" "$(readlink "$extra")" >> "$INPUT_FILE"
        elif [ -f "$extra" ]; then
            printf 'file %s %s %s\n' "$logical" \
                "$(normalized_mode "$(stat -c %a -- "$extra")")" \
                "$(sha256_file "$extra")" >> "$INPUT_FILE"
        else
            printf 'missing %s\n' "$logical" >> "$INPUT_FILE"
        fi
    done < <(printf '%s\n' "${EXTRA_FILES[@]}" | LC_ALL=C sort)
fi

# 4. Hash Buildroot config options. All options are hashed by default, with
#    explicit exclusions for options handled separately or not affecting
#    package output. Package-specific options and options referenced by
#    package recipe files are added back explicitly.
echo "=== Buildroot config ===" >> "$INPUT_FILE"
printf 'section config\n' >> "$INPUT_FILE"
if [ -f "$CONFIG_FILE" ]; then
    EXCLUDE_PATTERN=''
    for pattern in "${CONFIG_EXCLUDE_PATTERNS[@]}"; do
        if [ -z "$EXCLUDE_PATTERN" ]; then
            EXCLUDE_PATTERN="${pattern}"
        else
            EXCLUDE_PATTERN="${EXCLUDE_PATTERN}|${pattern}"
        fi
    done

    # Normalize away menu-comment lines and unrelated noise while keeping all
    # actual config values and "# ... is not set" entries.
    grep -E '^(BR2_[A-Za-z0-9_]+=|# BR2_[A-Za-z0-9_]+ is not set)' "$CONFIG_FILE" | \
        grep -Ev "^(${EXCLUDE_PATTERN})" > "$TMPDIR/config-global" || true

    # BR2_TARGET_OPTIMIZATION is a global build setting despite its prefix.
    grep -E '^BR2_TARGET_OPTIMIZATION=' "$CONFIG_FILE" >> "$TMPDIR/config-global" || true
    if ! grep -q '^BR2_TARGET_OPTIMIZATION=' "$TMPDIR/config-global"; then
        printf '# BR2_TARGET_OPTIMIZATION (absent from config)\n' >> "$TMPDIR/config-global"
    fi

    # Add package-specific config variables. Config keys are matched at
    # underscore boundaries so e.g. package "acl" matches BR2_PACKAGE_ACL and
    # BR2_PACKAGE_ACL_FOO, but not BR2_PACKAGE_LIBACL.
    RAWNAME="${PKG_NAME#host-}"
    TOKEN="$(printf '%s' "$RAWNAME" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9]/_/g')"
    : > "$TMPDIR/config-package"
    if [ -n "$TOKEN" ]; then
        PACKAGE_PATTERN="^(BR2_[A-Z0-9_]*_${TOKEN}(_|=)|BR2_${TOKEN}(_|=)|# BR2_[A-Z0-9_]*_${TOKEN}(_[A-Z0-9_]+)? is not set$|# BR2_${TOKEN}(_[A-Z0-9_]+)? is not set$)"
        grep -E "$PACKAGE_PATTERN" "$CONFIG_FILE" > "$TMPDIR/config-package" || true
    fi

    LC_ALL=C sort -u "$TMPDIR/config-global" "$TMPDIR/config-package" \
        > "$TMPDIR/config-filtered"
    if [ -s "$TMPDIR/config-filtered" ]; then
        cat "$TMPDIR/config-filtered" >> "$INPUT_FILE"
        echo "  ($(wc -l < "$TMPDIR/config-filtered") config variables)" >> "$INPUT_FILE"
    else
        echo "EMPTY_CONFIG" >> "$INPUT_FILE"
    fi
else
    echo "WARNING: config file not found: $CONFIG_FILE" >&2
    echo "NO_CONFIG" >> "$INPUT_FILE"
fi

# 4b. Config options referenced by package recipe files. A package can
#     condition its configure/build/install commands on a config option that
#     is neither a dependency nor matches the package name (for example,
#     cups-filters adds --enable-ghostscript based on BR2_PACKAGE_GHOSTSCRIPT,
#     while ghostscript is only a runtime dependency). Hash the values of all
#     BR2_ options referenced anywhere in the package directory so such changes
#     invalidate the package signature without hashing unrelated config.
echo "=== Package-referenced config ===" >> "$INPUT_FILE"
printf 'section package-config-refs\n' >> "$INPUT_FILE"
if [ -d "$PKG_DIR" ]; then
    { grep -rIhoE 'BR2_[A-Z0-9_]+' "$PKG_DIR" 2>/dev/null || true; } | \
        awk 'length($0) > 4 && $0 !~ /_$/ && !seen[$0]++' | \
        LC_ALL=C sort > "$TMPDIR/pkg-config-tokens"
    : > "$TMPDIR/config-refs"
    if [ -f "$CONFIG_FILE" ]; then
        while IFS= read -r token; do
            [ -n "$token" ] || continue
            line="$(grep -m1 -E "^${token}=" "$CONFIG_FILE" || true)"
            if [ -z "$line" ]; then
                line="$(grep -m1 -Fx "# ${token} is not set" "$CONFIG_FILE" || true)"
            fi
            case "$line" in
                BR2_EXTERNAL_*_PATH=*|BR2_EXTERNAL_*_DESC=*|BR2_GLOBAL_PATCH_DIR=*)
                    line="# ${token} (path option excluded)"
                    ;;
            esac
            if [ -n "$line" ]; then
                printf '%s\n' "$line" >> "$TMPDIR/config-refs"
            else
                printf '# %s (absent from config)\n' "$token" >> "$TMPDIR/config-refs"
            fi
        done < "$TMPDIR/pkg-config-tokens"
    else
        printf 'NO_CONFIG\n' >> "$TMPDIR/config-refs"
    fi
    if [ -s "$TMPDIR/config-refs" ]; then
        LC_ALL=C sort -u "$TMPDIR/config-refs" >> "$INPUT_FILE"
        echo "  ($(LC_ALL=C sort -u "$TMPDIR/config-refs" | wc -l) referenced config variables)" >> "$INPUT_FILE"
    else
        echo "EMPTY_PACKAGE_CONFIG_REFS" >> "$INPUT_FILE"
    fi
else
    echo "NO_PACKAGE_DIR" >> "$INPUT_FILE"
fi

# 4c. Expanded package-prefixed Make variables (for example CUPS_FILTERS_*).
#     These capture variable-derived recipe inputs that are not visible as
#     direct BR2_ references in package files. Output paths are canonicalized
#     to tokens so signatures stay output-directory independent.
echo "=== Package Make variables ===" >> "$INPUT_FILE"
printf 'section package-vars\n' >> "$INPUT_FILE"
if [ -n "$PACKAGE_VARS_FILE" ]; then
    if [ -f "$PACKAGE_VARS_FILE" ]; then
        {
            while IFS= read -r var_line; do
                [ -n "$var_line" ] || continue
                var_line="${var_line#"${var_line%%[![:space:]]*}"}"
                canonicalize_value "$var_line"
            done < "$PACKAGE_VARS_FILE"
        } | sed -E \
            -e "s/--jobserver-auth=(fifo|pipe):[^[:space:]'\"]+/--jobserver-auth=@JOBSERVER@/g" \
            -e 's/--jobserver-auth=[0-9,]+/--jobserver-auth=@JOBSERVER@/g' \
            -e 's/--jobserver-fds=[0-9,]+/--jobserver-fds=@JOBSERVER@/g' \
            -e 's/(^|[^[:alnum:]_])-j[0-9]+([^[:alnum:]_]|$)/\1-j@JOBS@\2/g' \
            -e 's/--jobs=[0-9]+/--jobs=@JOBS@/g' | \
            LC_ALL=C sort >> "$INPUT_FILE"
    else
        printf 'package-vars-missing %s\n' "$(canonical_path "$PACKAGE_VARS_FILE")" >> "$INPUT_FILE"
    fi
else
    printf 'NO_PACKAGE_VARS\n' >> "$INPUT_FILE"
fi

# 5. Host build environment fingerprint (host packages only)
if [ "$HOST_ENV" = 1 ]; then
    echo "=== Host environment ===" >> "$INPUT_FILE"
    printf 'section host-env\n' >> "$INPUT_FILE"
    if [ ! -x "$SCRIPT_DIR/sstate-host-env.sh" ]; then
        echo "ERROR: host environment fingerprint script not found" >&2
        exit 1
    fi
    if ! "$SCRIPT_DIR/sstate-host-env.sh" >> "$INPUT_FILE"; then
        echo "ERROR: failed to collect host environment fingerprint" >&2
        exit 1
    fi
fi

# 6. Source: main tarball, additional source files, or override source tree
#    The package .hash file is already covered by the recursive package
#    directory hash. Hashing the downloaded files by content as well detects
#    locally replaced or mismatched archives even if .hash is unchanged.
echo "=== Source ===" >> "$INPUT_FILE"
printf 'section source\n' >> "$INPUT_FILE"
if [ -n "$SOURCE_FILE" ]; then
    if [ -f "$SOURCE_FILE" ]; then
        printf 'source %s %s\n' "$(basename "$SOURCE_FILE")" "$(sha256_file "$SOURCE_FILE")" >> "$INPUT_FILE"
    else
        printf 'source-missing %s\n' "$(basename "$SOURCE_FILE")" >> "$INPUT_FILE"
    fi
fi
if [ ${#EXTRA_SOURCES[@]} -gt 0 ]; then
    while IFS= read -r extra; do
        [ -n "$extra" ] || continue
        if [ -f "$extra" ]; then
            printf 'extra-source %s %s\n' "$(basename "$extra")" "$(sha256_file "$extra")" >> "$INPUT_FILE"
        elif [ -L "$extra" ]; then
            printf 'extra-source-link %s -> %s\n' "$(basename "$extra")" "$(readlink "$extra")" >> "$INPUT_FILE"
        else
            printf 'extra-source-missing %s\n' "$(basename "$extra")" >> "$INPUT_FILE"
        fi
    done < <(printf '%s\n' "${EXTRA_SOURCES[@]}" | LC_ALL=C sort)
fi
if [ -n "$LOCAL_SRC" ]; then
    hash_tree "$LOCAL_SRC" "@LOCAL_SRC@"
fi
if [ -n "$OVERRIDE_SRC" ]; then
    hash_tree "$OVERRIDE_SRC" "@OVERRIDE_SRC@"
fi
if [ -z "$SOURCE_FILE" ] && [ ${#EXTRA_SOURCES[@]} -eq 0 ] && \
   [ -z "$LOCAL_SRC" ] && [ -z "$OVERRIDE_SRC" ]; then
    printf 'NO_SOURCE\n' >> "$INPUT_FILE"
fi

# 7. Dependency states (cascading invalidation). Dependencies are looked up in
#    the per-build state directory and must have been hashed already
#    (pkg-generic orders the dependency hash steps before this one).
echo "=== Dependencies ===" >> "$INPUT_FILE"
printf 'section deps\n' >> "$INPUT_FILE"
if [ ${#DEPS[@]} -gt 0 ]; then
    while IFS= read -r dep; do
        [ -n "$dep" ] || continue
        if [ -f "$STATE_DIR/${dep}.excluded" ]; then
            echo "ERROR: dependency '$dep' is excluded from sstate-cache" >&2
            exit 3
        fi
        dep_file="$STATE_DIR/${dep}.hash"
        if [ ! -f "$dep_file" ]; then
            echo "ERROR: state hash for dependency '$dep' not found: $dep_file" >&2
            echo "ERROR: dependencies must be hashed before '$PKG_NAME'" >&2
            exit 1
        fi
        dep_hash="$(tr -d '[:space:]' < "$dep_file")"
        if ! [[ "$dep_hash" =~ ^[0-9a-f]{64}$ ]]; then
            echo "ERROR: invalid state hash for dependency '$dep' in $dep_file" >&2
            exit 1
        fi
        printf 'dep %s %s\n' "$dep" "$dep_hash" >> "$INPUT_FILE"
    done < <(printf '%s\n' "${DEPS[@]}" | LC_ALL=C sort -u)
else
    printf 'NO_DEPENDENCIES\n' >> "$INPUT_FILE"
fi

# Compute final SHA256 hash
FINAL_HASH=$(sha256sum "$INPUT_FILE" | awk '{print $1}')

# Write hash to output file (atomic: write to tmp, then rename)
mkdir -p "$(dirname "$OUTPUT_FILE")" "$STATE_DIR"
printf '%s\n' "$FINAL_HASH" > "${OUTPUT_FILE}.tmp.$$"
mv -f "${OUTPUT_FILE}.tmp.$$" "$OUTPUT_FILE"

# Save per-build dependency state (atomic)
printf '%s\n' "$FINAL_HASH" > "${STATE_DIR}/${PKG_NAME}.hash.tmp.$$"
mv -f "${STATE_DIR}/${PKG_NAME}.hash.tmp.$$" "${STATE_DIR}/${PKG_NAME}.hash"

# Save debug log and record in the shared cache hash directory
if [ -n "$LOG_DIR" ]; then
    mkdir -p "$LOG_DIR"
    cp "$INPUT_FILE" "${LOG_DIR}/${PKG_NAME}-${FINAL_HASH}.log.tmp.$$"
    mv -f "${LOG_DIR}/${PKG_NAME}-${FINAL_HASH}.log.tmp.$$" "${LOG_DIR}/${PKG_NAME}-${FINAL_HASH}.log"
    printf '%s\n' "$FINAL_HASH" > "${LOG_DIR}/${PKG_NAME}-${FINAL_HASH}.hash.tmp.$$"
    mv -f "${LOG_DIR}/${PKG_NAME}-${FINAL_HASH}.hash.tmp.$$" "${LOG_DIR}/${PKG_NAME}-${FINAL_HASH}.hash"
fi

echo "$FINAL_HASH"
