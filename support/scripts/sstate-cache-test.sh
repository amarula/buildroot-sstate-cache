#!/usr/bin/env bash
# Test harness for the sstate-cache implementation.
#
# Usage:
#   sstate-cache-test.sh unit      Run fast unit tests (hash + manifest + capture)
#   sstate-cache-test.sh smoke     Build the minimal test config cold/warm/cross-O
#   sstate-cache-test.sh ppd       Test parallel builds with per-package directories
#   sstate-cache-test.sh external  Test external trees, local site, overrides and PPD
#   sstate-cache-test.sh kmod      Test out-of-tree kernel module after Linux cache hit
#   sstate-cache-test.sh all       Run unit, smoke, ppd, external and kmod tests
#
# Environment:
#   JOBS                 parallelism for build tests (default: 8)
#   SSTATE_TEST_KEEP=1   keep temporary directories and print their path
#
# The build tests use configs/sstate-cache-test_defconfig, which relies on a
# pre-installed ARM GNU aarch64 external toolchain. They build in temporary
# output directories and use temporary caches, so they never touch the
# normal output directory or user cache.

set -euo pipefail

TOPDIR=$(cd "$(dirname "$0")/../.." && pwd)
HASH_SCRIPT="$TOPDIR/support/scripts/compute-hash.sh"
CAPTURE_SCRIPT="$TOPDIR/support/scripts/sstate-artifacts.sh"
RELOCATE_SCRIPT="$TOPDIR/support/scripts/sstate-relocate.sh"
STATS_SCRIPT="$TOPDIR/support/scripts/sstate-stats.sh"
BENCH_SCRIPT="$TOPDIR/support/scripts/sstate-bench.sh"
BENCH_REPORT_SCRIPT="$TOPDIR/support/scripts/sstate-bench-report.py"
BENCH_PREFLIGHT_SCRIPT="$TOPDIR/support/scripts/sstate-bench-preflight.py"
BENCH_SUITE_SCRIPT="$TOPDIR/support/scripts/sstate-bench-suite.py"
DEFCONFIG="$TOPDIR/configs/sstate-cache-test_defconfig"
JOBS="${JOBS:-8}"

WORK=""
RECIPE_ORIG=()
RECIPE_BACKUP=()
cleanup() {
    local i
    if [ "${#RECIPE_ORIG[@]}" -gt 0 ]; then
        for i in "${!RECIPE_ORIG[@]}"; do
            if [ -f "${RECIPE_BACKUP[$i]}" ]; then
                cp -a "${RECIPE_BACKUP[$i]}" "${RECIPE_ORIG[$i]}"
            fi
        done
    fi
    if [ -n "$WORK" ] && [ -d "$WORK" ]; then
        if [ "${SSTATE_TEST_KEEP:-0}" = "1" ]; then
            echo "Kept test directory: $WORK"
        else
            rm -rf "$WORK"
        fi
    fi
}
trap cleanup EXIT

backup_file() {
    local path="$1"
    local backup
    backup="$WORK/backup.$(basename "$path").${#RECIPE_ORIG[@]}"
    cp -a "$path" "$backup"
    RECIPE_ORIG+=("$path")
    RECIPE_BACKUP+=("$backup")
}

restore_file() {
    local i
    if [ "${#RECIPE_ORIG[@]}" -gt 0 ]; then
        for i in "${!RECIPE_ORIG[@]}"; do
            cp -a "${RECIPE_BACKUP[$i]}" "${RECIPE_ORIG[$i]}"
        done
        RECIPE_ORIG=()
        RECIPE_BACKUP=()
    fi
}

hash_of() {
    awk -v p="$2" '$1 == p { print $2; exit }' "$1"
}

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

pass() {
    echo "PASS: $*"
}

assert_eq() {
    local a="$1" b="$2" msg="$3"
    if [ "$a" != "$b" ]; then
        fail "$msg (got '$a', expected '$b')"
    fi
}

assert_ne() {
    local a="$1" b="$2" msg="$3"
    if [ "$a" = "$b" ]; then
        fail "$msg (both '$a')"
    fi
}

# ---------------------------------------------------------------------------
# Unit tests
# ---------------------------------------------------------------------------

test_compute_hash_real() {
    echo "== compute-hash unit tests"
    local tmp="$WORK/hash"
    mkdir -p "$tmp"
    local root_a="$tmp/a" root_b="$tmp/b"
    local state="$tmp/state" logs="$tmp/logs"
    mkdir -p "$state" "$logs"
    printf '1111111111111111111111111111111111111111111111111111111111111111\n' > "$state/depa.hash"
    printf '2222222222222222222222222222222222222222222222222222222222222222\n' > "$state/depb.hash"

    for r in "$root_a" "$root_b"; do
        mkdir -p "$r/pkg" "$r/extra"
        cat > "$r/pkg/demo.mk" <<'EOF'
DEMO_VERSION = 1.0
EOF
        printf 'demo.hash\n' > "$r/pkg/demo.hash"
        printf 'patch content\n' > "$r/extra/0001-demo.patch"
        printf 'kconfig line\n' > "$r/extra/demo.config"
        printf 'source payload\n' > "$r/demo-1.0.tar.gz"
        cat > "$r/.config" <<'EOF'
BR2_ARCH="aarch64"
BR2_GCC_VERSION="15.3.0"
BR2_PACKAGE_DEMO_ENABLE=y
BR2_PACKAGE_DEMO_WITH_X="yes"
BR2_PACKAGE_OTHER=y
# BR2_PACKAGE_DEMO_DISABLED is not set
EOF
    done

    run_hash() {
        local r="$1" name="$2" state_dir="$3" out="$4"
        shift 4
        (cd "$r" && "$HASH_SCRIPT" \
            --pkg-name "$name" \
            --pkg-dir pkg \
            --config .config \
            --state-dir "$state_dir" \
            --log-dir "$logs" \
            --output "$out" \
            "$@")
    }

    local h_a h_b
    h_a=$(run_hash "$root_a" demo "$state" out-a \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    h_b=$(run_hash "$root_b" demo "$state" out-b \
        --source "$root_b/demo-1.0.tar.gz" \
        --patch "$root_b/extra/0001-demo.patch" \
        --extra-file "$root_b/extra/demo.config" \
        --dep depb --dep depa)
    assert_eq "$h_a" "$h_b" "hash must be independent of checkout path and dependency argument order"
    pass "hash is path-independent and deterministic"

    # No absolute build path may leak into the hashed input
    if grep -RFq "$root_a" "$logs" "$state"; then
        fail "absolute checkout path leaked into hash log"
    fi
    pass "hash input contains no absolute checkout paths"

    # The global patch directory path itself must not invalidate a package;
    # applicable global patch files are hashed as --patch inputs instead.
    printf 'BR2_GLOBAL_PATCH_DIR="/global-patch/a"\n' >> "$root_a/.config"
    local h_gp1 h_gp2
    h_gp1=$(run_hash "$root_a" demo "$state" out-gp1 \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    assert_eq "$h_a" "$h_gp1" \
        "BR2_GLOBAL_PATCH_DIR path must not change package hash"
    sed -i 's#^BR2_GLOBAL_PATCH_DIR=.*#BR2_GLOBAL_PATCH_DIR="/global-patch/b"#' \
        "$root_a/.config"
    h_gp2=$(run_hash "$root_a" demo "$state" out-gp2 \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    assert_eq "$h_gp1" "$h_gp2" \
        "different BR2_GLOBAL_PATCH_DIR paths must produce the same hash"
    sed -i '/^BR2_GLOBAL_PATCH_DIR=/d' "$root_a/.config"
    pass "global patch directory path does not invalidate package hashes"

    # Package-specific config must invalidate the hash
    sed -i 's/BR2_PACKAGE_DEMO_ENABLE=y/BR2_PACKAGE_DEMO_ENABLE=n/' "$root_a/.config"
    local h_cfg
    h_cfg=$(run_hash "$root_a" demo "$state" out-cfg \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    assert_ne "$h_a" "$h_cfg" "package-specific config change must change the hash"
    pass "package-specific config invalidates the hash"

    # Unrelated package config must not invalidate the hash
    sed -i 's/BR2_PACKAGE_DEMO_ENABLE=n/BR2_PACKAGE_DEMO_ENABLE=y/' "$root_a/.config"
    sed -i 's/BR2_PACKAGE_OTHER=y/BR2_PACKAGE_OTHER=n/' "$root_a/.config"
    local h_other
    h_other=$(run_hash "$root_a" demo "$state" out-other \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    assert_eq "$h_a" "$h_other" "unrelated package config must not change the hash"
    pass "unrelated package config does not invalidate the hash"

    # Extra referenced files (kconfig/fragments) must invalidate the hash
    printf 'kconfig line changed\n' > "$root_a/extra/demo.config"
    local h_extra
    h_extra=$(run_hash "$root_a" demo "$state" out-extra \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    assert_ne "$h_a" "$h_extra" "extra config file content change must change the hash"
    pass "extra referenced files invalidate the hash"

    # Dependency state must be read from the current per-build map only,
    # not from historical revisions.
    local h_dep1 h_dep2
    h_dep1=$(run_hash "$root_a" demo "$state" out-dep1 \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    printf '3333333333333333333333333333333333333333333333333333333333333333\n' > "$state/depa.hash"
    h_dep2=$(run_hash "$root_a" demo "$state" out-dep2 \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    assert_ne "$h_dep1" "$h_dep2" "dependency state change must change the hash"
    # Add an unrelated historical-style file in the state directory; it must
    # be ignored.
    printf 'deadhbeef\n' > "$state/depa-deadbeef.hash"
    local h_dep3
    h_dep3=$(run_hash "$root_a" demo "$state" out-dep3 \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    assert_eq "$h_dep2" "$h_dep3" "historical dependency hash files must be ignored"
    pass "dependency state is exact and history-independent"

    # Source tarball, patch and override source content changes must change
    # the hash.
    local h_src1 h_src2 h_patch1 h_patch2 h_ovr1 h_ovr2
    h_src1=$(run_hash "$root_a" demo "$state" out-src1 \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    printf 'source payload changed\n' > "$root_a/demo-1.0.tar.gz"
    h_src2=$(run_hash "$root_a" demo "$state" out-src2 \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    assert_ne "$h_src1" "$h_src2" "source content change must change the hash"
    pass "source content invalidates the hash"

    h_patch1=$(run_hash "$root_a" demo "$state" out-patch1 \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    printf 'patch content changed\n' > "$root_a/extra/0001-demo.patch"
    h_patch2=$(run_hash "$root_a" demo "$state" out-patch2 \
        --source "$root_a/demo-1.0.tar.gz" \
        --patch "$root_a/extra/0001-demo.patch" \
        --extra-file "$root_a/extra/demo.config" \
        --dep depa --dep depb)
    assert_ne "$h_patch1" "$h_patch2" "patch content change must change the hash"
    pass "patch content invalidates the hash"

    mkdir -p "$root_a/ovr"
    printf 'override file\n' > "$root_a/ovr/file.c"
    h_ovr1=$(run_hash "$root_a" demo "$state" out-ovr1 \
        --override-src "$root_a/ovr" --dep depa --dep depb)
    printf 'override file changed\n' > "$root_a/ovr/file.c"
    h_ovr2=$(run_hash "$root_a" demo "$state" out-ovr2 \
        --override-src "$root_a/ovr" --dep depa --dep depb)
    assert_ne "$h_ovr1" "$h_ovr2" "override source tree change must change the hash"
    pass "override source tree content invalidates the hash"

    # Missing dependency hash must fail clearly
    if run_hash "$root_a" demo "$state" out-missing --dep missingdep >/dev/null 2>&1; then
        fail "missing dependency hash should fail the hash computation"
    fi
    pass "missing dependency state is a hard error"

    # Package token matching must use underscore boundaries: package 'acl'
    # must not be invalidated by BR2_PACKAGE_LIBACL.
    mkdir -p "$root_a/pkg2"
    printf 'acl recipe\n' > "$root_a/pkg2/pkg2.mk"
    cat > "$root_a/.config" <<'EOF'
BR2_ARCH="aarch64"
BR2_PACKAGE_ACL=y
BR2_PACKAGE_LIBACL=y
EOF
    local h_acl1 h_acl2
    h_acl1=$(cd "$root_a" && "$HASH_SCRIPT" --pkg-name acl --pkg-dir pkg2 \
        --config .config --state-dir "$state" --log-dir "$logs" --output out-acl1)
    sed -i 's/BR2_PACKAGE_LIBACL=y/BR2_PACKAGE_LIBACL=n/' "$root_a/.config"
    h_acl2=$(cd "$root_a" && "$HASH_SCRIPT" --pkg-name acl --pkg-dir pkg2 \
        --config .config --state-dir "$state" --log-dir "$logs" --output out-acl2)
    assert_eq "$h_acl1" "$h_acl2" "package token must match at underscore boundaries"
    pass "package config token matching uses underscore boundaries"

    # Global configuration options are hashed by default (not only an
    # allowlist), so uncommon global options invalidate package signatures.
    mkdir -p "$root_a/pkgopt"
    printf 'option recipe\n' > "$root_a/pkgopt/demo.mk"
    cat > "$root_a/.config" <<'EOF'
BR2_ARCH="aarch64"
BR2_OPTIMIZE_2=y
EOF
    local h_opt1 h_opt2
    h_opt1=$(cd "$root_a" && "$HASH_SCRIPT" --pkg-name demo --pkg-dir pkgopt \
        --config .config --state-dir "$state" --log-dir "$logs" --output out-opt1)
    sed -i 's/^BR2_OPTIMIZE_2=y$/# BR2_OPTIMIZE_2 is not set/' "$root_a/.config"
    h_opt2=$(cd "$root_a" && "$HASH_SCRIPT" --pkg-name demo --pkg-dir pkgopt \
        --config .config --state-dir "$state" --log-dir "$logs" --output out-opt2)
    assert_ne "$h_opt1" "$h_opt2" \
        "global config option change must invalidate the package hash"
    pass "global config options are hashed by default"

    # A package recipe can condition its configure/build/install commands on
    # a config option that is neither a dependency nor matches the package
    # name (e.g. cups-filters using BR2_PACKAGE_GHOSTSCRIPT at configure time
    # although ghostscript is only a runtime dependency). Changing such an
    # option must invalidate the package hash.
    mkdir -p "$root_a/pkg3"
    cat > "$root_a/pkg3/cups-filters.mk" <<'EOF'
ifeq ($(BR2_PACKAGE_GHOSTSCRIPT),y)
CUPS_FILTERS_CONF_OPTS += --enable-ghostscript
else
CUPS_FILTERS_CONF_OPTS += --disable-ghostscript
endif
EOF
    cat > "$root_a/.config" <<'EOF'
BR2_ARCH="aarch64"
BR2_PACKAGE_GHOSTSCRIPT=y
EOF
    local h_cfgdep1 h_cfgdep2
    h_cfgdep1=$(cd "$root_a" && "$HASH_SCRIPT" --pkg-name cups-filters \
        --pkg-dir pkg3 --config .config --state-dir "$state" \
        --log-dir "$logs" --output out-cfgdep1)
    sed -i 's/^BR2_PACKAGE_GHOSTSCRIPT=y$/# BR2_PACKAGE_GHOSTSCRIPT is not set/' "$root_a/.config"
    h_cfgdep2=$(cd "$root_a" && "$HASH_SCRIPT" --pkg-name cups-filters \
        --pkg-dir pkg3 --config .config --state-dir "$state" \
        --log-dir "$logs" --output out-cfgdep2)
    assert_ne "$h_cfgdep1" "$h_cfgdep2" \
        "recipe-referenced config option change must invalidate the package hash"
    pass "recipe-referenced config options invalidate the package hash"

    # Expanded package-prefixed Make variables are hashed with output paths
    # canonicalized, covering variable-derived recipe inputs.
    mkdir -p "$root_a/pkgvars" "$root_b/pkgvars"
    printf 'vars recipe\n' > "$root_a/pkgvars/demo.mk"
    printf 'vars recipe\n' > "$root_b/pkgvars/demo.mk"
    printf 'BR2_ARCH="aarch64"\n' > "$root_a/.config"
    printf 'BR2_ARCH="aarch64"\n' > "$root_b/.config"
    printf 'DEMO_OPTS=--prefix=%s/host\n' "$root_a" > "$root_a/pkgvars.vars"
    printf 'DEMO_OPTS=--prefix=%s/host\n' "$root_b" > "$root_b/pkgvars.vars"
    printf "DEMO_HOOK=make MAKEFLAGS='-j8 --jobserver-auth=fifo:/tmp/GMfifo111 --no-print-directory'\n" \
        >> "$root_a/pkgvars.vars"
    printf "DEMO_HOOK=make MAKEFLAGS='-j16 --jobserver-auth=fifo:/tmp/GMfifo222 --no-print-directory'\n" \
        >> "$root_b/pkgvars.vars"
    local h_vars_a h_vars_b h_vars_c
    h_vars_a=$(cd "$root_a" && "$HASH_SCRIPT" --pkg-name demo \
        --pkg-dir pkgvars --config .config --state-dir "$state" \
        --log-dir "$logs" --output out-vars-a \
        --package-vars "$root_a/pkgvars.vars" \
        --canonical-root "$root_a/host=@HOST_DIR@" \
        --canonical-root "$root_a=@BASE_DIR@")
    h_vars_b=$(cd "$root_b" && "$HASH_SCRIPT" --pkg-name demo \
        --pkg-dir pkgvars --config .config --state-dir "$state" \
        --log-dir "$logs" --output out-vars-b \
        --package-vars "$root_b/pkgvars.vars" \
        --canonical-root "$root_b/host=@HOST_DIR@" \
        --canonical-root "$root_b=@BASE_DIR@")
    assert_eq "$h_vars_a" "$h_vars_b" \
        "package Make variable hashes must be output-path and jobserver independent"
    printf 'DEMO_OPTS=--prefix=%s/host --enable-foo\n' "$root_a" \
        > "$root_a/pkgvars.vars"
    printf "DEMO_HOOK=make MAKEFLAGS='-j8 --jobserver-auth=fifo:/tmp/GMfifo111 --no-print-directory'\n" \
        >> "$root_a/pkgvars.vars"
    h_vars_c=$(cd "$root_a" && "$HASH_SCRIPT" --pkg-name demo \
        --pkg-dir pkgvars --config .config --state-dir "$state" \
        --log-dir "$logs" --output out-vars-c \
        --package-vars "$root_a/pkgvars.vars" \
        --canonical-root "$root_a/host=@HOST_DIR@" \
        --canonical-root "$root_a=@BASE_DIR@")
    assert_ne "$h_vars_a" "$h_vars_c" \
        "package Make variable value change must invalidate the package hash"
    pass "package Make variables are hashed with canonical paths"
}

test_external_and_local_hash() {
    echo "== external tree and local source hash tests"
    local tmp="$WORK/ext-hash"
    local tree_a="$tmp/a/MYTREE"
    local tree_b="$tmp/b/MYTREE"
    local state="$tmp/state"
    local logs="$tmp/logs"
    mkdir -p "$state" "$logs"
    printf '1111111111111111111111111111111111111111111111111111111111111111\n' \
        > "$state/depa.hash"

    local t
    for t in "$tree_a" "$tree_b"; do
        mkdir -p "$t/package/demo/empty" "$t/package/demo/sub" \
            "$t/src/sub" "$t/src/.git"
        cat > "$t/package/demo/demo.mk" <<'EOF'
DEMO_VERSION = 1.0
DEMO_SITE = /some/path
DEMO_SITE_METHOD = local
EOF
        printf 'aux data\n' > "$t/package/demo/sub/asset.txt"
        printf '#!/bin/sh\necho aux\n' > "$t/package/demo/aux.sh"
        chmod 755 "$t/package/demo/aux.sh"
        printf 'include $(sort $(wildcard $(BR2_EXTERNAL_MYTREE_PATH)/package/*/*.mk))\n' \
            > "$t/external.mk"
        printf 'source\n' > "$t/src/main.c"
        printf 'ignored vcs metadata\n' > "$t/src/.git/config"
        cat > "$t/.config" <<EOF
BR2_ARCH="aarch64"
BR2_EXTERNAL_MYTREE_PATH="$t"
BR2_EXTERNAL_MYTREE_DESC="Test tree"
BR2_EXTERNAL_MYTREE_OPTION=y
BR2_PACKAGE_DEMO_ENABLE=y
EOF
    done

    run_ext_hash() {
        local tree="$1" out="$2"
        "$HASH_SCRIPT" \
            --pkg-name demo \
            --pkg-dir "$tree/package/demo" \
            --external-root "MYTREE=$tree" \
            --config "$tree/.config" \
            --state-dir "$state" \
            --log-dir "$logs" \
            --output "$out" \
            --extra-file "$tree/external.mk" \
            --local-src "$tree/src" \
            --dep depa
    }

    local h_a h_b h_new
    h_a=$(run_ext_hash "$tree_a" "$tmp/out-a")
    h_b=$(run_ext_hash "$tree_b" "$tmp/out-b")
    assert_eq "$h_a" "$h_b" "external tree path must not affect the hash"
    pass "external tree path is normalized and path-independent"

    if grep -RFq "$tmp" "$logs" "$state"; then
        fail "absolute external tree path leaked into hash logs"
    fi
    pass "external tree paths are canonicalized in hash logs"

    sed -i 's|^BR2_EXTERNAL_MYTREE_PATH=.*|BR2_EXTERNAL_MYTREE_PATH="/elsewhere"|;
            s|^BR2_EXTERNAL_MYTREE_DESC=.*|BR2_EXTERNAL_MYTREE_DESC="Other"|' \
        "$tree_a/.config"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-path")
    assert_eq "$h_a" "$h_new" "external tree path/description config must not affect hash"

    sed -i 's/^BR2_EXTERNAL_MYTREE_OPTION=y$/BR2_EXTERNAL_MYTREE_OPTION=n/' \
        "$tree_a/.config"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-extcfg")
    assert_ne "$h_a" "$h_new" "non-path external configuration must invalidate hash"
    sed -i 's/^BR2_EXTERNAL_MYTREE_OPTION=n$/BR2_EXTERNAL_MYTREE_OPTION=y/' \
        "$tree_a/.config"
    pass "external tree path is excluded while non-path options are hashed"

    printf 'aux data changed\n' > "$tree_a/package/demo/sub/asset.txt"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-asset")
    assert_ne "$h_a" "$h_new" "package-directory asset change must invalidate hash"
    printf 'aux data\n' > "$tree_a/package/demo/sub/asset.txt"

    chmod 644 "$tree_a/package/demo/aux.sh"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-mode")
    assert_ne "$h_a" "$h_new" "package-directory mode change must invalidate hash"
    local h_mode1
    h_mode1="$h_new"
    chmod 664 "$tree_a/package/demo/aux.sh"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-mode2")
    assert_eq "$h_mode1" "$h_new" \
        "non-executable permission spread must not affect hash"
    chmod 750 "$tree_a/package/demo/aux.sh"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-mode3")
    assert_eq "$h_a" "$h_new" "owner-executable mode must match 755"
    chmod 700 "$tree_a/package/demo/aux.sh"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-mode4")
    assert_eq "$h_a" "$h_new" "private executable must match 755"
    chmod 755 "$tree_a/package/demo/aux.sh"

    mkdir "$tree_a/package/demo/new-empty-dir"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-dir")
    assert_ne "$h_a" "$h_new" "new empty package-directory must invalidate hash"
    rmdir "$tree_a/package/demo/new-empty-dir"
    pass "package directory content, modes and directories are hashed recursively"

    printf 'changed make logic\n' >> "$tree_a/external.mk"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-extmk")
    assert_ne "$h_a" "$h_new" "external.mk content change must invalidate hash"
    printf 'include $(sort $(wildcard $(BR2_EXTERNAL_MYTREE_PATH)/package/*/*.mk))\n' \
        > "$tree_a/external.mk"

    printf 'source changed\n' > "$tree_a/src/main.c"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-localsrc")
    assert_ne "$h_a" "$h_new" "local source tree change must invalidate hash"
    printf 'source\n' > "$tree_a/src/main.c"

    printf 'more vcs metadata\n' > "$tree_a/src/.git/other"
    h_new=$(run_ext_hash "$tree_a" "$tmp/out-vcs")
    assert_eq "$h_a" "$h_new" "VCS metadata in local source must be ignored"
    pass "local source trees and external make fragments are hashed correctly"
}

test_host_env_hash() {
    echo "== host environment fingerprint tests"
    local tmp="$WORK/host-env"
    local state="$tmp/state"
    local logs="$tmp/logs"
    mkdir -p "$tmp/pkg" "$tmp/bin1" "$tmp/bin2" "$state" "$logs"
    printf 'DEMO_VERSION = 1.0\n' > "$tmp/pkg/demo.mk"
    cat > "$tmp/.config" <<'EOF'
BR2_ARCH="aarch64"
EOF

    local b ver
    for b in bin1 bin2; do
        if [ "$b" = bin1 ]; then ver=1.0; else ver=2.0; fi
        cat > "$tmp/$b/cc" <<EOF
#!/bin/sh
case "\$1" in
    --version) echo "cc version $ver" ;;
    -dumpmachine) echo "test-$b-linux-gnu" ;;
esac
EOF
        cat > "$tmp/$b/cxx" <<EOF
#!/bin/sh
echo "cxx version $ver"
EOF
        cat > "$tmp/$b/ld" <<EOF
#!/bin/sh
echo "ld version $ver"
EOF
        chmod +x "$tmp/$b/cc" "$tmp/$b/cxx" "$tmp/$b/ld"
    done

    run_host_hash() {
        local bin="$1" out="$2"
        shift 2
        (cd "$tmp" && \
            HOSTARCH="test-arch" \
            HOSTCC_NOCCACHE="$tmp/$bin/cc" \
            HOSTCXX_NOCCACHE="$tmp/$bin/cxx" \
            HOSTLD="$tmp/$bin/ld" \
            "$HASH_SCRIPT" --pkg-name demo --pkg-dir pkg \
                --config .config --state-dir "$state" --log-dir "$logs" \
                --output "$out" "$@")
    }

    local host1 host2 target1 target2
    host1=$(run_host_hash bin1 out-host1 --host-env)
    host2=$(run_host_hash bin2 out-host2 --host-env)
    assert_ne "$host1" "$host2" \
        "host package hash must change with host environment"

    target1=$(run_host_hash bin1 out-target1)
    target2=$(run_host_hash bin2 out-target2)
    assert_eq "$target1" "$target2" \
        "target package hash must not depend on host environment"

    if grep -RFq "$tmp" "$logs" "$state"; then
        fail "absolute host environment path leaked into hash logs"
    fi
    if ! grep -q '^section host-env$' "$logs/demo-$host1.log"; then
        fail "host package hash log lacks host-env section"
    fi
    if grep -q '^section host-env$' "$logs/demo-$target1.log"; then
        fail "target package hash log unexpectedly contains host-env section"
    fi
    pass "host environment fingerprint invalidates host packages only"
}

test_docker_run_cache_mount() {
    echo "== docker-run sstate cache mount tests"
    local tmp="$WORK/docker-run"
    local outdir="$tmp/out"
    local fake_home="$tmp/home"
    local fake_docker="$tmp/fake-docker"
    mkdir -p "$outdir" "$fake_home"
    cat > "$fake_docker" <<'EOF'
#!/bin/sh
printf '%s\n' "$@"
EOF
    chmod +x "$fake_docker"

    cat > "$outdir/.config" <<'EOF'
BR2_SSTATE_CACHE=y
BR2_SSTATE_CACHE_DIR="$(HOME)/sstate-cache-test-docker"
EOF
    local run_out
    run_out=$(HOME="$fake_home" BR2_DOCKER="$fake_docker" \
        "$TOPDIR/utils/docker-run" make O="$outdir" 2>/dev/null)
    assert_eq "$(printf '%s\n' "$run_out" | grep -c "^BR2_SSTATE_CACHE_DIR=$fake_home/sstate-cache-test-docker$")" \
        "1" "docker-run did not export the configured sstate cache directory"
    printf '%s\n' "$run_out" | \
        grep -Fq "type=bind,src=$fake_home/sstate-cache-test-docker,dst=$fake_home/sstate-cache-test-docker" \
        || fail "docker-run did not mount the sstate cache directory"
    [ -d "$fake_home/sstate-cache-test-docker" ] \
        || fail "docker-run did not create the sstate cache directory"

    local env_cache="$tmp/env-cache"
    run_out=$(HOME="$fake_home" BR2_DOCKER="$fake_docker" \
        BR2_SSTATE_CACHE_DIR="$env_cache" \
        "$TOPDIR/utils/docker-run" true 2>/dev/null)
    assert_eq "$(printf '%s\n' "$run_out" | grep -c "^BR2_SSTATE_CACHE_DIR=$env_cache$")" \
        "1" "docker-run did not honor BR2_SSTATE_CACHE_DIR from environment"
    printf '%s\n' "$run_out" | \
        grep -Fq "type=bind,src=$env_cache,dst=$env_cache" \
        || fail "docker-run did not mount BR2_SSTATE_CACHE_DIR from environment"
    pass "docker-run mounts and exports the sstate cache directory"
}

test_sstate_stats() {
    echo "== sstate-stats report tests"
    local tmp="$WORK/sstate-stats"
    mkdir -p "$tmp/build/hitpkg-1.0" "$tmp/build/misspkg-2.0" \
        "$tmp/build/exclpkg-3.0" "$tmp/cache/hashes"
    printf 'hitpkg\n' > "$tmp/build/hitpkg-1.0/.sstate-pkgname"
    printf 'h1\n' > "$tmp/build/hitpkg-1.0/.sstate-hash"
    : > "$tmp/build/hitpkg-1.0/.sstate-hit"
    printf 'misspkg\n' > "$tmp/build/misspkg-2.0/.sstate-pkgname"
    printf 'h2\n' > "$tmp/build/misspkg-2.0/.sstate-hash"
    printf 'exclpkg\n' > "$tmp/build/exclpkg-3.0/.sstate-pkgname"
    : > "$tmp/build/exclpkg-3.0/.sstate-excluded"
    : > "$tmp/cache/hitpkg-h1.manifest"
    : > "$tmp/cache/hitpkg-h1-target.tar.gz"
    : > "$tmp/cache/hashes/hitpkg-h1.hash"

    local out summary
    out=$("$STATS_SCRIPT" --build-dir "$tmp/build" --cache-dir "$tmp/cache")
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^cache-manifests: //p')" "1" \
        "sstate-stats did not report cache manifest count"
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^cache-artifacts: //p')" "1" \
        "sstate-stats did not report cache artifact count"
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^packages: //p')" "3" \
        "sstate-stats did not report build package count"
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^hits: //p')" "1" \
        "sstate-stats did not report hit count"
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^misses: //p')" "1" \
        "sstate-stats did not report miss count"
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^excluded: //p')" "1" \
        "sstate-stats did not report excluded count"
    printf '%s\n' "$out" | grep -qx '  hitpkg h1' \
        || fail "sstate-stats did not list restored package"
    printf '%s\n' "$out" | grep -qx '  misspkg h2' \
        || fail "sstate-stats did not list missed package"
    printf '%s\n' "$out" | grep -qx '  exclpkg' \
        || fail "sstate-stats did not list excluded package"

    summary=$("$STATS_SCRIPT" --build-dir "$tmp/build" --cache-dir "$tmp/cache" --summary)
    if printf '%s\n' "$summary" | grep -q '^restored-packages:'; then
        fail "sstate-stats --summary unexpectedly printed package lists"
    fi

    # Timing aggregates and machine-readable output formats.
    cat > "$tmp/timing.tsv" <<'EOF'
sstate-check	hitpkg	h1	hit	10	2	3	4	5	6	30
sstate-check	misspkg	h2	miss	11	0	0	0	0	0	12
sstate-check	exclpkg		excluded	0	0	0	0	0	0	1
sstate-check	forcepkg	h3	forced-miss	9	0	0	0	0	0	10
sstate-capture	misspkg	h2	1	20	2	25
sstate-filelist	hitpkg	h1	7
EOF
    out=$("$STATS_SCRIPT" --build-dir "$tmp/build" --cache-dir "$tmp/cache" \
        --timing-log "$tmp/timing.tsv")
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^timing-check-count: //p')" "4" \
        "sstate-stats did not report timing check count"
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^timing-check-total-ms: //p')" "53" \
        "sstate-stats did not aggregate check total time"
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^timing-check-hash-ms: //p')" "30" \
        "sstate-stats did not aggregate check hash time"
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^timing-capture-total-ms: //p')" "25" \
        "sstate-stats did not aggregate capture time"
    assert_eq "$(printf '%s\n' "$out" | sed -n 's/^timing-filelist-ms: //p')" "7" \
        "sstate-stats did not aggregate file-list time"

    local json tsv
    json=$("$STATS_SCRIPT" --build-dir "$tmp/build" --cache-dir "$tmp/cache" \
        --timing-log "$tmp/timing.tsv" --format json)
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$json" <<'PY'
import json
import sys
d = json.loads(sys.argv[1])
assert d["schema"] == "sstate-stats-v1"
assert d["cache"]["manifests"] == 1
assert d["cache"]["artifacts"] == 1
assert d["cache"]["hash_files"] == 1
assert d["build"]["packages"] == 3
assert d["build"]["hits"] == 1
assert d["build"]["misses"] == 1
assert d["build"]["excluded"] == 1
assert d["build"]["restored_packages"] == [{"name": "hitpkg", "hash": "h1"}]
assert d["build"]["missed_packages"] == [{"name": "misspkg", "hash": "h2"}]
assert d["build"]["excluded_packages"] == [{"name": "exclpkg", "hash": ""}]
t = d["timing"]
assert t["present"] is True
assert t["check"]["count"] == 4
assert t["check"]["hash_ms"] == 30
assert t["check"]["total_ms"] == 53
assert t["check"]["hits"] == 1
assert t["check"]["misses"] == 1
assert t["check"]["forced_misses"] == 1
assert t["check"]["excluded"] == 1
assert t["capture"]["count"] == 1
assert t["capture"]["total_ms"] == 25
assert t["filelist"]["count"] == 1
assert t["filelist"]["ms"] == 7
PY
    else
        printf '%s\n' "$json" | grep -q '"schema": "sstate-stats-v1"' \
            || fail "sstate-stats JSON output is missing schema"
    fi

    tsv=$("$STATS_SCRIPT" --build-dir "$tmp/build" --cache-dir "$tmp/cache" \
        --timing-log "$tmp/timing.tsv" --format tsv)
    assert_eq "$(printf '%s\n' "$tsv" | awk -F'\t' '$1 == "hits" { print $2 }')" "1" \
        "sstate-stats TSV did not report hit count"
    assert_eq "$(printf '%s\n' "$tsv" | awk -F'\t' '$1 == "timing-check-total-ms" { print $2 }')" "53" \
        "sstate-stats TSV did not report timing total"
    printf '%s\n' "$tsv" | grep -qx $'restored-package\thitpkg\th1' \
        || fail "sstate-stats TSV did not list restored package"
    summary=$("$STATS_SCRIPT" --build-dir "$tmp/build" --cache-dir "$tmp/cache" \
        --format tsv --summary)
    if printf '%s\n' "$summary" | grep -q '^restored-package'; then
        fail "sstate-stats TSV --summary unexpectedly printed package rows"
    fi
    pass "sstate-stats reports text/JSON/TSV statistics and timing aggregates"
}

test_sstate_bench() {
    echo "== sstate-bench dry-run and report tests"
    local tmp="$WORK/sstate-bench"
    mkdir -p "$tmp"
    local work="$tmp/work"

    local dry
    dry=$("$BENCH_SCRIPT" \
        --variant base=sstate-cache-test_defconfig \
        --variant pro=sstate-cache-test_defconfig \
        --work-dir "$work" \
        --scenarios no-sstate,cold,shared,warm,warm-clean \
        --drop-caches --drop-caches-cmd true \
        --allow-tmp --dry-run)
    if [ -e "$work" ]; then
        fail "sstate-bench --dry-run created the work directory"
    fi
    printf '%s\n' "$dry" | grep -q 'phase no-sstate-base:' \
        || fail "sstate-bench dry-run did not plan no-sstate baseline"
    printf '%s\n' "$dry" | grep -q 'phase cold-base:' \
        || fail "sstate-bench dry-run did not plan cold phase for first variant"
    printf '%s\n' "$dry" | grep -q 'phase shared-pro:' \
        || fail "sstate-bench dry-run did not plan shared phase for second variant"
    printf '%s\n' "$dry" | grep -q 'phase warm-base:' \
        || fail "sstate-bench dry-run did not plan warm phase"
    printf '%s\n' "$dry" | grep -q 'phase warm-clean-base:' \
        || fail "sstate-bench dry-run did not plan warm-clean phase"
    printf '%s\n' "$dry" | grep -q 'drop-caches: enabled before every timed phase' \
        || fail "sstate-bench dry-run did not report cache-drop configuration"
    pass "sstate-bench dry-run prints the complete scenario plan without touching disk"

    if "$BENCH_SCRIPT" --variant base=sstate-cache-test_defconfig \
        --work-dir /tmp/sstate-bench-test --dry-run >/dev/null 2>&1; then
        fail "sstate-bench accepted a work directory under /tmp"
    fi
    if "$BENCH_SCRIPT" --variant base=sstate-cache-test_defconfig \
        --work-dir "$work" --allow-tmp --scenarios warm --dry-run >/dev/null 2>&1; then
        fail "sstate-bench accepted an empty cache for a warm-only run"
    fi
    pass "sstate-bench rejects tmpfs work dirs and unpopulated warm caches"

    if ! command -v python3 >/dev/null 2>&1; then
        echo "SKIP: python3 not available for report tests"
        return 0
    fi

    # Build a small synthetic result set through sstate-stats.sh, then feed it
    # to sstate-bench-report.py in normal and comparison modes.
    local results="$tmp/results"
    local build="$tmp/build" cache="$tmp/cache"
    mkdir -p "$results" "$build/warmpkg-1.0" "$cache/hashes"
    printf 'warmpkg\n' > "$build/warmpkg-1.0/.sstate-pkgname"
    printf 'abc123\n' > "$build/warmpkg-1.0/.sstate-hash"
    : > "$build/warmpkg-1.0/.sstate-hit"
    : > "$cache/warmpkg-abc123.manifest"
    : > "$cache/warmpkg-abc123-target.tar.gz"
    : > "$cache/hashes/warmpkg-abc123.hash"
    cat > "$tmp/timing.tsv" <<'EOF'
sstate-check	warmpkg	abc123	hit	10	1	2	3	40	50	106
sstate-filelist	warmpkg	abc123	4
EOF
    "$STATS_SCRIPT" --build-dir "$build" --cache-dir "$cache" \
        --timing-log "$tmp/timing.tsv" --format json \
        > "$tmp/warm.stats.json"
    mkdir -p "$tmp/nostate-build" "$tmp/nostate-cache"
    "$STATS_SCRIPT" --build-dir "$tmp/nostate-build" \
        --cache-dir "$tmp/nostate-cache" --format json \
        > "$tmp/no-sstate.stats.json"

    cat > "$results/metadata.tsv" <<'EOF'
date	2026-01-01T00:00:00+00:00
git_commit	deadbeef
work_dir	/tmp/unused-work
results_dir	/tmp/unused-results
nproc	8
jobs	8
scenarios	no-sstate,warm
repeat	1
EOF
    printf 'phase\tvariant\tmode\trepeat\tdefconfig\toutput\tcache\tstart_epoch\tend_epoch\tduration_sec\trc\tstats_json\ttiming_tsv\tbuild_time_log\tlog\n' \
        > "$results/phases.tsv"
    printf 'no-sstate-base\tbase\tno-sstate\t1\tbase_defconfig\t%s\t%s\t0\t100\t100.000\t0\t%s\t\t\t%s\n' \
        "$tmp/nostate-build" "$tmp/nostate-cache" \
        "$tmp/no-sstate.stats.json" "$tmp/no-sstate.log" \
        >> "$results/phases.tsv"
    printf 'warm-base\tbase\twarm\t1\tbase_defconfig\t%s\t%s\t0\t25\t25.000\t0\t%s\t%s\t\t%s\n' \
        "$build" "$cache" "$tmp/warm.stats.json" "$tmp/timing.tsv" \
        "$tmp/warm.log" >> "$results/phases.tsv"

    python3 "$BENCH_REPORT_SCRIPT" \
        --results-dir "$results" \
        --phases-tsv "$results/phases.tsv" \
        --metadata-tsv "$results/metadata.tsv"
    python3 - "$results/results.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as handle:
    d = json.load(handle)
assert d["schema"] == "sstate-bench-v1"
assert d["metadata"]["git_commit"] == "deadbeef"
phases = {p["phase"]: p for p in d["phases"]}
warm = phases["warm-base"]
assert warm["duration_sec"] == 25.0
assert warm["stats"]["build"]["hits"] == 1
assert warm["timing"]["check_total_ms"] == 106
assert warm["timing"]["check_restore_ms"] == 40
assert warm["timing"]["check_relocate_ms"] == 50
assert warm["timing"]["filelist_ms"] == 4
assert abs(warm["savings"]["saved_sec"] - 75.0) < 0.001
assert abs(warm["savings"]["saved_pct"] - 75.0) < 0.001
assert abs(warm["savings"]["speedup"] - 4.0) < 0.001
PY
    grep -q $'^warm-base\tbase\twarm\t25.000\t0\t100.000\t75.000\t75.00\t4.00\t1' \
        "$results/results.tsv" \
        || fail "sstate-bench-report.py TSV savings row mismatch"
    grep -q '| warm-base | base | warm | 25.000 | 75.000s (75.0%, 4.00x)' \
        "$results/summary.md" \
        || fail "sstate-bench-report.py Markdown summary missing savings"
    pass "sstate-bench-report.py generates JSON, TSV and Markdown reports"

    local compare="$tmp/compare"
    mkdir -p "$compare"
    python3 "$BENCH_REPORT_SCRIPT" \
        --results-dir "$compare" \
        --phases-tsv "$results/phases.tsv" \
        --metadata-tsv "$results/metadata.tsv" \
        --compare "$results/results.json"
    python3 - "$compare/results.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as handle:
    d = json.load(handle)
comp = {c["phase"]: c for c in d["comparison"]}
assert "warm-base" in comp
assert abs(comp["warm-base"]["delta_sec"]) < 0.001
assert comp["warm-base"]["hits_delta"] == 0
assert comp["warm-base"]["timing_delta_ms"]["check_total_ms"] == 0
PY
    grep -q '## Comparison with baseline' "$compare/summary.md" \
        || fail "sstate-bench-report.py comparison section missing"
    pass "sstate-bench-report.py compares against a baseline results.json"
}

test_sstate_bench_suite() {
    echo "== sstate-bench-suite integrated selection/report tests"
    if ! command -v python3 >/dev/null 2>&1; then
        echo "SKIP: python3 not available for suite tests"
        return 0
    fi
    local tmp="$WORK/sstate-suite"
    mkdir -p "$tmp"

    # Auto-selection preflight on two identical configs; --dry-run must not
    # execute any build.
    "$BENCH_SUITE_SCRIPT" \
        --board a=sstate-cache-test_defconfig \
        --board b=sstate-cache-test_defconfig \
        --work-dir "$tmp/dry" \
        --allow-tmp --dry-run > "$tmp/dry.log" 2>&1 \
        || fail "sstate-bench-suite dry-run failed"
    grep -q 'group-1: a -> b' "$tmp/dry.log" \
        || fail "sstate-bench-suite auto-selection did not select the pair"
    [ -f "$tmp/dry/results/preflight.json" ] \
        || fail "sstate-bench-suite did not save preflight report"
    [ -f "$tmp/dry/results/selection.json" ] \
        || fail "sstate-bench-suite did not save selection report"
    pass "sstate-bench-suite auto-selects high-sharing boards and plans without building"

    # Explicit groups with reusable preflight report.
    "$BENCH_SUITE_SCRIPT" \
        --preflight-json "$tmp/dry/results/preflight.json" \
        --group custom=a,b \
        --work-dir "$tmp/custom" \
        --drop-caches --drop-caches-cmd true \
        --allow-tmp --dry-run > "$tmp/custom.log" 2>&1 \
        || fail "sstate-bench-suite explicit-group dry-run failed"
    grep -q 'custom: a -> b' "$tmp/custom.log" \
        || fail "sstate-bench-suite did not honor explicit group"
    grep -q -- '--drop-caches --drop-caches-cmd true' "$tmp/custom.log" \
        || fail "sstate-bench-suite did not forward cache-drop options"
    python3 - "$tmp/custom/results/selection.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as handle:
    d = json.load(handle)
assert d["mode"] == "explicit"
assert len(d["groups"]) == 1
assert d["groups"][0]["name"] == "custom"
assert d["groups"][0]["variants"] == ["a", "b"]
assert d["groups"][0]["predicted"][1]["predicted_hits"] == \
    d["groups"][0]["predicted"][1]["packages"]
PY
    pass "sstate-bench-suite supports explicit groups and preflight reuse"

    # Inject synthetic benchmark results and let the suite combine them.
    local results="$tmp/dry/results"
    local group_results="$results/groups/group-1"
    mkdir -p "$group_results"
    python3 - "$group_results/results.json" <<'PY'
import json
import sys

def phase(name, variant, mode, duration, hits, misses,
          restored, missed, baseline, saved, pct, speedup):
    return {
        "phase": name,
        "variant": variant,
        "mode": mode,
        "duration_sec": duration,
        "rc": 0,
        "stats": {
            "cache": {
                "dir": "/cache",
                "manifests": 2 if hits else 0,
                "artifacts": 0,
                "size_human": "0",
                "size_kb": 0,
                "hash_files": 0,
            },
            "build": {
                "dir": "/build",
                "packages": 2,
                "hits": hits,
                "misses": misses,
                "excluded": 0,
                "restored_packages": restored,
                "missed_packages": missed,
                "excluded_packages": [],
            },
        },
        "timing": {
            "check_total_ms": 12 if mode != "no-sstate" else 0,
            "check_restore_ms": 3 if mode != "no-sstate" else 0,
            "check_relocate_ms": 2 if mode != "no-sstate" else 0,
            "capture_total_ms": 0,
            "filelist_ms": 1 if mode == "shared" else 0,
        },
        "savings": {
            "baseline_sec": baseline,
            "saved_sec": saved,
            "saved_pct": pct,
            "speedup": speedup,
        },
        "logs": {},
    }

p1 = {"name": "pkg1", "hash": "h1"}
p2 = {"name": "pkg2", "hash": "h2"}
report = {
    "schema": "sstate-bench-v1",
    "metadata": {"git_commit": "deadbeef"},
    "phases": [
        phase("no-sstate-a", "a", "no-sstate", 100.0, 0, 0,
              [], [], None, None, None, None),
        phase("no-sstate-b", "b", "no-sstate", 110.0, 0, 0,
              [], [], None, None, None, None),
        phase("cold-a", "a", "cold", 80.0, 0, 2,
              [], [p1, p2], 100.0, 20.0, 20.0, 1.25),
        phase("shared-b", "b", "shared", 30.0, 2, 0,
              [p1, p2], [], 110.0, 80.0, 72.7272727, 3.6666667),
    ],
}
with open(sys.argv[1], "w") as handle:
    json.dump(report, handle, indent=2)
PY

    "$BENCH_SUITE_SCRIPT" \
        --preflight-json "$results/preflight.json" \
        --work-dir "$tmp/combine-work" \
        --results-dir "$results" \
        --allow-tmp > "$tmp/combine.log" 2>&1 \
        || fail "sstate-bench-suite combine failed: $(tail -5 "$tmp/combine.log")"
    for f in suite-results.json suite-matrix.tsv suite-chain.tsv \
             suite-packages.tsv suite-summary.md; do
        [ -s "$results/$f" ] || fail "sstate-bench-suite did not create $f"
    done
    python3 - "$results/suite-results.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as handle:
    d = json.load(handle)
assert d["schema"] == "sstate-bench-suite-v1"
assert len(d["groups"]) == 1
chain = d["groups"][0]["chain"]
assert chain["baseline_total_sec"] == 210.0
assert chain["chain_total_sec"] == 110.0
assert abs(chain["saved_sec"] - 100.0) < 0.001
assert abs(chain["saved_pct"] - 47.619) < 0.01
assert chain["hits"] == 2 and chain["misses"] == 2
assert chain["shared_phase_hits"] == 2
assert chain["shared_phase_misses"] == 0
assert abs(chain["shared_phase_hit_pct"] - 100.0) < 0.001
PY
    grep -q $'^group-1\tno-sstate-a\ta\tno-sstate' \
        "$results/suite-matrix.tsv" \
        || fail "sstate-bench-suite matrix TSV missing group row"
    grep -q $'^group-1\ta,b\t210.000\t110.000\t100.000' \
        "$results/suite-chain.tsv" \
        || fail "sstate-bench-suite chain TSV missing computed totals"
    [ "$(wc -l < "$results/suite-packages.tsv")" -eq 5 ] \
        || fail "sstate-bench-suite package matrix row count mismatch"
    grep -q 'Chain incremental summary' "$results/suite-summary.md" \
        || fail "sstate-bench-suite summary missing chain summary"
    pass "sstate-bench-suite combines group results into suite statistics"
}

test_manifest() {
    echo "== manifest helper unit tests"
    local tmp="$WORK/manifest"
    mkdir -p "$tmp"
    printf 'target-data' > "$tmp/demo-abc-target.tar.gz"
    printf 'host-data' > "$tmp/demo-abc-host.tar.gz"
    printf './removed/file\n' > "$tmp/demo.deleted"

    "$CAPTURE_SCRIPT" manifest-publish \
        --dir "$tmp" --package demo --hash abc --phases "target host" \
        --base-dir /old/base --host-dir /old/base/host \
        --staging-dir /old/base/host/sysroot --target-dir /old/base/target \
        --binaries-dir /old/base/images \
        --deletions "target:$tmp/demo.deleted"
    grep -qx 'sstate-manifest-v2' "$tmp/demo-abc.manifest" \
        || fail "manifest version is not v2"
    grep -qx 'origin-base-dir /old/base' "$tmp/demo-abc.manifest" \
        || fail "manifest lacks origin base dir"
    grep -qx 'deleted target ./removed/file' "$tmp/demo-abc.manifest" \
        || fail "manifest lacks deletion record"
    "$CAPTURE_SCRIPT" manifest-verify \
        --manifest "$tmp/demo-abc.manifest" --package demo --hash abc \
        --phases "target host" --dir "$tmp"
    pass "manifest publish/verify succeeds with origin and deletion metadata"

    if "$CAPTURE_SCRIPT" manifest-verify \
        --manifest "$tmp/demo-abc.manifest" --package demo --hash abc \
        --phases "target host staging" --dir "$tmp" 2>/dev/null; then
        fail "manifest-verify accepted a missing expected phase"
    fi
    pass "manifest-verify rejects missing phase"

    printf 'host-data-modified' > "$tmp/demo-abc-host.tar.gz"
    if "$CAPTURE_SCRIPT" manifest-verify \
        --manifest "$tmp/demo-abc.manifest" --package demo --hash abc \
        --phases "target host" --dir "$tmp" 2>/dev/null; then
        fail "manifest-verify accepted an artifact with wrong size"
    fi
    pass "manifest-verify rejects size-mismatched artifact"

    if "$CAPTURE_SCRIPT" manifest-publish \
        --dir "$tmp" --package demo --hash abc --phases "target missing" 2>/dev/null; then
        fail "manifest-publish accepted a missing artifact"
    fi
    pass "manifest-publish rejects missing artifact"
}

test_relocate() {
    local impl="python3"
    [ "${SSTATE_RELOCATE_BASH:-0}" = "1" ] && impl="bash fallback"
    echo "== relocation unit tests ($impl)"
    local variant="${SSTATE_RELOCATE_BASH:+bash}"
    local tmp="$WORK/relocate${variant:+-$variant}"
    local old_base="$tmp/old-base"
    local old_host="$old_base/host"
    local old_staging="$old_host/sysroot"
    local old_target="$old_base/target"
    local old_binaries="$old_base/images"
    local new_base="$tmp/new-base"
    local new_host="$new_base/host"
    local new_staging="$new_host/sysroot"
    local new_target="$new_base/target"
    local new_binaries="$new_base/images"
    local cache="$tmp/cache"

    mkdir -p "$tmp/src/host/share" "$cache"
    cat > "$tmp/src/host/share/demo.pc" <<EOF
prefix=$old_host
libdir=$old_staging/usr/lib
target=$old_target/usr
base=$old_base
EOF
    chmod 0444 "$tmp/src/host/share/demo.pc"
    ln -s "$old_host/share/real" "$tmp/src/host/share/abs-link"
    ln -s demo.pc "$tmp/src/host/share/rel-link"
    printf '\x00\x01\x02\x03binary\n' > "$tmp/src/host/share/data.bin"
    ( cd "$tmp/src/host" && tar czf "$cache/demo-abc-host.tar.gz" \
        ./share/demo.pc ./share/abs-link ./share/rel-link ./share/data.bin )
    "$CAPTURE_SCRIPT" manifest-publish \
        --dir "$cache" --package demo --hash abc --phases "host" \
        --base-dir "$old_base" --host-dir "$old_host" \
        --staging-dir "$old_staging" --target-dir "$old_target" \
        --binaries-dir "$old_binaries"
    "$CAPTURE_SCRIPT" restore --tarball "$cache/demo-abc-host.tar.gz" \
        --dest "$new_host"
    "$RELOCATE_SCRIPT" \
        --manifest "$cache/demo-abc.manifest" \
        --new-base-dir "$new_base" --new-host-dir "$new_host" \
        --new-staging-dir "$new_staging" --new-target-dir "$new_target" \
        --new-binaries-dir "$new_binaries" \
        --patchelf "$tmp/nonexistent-patchelf" 2>"$tmp/relocate.err"

    local expected
    expected=$(printf 'prefix=%s\nlibdir=%s/usr/lib\ntarget=%s/usr\nbase=%s' \
        "$new_host" "$new_staging" "$new_target" "$new_base")
    assert_eq "$(cat "$new_host/share/demo.pc")" "$expected" \
        "text file paths were not relocated correctly"
    assert_eq "$(readlink "$new_host/share/abs-link")" "$new_host/share/real" \
        "absolute symlink target was not relocated"
    assert_eq "$(readlink "$new_host/share/rel-link")" "demo.pc" \
        "relative symlink target was changed"
    assert_eq "$(stat -c %a "$new_host/share/demo.pc")" "444" \
        "file mode was not preserved during relocation"
    [ ! -s "$tmp/relocate.err" ] \
        || fail "relocation emitted warnings for binary files: $(cat "$tmp/relocate.err")"
    cmp -s "$tmp/src/host/share/data.bin" "$new_host/share/data.bin" \
        || fail "binary file was modified by relocation"
    pass "text paths and absolute symlinks relocate from manifest origin to new output"

    # New output paths must not be re-processed by later origin mappings,
    # even when a new path contains an old path as a prefix.
    local nested_base="$tmp/new-base-extended"
    local nested_host="$nested_base/host"
    local nested_staging="$nested_host/sysroot"
    local nested_target="$nested_base/target"
    local nested_binaries="$nested_base/images"
    local nested_restore="$tmp/restore-nested"
    mkdir -p "$nested_restore"
    chmod 644 "$tmp/src/host/share/demo.pc"
    cat > "$tmp/src/host/share/demo.pc" <<EOF
prefix=$old_host
libdir=$old_staging/usr/lib
target=$old_target/usr
base=$old_base
EOF
    ln -sfn "$old_host/share/real" "$tmp/src/host/share/abs-link"
    ( cd "$tmp/src/host" && tar czf "$tmp/demo-nested.tar.gz" \
        ./share/demo.pc ./share/abs-link )
    "$CAPTURE_SCRIPT" restore --tarball "$tmp/demo-nested.tar.gz" \
        --dest "$nested_host"
    "$RELOCATE_SCRIPT" \
        --manifest "$cache/demo-abc.manifest" \
        --new-base-dir "$nested_base" --new-host-dir "$nested_host" \
        --new-staging-dir "$nested_staging" --new-target-dir "$nested_target" \
        --new-binaries-dir "$nested_binaries" \
        --patchelf "$tmp/nonexistent-patchelf"
    assert_eq "$(cat "$nested_host/share/demo.pc")" \
        "$(printf 'prefix=%s\nlibdir=%s/usr/lib\ntarget=%s/usr\nbase=%s' \
            "$nested_host" "$nested_staging" "$nested_target" "$nested_base")" \
        "nested new output paths were not relocated correctly"
    assert_eq "$(readlink "$nested_host/share/abs-link")" "$nested_host/share/real" \
        "nested new output path symlink was not relocated correctly"
    pass "relocation is single-pass when new paths contain old paths as prefixes"
}

test_capture() {
    echo "== capture/restore helper unit tests"
    local tmp="$WORK/capture"
    mkdir -p "$tmp/dest/sub" "$tmp/restore"
    printf 'file-a\n' > "$tmp/dest/sub/a.txt"
    printf 'pkg,./sub/a.txt\n' > "$tmp/filelist.txt"
    "$CAPTURE_SCRIPT" capture --file-list "$tmp/filelist.txt" \
        --output "$tmp/out.tar.gz" --dest "$tmp/dest"
    "$CAPTURE_SCRIPT" restore --tarball "$tmp/out.tar.gz" --dest "$tmp/restore"
    assert_eq "$(cat "$tmp/restore/sub/a.txt")" "file-a" "filelist capture/restore roundtrip"
    pass "filelist capture and restore roundtrip"

    mkdir -p "$tmp/hardlink-dep" "$tmp/hardlink-src" "$tmp/hardlink-restore"
    printf 'old-content\n' > "$tmp/hardlink-dep/file.txt"
    ln "$tmp/hardlink-dep/file.txt" "$tmp/hardlink-restore/file.txt"
    printf 'new-content\n' > "$tmp/hardlink-src/file.txt"
    ( cd "$tmp/hardlink-src" && tar czf "$tmp/hardlink.tar.gz" ./file.txt )
    "$CAPTURE_SCRIPT" restore --tarball "$tmp/hardlink.tar.gz" \
        --dest "$tmp/hardlink-restore"
    assert_eq "$(cat "$tmp/hardlink-restore/file.txt")" "new-content" \
        "hardlink-safe restore did not install new content"
    assert_eq "$(cat "$tmp/hardlink-dep/file.txt")" "old-content" \
        "restore modified a hardlinked dependency file"
    pass "restore unlinks hardlinked destination files before extraction"

    "$CAPTURE_SCRIPT" filelist --tarball "$tmp/out.tar.gz" \
        --package pkg --output "$tmp/reconstructed.txt"
    assert_eq "$(cat "$tmp/reconstructed.txt")" "pkg,./sub/a.txt" \
        "filelist reconstruction from tarball"
    pass "package file list reconstruction"

    mkdir -p "$tmp/dest/empty" "$tmp/restore-dirs"
    printf 'pkg,./sub/a.txt\npkg,./empty\n' > "$tmp/filelist-dirs.txt"
    "$CAPTURE_SCRIPT" capture --file-list "$tmp/filelist-dirs.txt" \
        --output "$tmp/out-dirs.tar.gz" --dest "$tmp/dest"
    "$CAPTURE_SCRIPT" restore --tarball "$tmp/out-dirs.tar.gz" \
        --dest "$tmp/restore-dirs"
    [ -d "$tmp/restore-dirs/empty" ] \
        || fail "directory entry was not restored from tarball"
    "$CAPTURE_SCRIPT" filelist --tarball "$tmp/out-dirs.tar.gz" \
        --package pkg --output "$tmp/reconstructed-dirs.txt"
    assert_eq "$(cat "$tmp/reconstructed-dirs.txt")" "pkg,./sub/a.txt" \
        "directory entries excluded from reconstructed file list"
    pass "newly created directories are captured and restored without polluting file lists"

    printf 'header-without-path\n' > "$tmp/filelist-empty.txt"
    "$CAPTURE_SCRIPT" capture --file-list "$tmp/filelist-empty.txt" \
        --output "$tmp/out-empty.tar.gz" --dest "$tmp/dest"
    if [ -n "$(tar tzf "$tmp/out-empty.tar.gz")" ]; then
        fail "empty filelist capture produced non-empty tarball"
    fi
    pass "empty filelist produces an empty valid tarball"

}

# ---------------------------------------------------------------------------
# Smoke tests
# ---------------------------------------------------------------------------

snapshot_hashes() {
    local out="$1"
    (cd "$out/build" && for f in */.sstate-hash; do
        [ -f "$f" ] || continue
        local d
        d=$(dirname "$f")
        printf '%s %s\n' "$(tr -d '\n' < "$d/.sstate-pkgname")" "$(tr -d '\n' < "$f")"
    done | LC_ALL=C sort) > "$2"
}

snapshot_filelists() {
    local out="$1"
    (cd "$out/build" && for f in */.files-list*.txt; do
        [ -f "$f" ] || continue
        printf '== %s\n' "$f"
        LC_ALL=C sort "$f"
    done) > "$2"
}

assert_hits_were_restore_only() {
    local log="$1"
    grep -aq "Skipping configure (sstate cache hit)" "$log" \
        || fail "hit build did not skip configure"
    grep -aq "Skipping building (sstate cache hit)" "$log" \
        || fail "hit build did not skip build"
    grep -aq "Skipping install to target (sstate cache hit)" "$log" \
        || fail "hit build did not skip target install"
    if grep -aqE '>>> .* (Configuring|Building|Installing to (target|host|staging|images))' "$log"; then
        fail "hit build executed configure/build/install commands"
    fi
    if grep -aq "Fixing libtool files" "$log"; then
        fail "hit build executed staging post-install fixups"
    fi
}

verify_cache_manifests() {
    local cache="$1"
    local m pkg hash phases
    local count=0
    for m in "$cache"/*.manifest; do
        [ -f "$m" ] || continue
        pkg=$(awk '$1 == "package" { print $2; exit }' "$m")
        hash=$(awk '$1 == "hash" { print $2; exit }' "$m")
        phases=$(awk '$1 == "phase" { printf "%s ", $2 }' "$m")
        [ -n "$pkg" ] && [ -n "$hash" ] || fail "malformed manifest: $m"
        if grep -qE '^deleted [^ ]+ (\.git/|.*\.\./|/)' "$m"; then
            fail "manifest contains suspicious deletion path: $m"
        fi
        "$CAPTURE_SCRIPT" manifest-verify --manifest "$m" \
            --package "$pkg" --hash "$hash" --phases "$phases" --dir "$cache" \
            || fail "manifest verification failed: $m"
        count=$((count + 1))
    done
    [ "$count" -gt 0 ] || fail "no cache manifests were produced"
    echo "$count"
}

build_config() {
    local out="$1" log="$2" cache="${3:-$CACHE}" defconfig="${4:-$DEFCONFIG}"
    local external="${5:-}"
    local -a ext_args=()
    [ -z "$external" ] || ext_args+=("BR2_EXTERNAL=$external")
    make -s -C "$TOPDIR" O="$out" BR2_DEFCONFIG="$defconfig" \
        "${ext_args[@]}" defconfig > "$out.defconfig.log" 2>&1
    if ! BR2_SSTATE_CACHE_DIR="$cache" make -C "$TOPDIR" O="$out" -j"$JOBS" \
        "${ext_args[@]}" > "$log" 2>&1; then
        tail -60 "$log" >&2
        fail "build failed for $out"
    fi
}

clean_and_build() {
    local out="$1" log="$2" cache="${3:-$CACHE}" external="${4:-}"
    local -a ext_args=()
    [ -z "$external" ] || ext_args+=("BR2_EXTERNAL=$external")
    make -s -C "$TOPDIR" O="$out" "${ext_args[@]}" clean > "$log.clean" 2>&1
    if ! BR2_SSTATE_CACHE_DIR="$cache" make -C "$TOPDIR" O="$out" -j"$JOBS" \
        "${ext_args[@]}" > "$log" 2>&1; then
        tail -60 "$log" >&2
        fail "clean_and_build failed for $out"
    fi
}

assert_relocated() {
    local old="$1" new="$2"

    local stale
    stale=$(grep -RIlF -- "$old" "$new/host" "$new/target" 2>/dev/null | head -n1 || true)
    if [ -n "$stale" ]; then
        fail "restored text file still contains old build path: $stale"
    fi

    if command -v readelf >/dev/null 2>&1; then
        local f bad=""
        while IFS= read -r -d '' f; do
            if readelf -d -W "$f" 2>/dev/null | \
               grep -E 'RPATH|RUNPATH' | grep -Fq -- "$old"; then
                bad="$f"
                break
            fi
        done < <(find "$new/host" "$new/target" -type f \
                    \( -perm -111 -o -name '*.so*' \) -print0 2>/dev/null)
        if [ -n "$bad" ]; then
            fail "restored ELF still has old RPATH/build path: $bad"
        fi
    fi

    "$new/host/bin/patchelf" --version >/dev/null 2>&1 \
        || fail "restored patchelf does not execute"
    "$new/host/bin/aarch64-none-linux-gnu-gcc" --version >/dev/null 2>&1 \
        || fail "restored external toolchain wrapper does not execute"
    pass "restored files relocated; host tools execute from the new output directory"
}

test_smoke() {
    echo "== smoke tests (minimal config)"
    [ -f "$DEFCONFIG" ] || fail "missing $DEFCONFIG"
    if [ ! -x /opt/gcc-arm-9.2-2019.12-x86_64-aarch64-none-linux-gnu/bin/aarch64-none-linux-gnu-gcc ]; then
        echo "SKIP: preinstalled ARM GNU aarch64 toolchain not available"
        return 0
    fi

    local tmp="$WORK/smoke"
    mkdir -p "$tmp"
    CACHE="$tmp/cache"
    local out="$tmp/cfg1"
    local out2="$tmp/cfg2"

    echo "-- cold build"
    local timing_log="$out/build/sstate-timing.tsv"
    SSTATE_TIMING=1 SSTATE_TIMING_LOG="$timing_log" \
        build_config "$out" "$tmp/cold.log"
    [ -s "$timing_log" ] || fail "SSTATE_TIMING=1 did not create timing log"
    awk -F'\t' '$1 == "sstate-check" && $4 == "miss" { n++ } END { exit !(n > 0) }' \
        "$timing_log" || fail "cold timing log did not record check misses"
    awk -F'\t' '$1 == "sstate-check" && $4 == "hit" { n++ } END { exit !(n == 0) }' \
        "$timing_log" || fail "cold timing log unexpectedly recorded check hits"
    awk -F'\t' '$1 == "sstate-capture" { n++ } END { exit !(n > 0) }' \
        "$timing_log" || fail "cold timing log did not record capture phases"
    local n_manifests
    n_manifests=$(verify_cache_manifests "$CACHE")
    echo "   manifests: $n_manifests"
    snapshot_hashes "$out" "$tmp/hashes-cold.txt"
    snapshot_filelists "$out" "$tmp/filelists-cold.txt"
    [ -s "$tmp/hashes-cold.txt" ] || fail "no package hashes recorded"
    if grep -RFq "$tmp" "$CACHE/hashes"/*.log; then
        fail "absolute test directory path leaked into hash logs"
    fi
    grep -aq "sstate cache miss - rebuilding (hash " "$tmp/cold.log" \
        || fail "cold build did not log sstate cache miss messages"
    pass "cold build produced valid cache manifests and path-independent hashes"

    echo "-- warm rebuild after make clean"
    make -s -C "$TOPDIR" O="$out" clean > "$tmp/clean.log" 2>&1
    BR2_SSTATE_CACHE_DIR="$CACHE" make -C "$TOPDIR" O="$out" -j"$JOBS" \
        SSTATE_TIMING=1 SSTATE_TIMING_LOG="$timing_log" \
        > "$tmp/warm.log" 2>&1
    [ -s "$timing_log" ] || fail "warm build did not create timing log"
    awk -F'\t' '$1 == "sstate-check" && $4 == "hit" { n++ } END { exit !(n > 0) }' \
        "$timing_log" || fail "warm timing log did not record check hits"
    awk -F'\t' '$1 == "sstate-filelist" { n++ } END { exit !(n > 0) }' \
        "$timing_log" || fail "warm timing log did not record file-list restores"
    awk -F'\t' '$1 == "sstate-capture" { n++ } END { exit !(n == 0) }' \
        "$timing_log" || fail "warm timing log unexpectedly recorded captures"
    snapshot_hashes "$out" "$tmp/hashes-warm.txt"
    diff -u "$tmp/hashes-cold.txt" "$tmp/hashes-warm.txt" \
        || fail "package hashes changed between cold and warm builds"
    snapshot_filelists "$out" "$tmp/filelists-warm.txt"
    diff -u "$tmp/filelists-cold.txt" "$tmp/filelists-warm.txt" \
        || fail "package file lists changed on cache hit"
    assert_hits_were_restore_only "$tmp/warm.log"
    [ -s "$out/build/packages-file-list.txt" ] \
        || fail "packages-file-list.txt missing after warm build"
    grep -q '^busybox,' "$out/build/packages-file-list.txt" \
        || fail "busybox missing from packages-file-list.txt after warm build"
    local hits
    hits=$(grep -c "sstate cache hit - restoring artifacts" "$tmp/warm.log" || true)
    [ "$hits" -gt 0 ] || fail "warm rebuild did not use the cache"
    verify_cache_manifests "$CACHE" >/dev/null
    pass "warm rebuild reused cache restore-only with identical signatures and file lists ($hits hits)"

    BR2_SSTATE_CACHE_DIR="$CACHE" make -s -C "$TOPDIR" O="$out" sstate-stats \
        > "$tmp/stats.log" 2>&1
    local stats_hits
    stats_hits=$(sed -n 's/^hits: //p' "$tmp/stats.log")
    [ -n "$stats_hits" ] && [ "$stats_hits" -gt 0 ] \
        || fail "sstate-stats did not report cache hits after warm build"
    grep -q '^cache-manifests: ' "$tmp/stats.log" \
        || fail "sstate-stats did not report cache directory statistics"
    grep -q '^  busybox ' "$tmp/stats.log" \
        || fail "sstate-stats did not list restored busybox package"
    local stats_timing
    stats_timing=$(sed -n 's/^timing-check-total-ms: //p' "$tmp/stats.log")
    [ -n "$stats_timing" ] && [ "$stats_timing" -gt 0 ] \
        || fail "sstate-stats did not report timing aggregates from build log"
    grep -q '^timing-check-count: [1-9]' "$tmp/stats.log" \
        || fail "sstate-stats did not report timing check count from build log"
    pass "sstate-stats reports cache, restored package and timing statistics"

    echo "-- second output directory with the same cache"
    # Move the origin output directory away so that stale absolute paths would
    # actually be observable during the cross-output build.
    mv "$out" "$out-retired"
    build_config "$out2" "$tmp/cross.log"
    snapshot_hashes "$out2" "$tmp/hashes-cross.txt"
    diff -u "$tmp/hashes-cold.txt" "$tmp/hashes-cross.txt" \
        || fail "package hashes differ across output directories"
    snapshot_filelists "$out2" "$tmp/filelists-cross.txt"
    diff -u "$tmp/filelists-cold.txt" "$tmp/filelists-cross.txt" \
        || fail "package file lists differ across output directories"
    assert_hits_were_restore_only "$tmp/cross.log"
    if grep -aq "WARNING: sstate relocation failed" "$tmp/cross.log"; then
        fail "sstate relocation reported an error in cross-output build"
    fi
    hits=$(grep -c "sstate cache hit - restoring artifacts" "$tmp/cross.log" || true)
    [ "$hits" -gt 0 ] || fail "second output directory did not use the cache"
    if grep -aqE 'Error [0-9]+$' "$tmp/cross.log"; then
        fail "second output directory build logged an error"
    fi
    assert_relocated "$out" "$out2"
    mv "$out-retired" "$out"
    pass "cross-output build used cache restore-only with identical signatures and file lists ($hits hits)"

    echo "-- corrupt artifact is detected and rebuilt"
    # Pick a package with a non-empty target or host tarball and truncate it.
    local -a all_manifests
    all_manifests=("$CACHE"/*.manifest)
    local victim_manifest victim_pkg victim_hash victim_phase victim_art
    victim_manifest="${all_manifests[0]}"
    victim_pkg=$(awk '$1 == "package" { print $2; exit }' "$victim_manifest")
    victim_hash=$(awk '$1 == "hash" { print $2; exit }' "$victim_manifest")
    victim_phase=$(awk '$1 == "phase" { print $2; exit }' "$victim_manifest")
    victim_art="$CACHE/$victim_pkg-$victim_hash-$victim_phase.tar.gz"
    printf 'truncated' > "$victim_art"
    make -s -C "$TOPDIR" O="$out2" clean > "$tmp/clean2.log" 2>&1
    BR2_SSTATE_CACHE_DIR="$CACHE" make -C "$TOPDIR" O="$out2" -j"$JOBS" \
        > "$tmp/corrupt.log" 2>&1
    verify_cache_manifests "$CACHE" >/dev/null
    if [ "$(stat -c %s "$victim_art")" = "9" ]; then
        fail "corrupted artifact was not republished"
    fi
    pass "corrupted artifact was detected, package rebuilt and manifest republished"

    echo "-- missing manifest is treated as a cache miss"
    local victim2_manifest victim2_pkg victim2_hash
    victim2_manifest="${all_manifests[-1]}"
    victim2_pkg=$(awk '$1 == "package" { print $2; exit }' "$victim2_manifest")
    victim2_hash=$(awk '$1 == "hash" { print $2; exit }' "$victim2_manifest")
    rm -f "$victim2_manifest"
    make -s -C "$TOPDIR" O="$out" clean > "$tmp/clean3.log" 2>&1
    BR2_SSTATE_CACHE_DIR="$CACHE" make -C "$TOPDIR" O="$out" -j"$JOBS" \
        > "$tmp/missing.log" 2>&1
    verify_cache_manifests "$CACHE" >/dev/null
    [ -f "$CACHE/$victim2_pkg-$victim2_hash.manifest" ] \
        || fail "missing manifest was not republished for $victim2_pkg"
    pass "missing manifest caused a clean rebuild and republish"

    echo "-- recipe change cascades to dependents only"
    snapshot_hashes "$out" "$tmp/hashes-before-cascade.txt"
    backup_file "$TOPDIR/package/skeleton-init-sysv/skeleton-init-sysv.mk"
    printf '\n# sstate test cascade change\n' >> "$TOPDIR/package/skeleton-init-sysv/skeleton-init-sysv.mk"
    clean_and_build "$out" "$tmp/cascade.log"
    restore_file
    snapshot_hashes "$out" "$tmp/hashes-cascade.txt"
    local bb_old bb_new hm_old hm_new
    bb_old=$(hash_of "$tmp/hashes-before-cascade.txt" busybox)
    bb_new=$(hash_of "$tmp/hashes-cascade.txt" busybox)
    hm_old=$(hash_of "$tmp/hashes-before-cascade.txt" host-makedevs)
    hm_new=$(hash_of "$tmp/hashes-cascade.txt" host-makedevs)
    assert_ne "$bb_old" "$bb_new" "dependent package hash must change after recipe change"
    assert_eq "$hm_old" "$hm_new" "unrelated host package hash must not change"
    grep -aq ">>> busybox .* Building" "$tmp/cascade.log" \
        || fail "busybox was not rebuilt after recipe change"
    if grep -aq ">>> busybox .* sstate cache hit" "$tmp/cascade.log"; then
        fail "busybox unexpectedly hit cache after recipe change"
    fi
    grep -aq ">>> host-makedevs .* sstate cache hit" "$tmp/cascade.log" \
        || fail "unrelated host package did not hit cache"
    verify_cache_manifests "$CACHE" >/dev/null
    pass "recipe change invalidated dependents and left unrelated packages cached"

    echo "-- package config file change invalidates that package only"
    snapshot_hashes "$out" "$tmp/hashes-before-cfg.txt"
    backup_file "$TOPDIR/package/busybox/busybox.config"
    printf '\n# sstate test config change\n' >> "$TOPDIR/package/busybox/busybox.config"
    clean_and_build "$out" "$tmp/busybox-config.log"
    restore_file
    snapshot_hashes "$out" "$tmp/hashes-after-cfg.txt"
    bb_old=$(hash_of "$tmp/hashes-before-cfg.txt" busybox)
    bb_new=$(hash_of "$tmp/hashes-after-cfg.txt" busybox)
    hm_old=$(hash_of "$tmp/hashes-before-cfg.txt" host-makedevs)
    hm_new=$(hash_of "$tmp/hashes-after-cfg.txt" host-makedevs)
    assert_ne "$bb_old" "$bb_new" "package config change must change package hash"
    assert_eq "$hm_old" "$hm_new" "package config change must not change unrelated hash"
    grep -aq ">>> busybox .* Building" "$tmp/busybox-config.log" \
        || fail "busybox was not rebuilt after config change"
    grep -aq ">>> host-makedevs .* sstate cache hit" "$tmp/busybox-config.log" \
        || fail "unrelated package did not hit after busybox config change"
    verify_cache_manifests "$CACHE" >/dev/null
    pass "package config file change invalidated only the affected package"

    echo "-- explicit package rebuild bypasses the cache"
    BR2_SSTATE_CACHE_DIR="$CACHE" make -C "$TOPDIR" O="$out" \
        libzlib-rebuild > "$tmp/rebuild.log" 2>&1
    grep -aq ">>> libzlib .* Building" "$tmp/rebuild.log" \
        || fail "libzlib-rebuild did not execute build"
    if grep -aq ">>> libzlib .* Skipping building" "$tmp/rebuild.log"; then
        fail "libzlib-rebuild took the cache-hit path"
    fi
    grep -aq ">>> libzlib .* Installing to target" "$tmp/rebuild.log" \
        || fail "libzlib-rebuild did not execute install"
    verify_cache_manifests "$CACHE" >/dev/null
    pass "explicit package rebuild bypassed the cache and republished valid artifacts"

    echo "-- sstate disabled retains original recipe behavior"
    local offdef="$tmp/defconfig-off"
    local offout="$tmp/cfg-off"
    local offcache="$tmp/cache-off"
    grep -v '^BR2_SSTATE_CACHE=y$' "$DEFCONFIG" > "$offdef"
    build_config "$offout" "$tmp/off.log" "$offcache" "$offdef"
    if grep -aq "sstate cache hit" "$tmp/off.log"; then
        fail "sstate-disabled build used the cache"
    fi
    if [ -e "$offout/build/busybox-1.38.0/.stamp_sstate_checked" ]; then
        fail "sstate checked stamp was created with sstate disabled"
    fi
    if compgen -G "$offcache/*.manifest" >/dev/null; then
        fail "sstate-disabled build created cache manifests"
    fi
    grep -aq ">>> busybox 1.38.0 Building" "$tmp/off.log" \
        || fail "sstate-disabled build did not build normally"
    pass "sstate disabled restores original build behavior"

    echo "-- sstate-cache can be combined with per-package directories"
    local ppddef="$tmp/defconfig-ppd"
    local ppdout="$tmp/cfg-ppd"
    { cat "$DEFCONFIG"; printf '\nBR2_PER_PACKAGE_DIRECTORIES=y\n'; } > "$ppddef"
    make -s -C "$TOPDIR" O="$ppdout" BR2_DEFCONFIG="$ppddef" defconfig \
        > "$tmp/ppd-defconfig.log" 2>&1
    grep -q '^BR2_PER_PACKAGE_DIRECTORIES=y$' "$ppdout/.config" \
        || fail "PPD test config did not enable per-package directories"
    grep -q '^BR2_SSTATE_CACHE=y$' "$ppdout/.config" \
        || fail "sstate-cache was disabled with per-package directories"
    pass "per-package directories can be combined with sstate-cache through Kconfig"

    echo "-- concurrent builds sharing a cache"
    local concache="$tmp/cache-concurrent"
    local conc1="$tmp/conc1"
    local conc2="$tmp/conc2"
    mkdir -p "$concache"
    make -s -C "$TOPDIR" O="$conc1" BR2_DEFCONFIG="$DEFCONFIG" defconfig \
        > "$conc1.defconfig.log" 2>&1
    make -s -C "$TOPDIR" O="$conc2" BR2_DEFCONFIG="$DEFCONFIG" defconfig \
        > "$conc2.defconfig.log" 2>&1
    ( BR2_SSTATE_CACHE_DIR="$concache" make -C "$TOPDIR" O="$conc1" \
        -j"$JOBS" > "$tmp/conc1.log" 2>&1 ) &
    local conc_pid1=$!
    ( BR2_SSTATE_CACHE_DIR="$concache" make -C "$TOPDIR" O="$conc2" \
        -j"$JOBS" > "$tmp/conc2.log" 2>&1 ) &
    local conc_pid2=$!
    local conc_rc=0
    wait "$conc_pid1" || conc_rc=1
    wait "$conc_pid2" || conc_rc=1
    [ "$conc_rc" -eq 0 ] || fail "concurrent cold build failed"
    verify_cache_manifests "$concache" >/dev/null
    pass "two concurrent cold builds shared the cache and published valid manifests"

    echo "-- package version bump cascades to dependents only"
    local alt_ver="1.3.2"
    local alt_tar="$TOPDIR/dl/libzlib/zlib-$alt_ver.tar.xz"
    if [ ! -f "$alt_tar" ]; then
        echo "SKIP: alternate source tarball not available: $alt_tar"
    else
        local bumpdef="$tmp/defconfig-bump"
        local bumpout="$tmp/cfg-bump"
        local bumpcache="$tmp/cache-bump"
        { cat "$DEFCONFIG"; printf '\nBR2_PACKAGE_LIBARCHIVE=y\n'; } > "$bumpdef"
        build_config "$bumpout" "$tmp/bump-cold.log" "$bumpcache" "$bumpdef"
        snapshot_hashes "$bumpout" "$tmp/bump-hashes-before.txt"

        local alt_sha
        alt_sha=$(sha256sum "$alt_tar" | awk '{print $1}')
        backup_file "$TOPDIR/package/libzlib/libzlib.mk"
        backup_file "$TOPDIR/package/libzlib/libzlib.hash"
        sed -i "s/^LIBZLIB_VERSION = .*/LIBZLIB_VERSION = $alt_ver/" \
            "$TOPDIR/package/libzlib/libzlib.mk"
        sed -i "s|^sha256  .*  zlib-[^ ]*\\.tar\\.xz|sha256  $alt_sha  zlib-$alt_ver.tar.xz|" \
            "$TOPDIR/package/libzlib/libzlib.hash"
        clean_and_build "$bumpout" "$tmp/bump-rebuild.log" "$bumpcache"
        restore_file
        snapshot_hashes "$bumpout" "$tmp/bump-hashes-after.txt"

        local lz_old lz_new zl_old zl_new la_old la_new bb_old bb_new hm_old hm_new
        lz_old=$(hash_of "$tmp/bump-hashes-before.txt" libzlib)
        lz_new=$(hash_of "$tmp/bump-hashes-after.txt" libzlib)
        zl_old=$(hash_of "$tmp/bump-hashes-before.txt" zlib)
        zl_new=$(hash_of "$tmp/bump-hashes-after.txt" zlib)
        la_old=$(hash_of "$tmp/bump-hashes-before.txt" libarchive)
        la_new=$(hash_of "$tmp/bump-hashes-after.txt" libarchive)
        bb_old=$(hash_of "$tmp/bump-hashes-before.txt" busybox)
        bb_new=$(hash_of "$tmp/bump-hashes-after.txt" busybox)
        hm_old=$(hash_of "$tmp/bump-hashes-before.txt" host-makedevs)
        hm_new=$(hash_of "$tmp/bump-hashes-after.txt" host-makedevs)
        assert_ne "$lz_old" "$lz_new" \
            "libzlib hash must change after version bump"
        assert_ne "$zl_old" "$zl_new" \
            "virtual zlib hash must change after provider version bump"
        assert_ne "$la_old" "$la_new" \
            "libarchive hash must change after zlib version bump"
        assert_eq "$bb_old" "$bb_new" \
            "unrelated busybox hash must not change after version bump"
        assert_eq "$hm_old" "$hm_new" \
            "unrelated host-makedevs hash must not change after version bump"

        local changed
        changed=$(join "$tmp/bump-hashes-before.txt" "$tmp/bump-hashes-after.txt" | \
            awk '$2 != $3 { print $1 }' | LC_ALL=C sort | tr '\n' ' ' | \
            sed 's/ $//')
        assert_eq "$changed" "libarchive libzlib zlib" \
            "version bump invalidated the wrong package set"

        grep -aq ">>> libzlib .* Building" "$tmp/bump-rebuild.log" \
            || fail "libzlib was not rebuilt after version bump"
        grep -aq ">>> libarchive .* Building" "$tmp/bump-rebuild.log" \
            || fail "libarchive was not rebuilt after zlib version bump"
        if grep -aq ">>> libzlib .* sstate cache hit" "$tmp/bump-rebuild.log"; then
            fail "libzlib unexpectedly hit cache after version bump"
        fi
        if grep -aq ">>> libarchive .* sstate cache hit" "$tmp/bump-rebuild.log"; then
            fail "libarchive unexpectedly hit cache after zlib version bump"
        fi
        grep -aq ">>> busybox .* sstate cache hit" "$tmp/bump-rebuild.log" \
            || fail "unrelated busybox did not hit cache after version bump"
        grep -aq ">>> host-makedevs .* sstate cache hit" "$tmp/bump-rebuild.log" \
            || fail "unrelated host-makedevs did not hit cache after version bump"
        verify_cache_manifests "$bumpcache" >/dev/null
        pass "version bump rebuilt libzlib, virtual zlib and libarchive; unrelated packages stayed cached"
    fi
}

# ---------------------------------------------------------------------------
# Parallel PPD smoke tests
# ---------------------------------------------------------------------------

test_ppd() {
    echo "== parallel PPD smoke tests"
    [ -f "$DEFCONFIG" ] || fail "missing $DEFCONFIG"
    if [ ! -x /opt/gcc-arm-9.2-2019.12-x86_64-aarch64-none-linux-gnu/bin/aarch64-none-linux-gnu-gcc ]; then
        echo "SKIP: preinstalled ARM GNU aarch64 toolchain not available"
        return 0
    fi

    local tmp="$WORK/ppd"
    local def="$tmp/defconfig-ppd"
    local cache="$tmp/cache"
    local out="$tmp/out-a"
    local out2="$tmp/out-b"
    local tree="$tmp/ext"
    mkdir -p "$tmp" "$tree/package/ext-img1/src" "$tree/package/ext-img2/src"
    cat > "$tree/external.desc" <<'EOF'
name: PPD_IMG
desc: PPD images test
EOF
    cat > "$tree/external.mk" <<'EOF'
include $(sort $(wildcard $(BR2_EXTERNAL_PPD_IMG_PATH)/package/*/*.mk))
EOF
    cat > "$tree/Config.in" <<'EOF'
source "$BR2_EXTERNAL_PPD_IMG_PATH/package/ext-img1/Config.in"
source "$BR2_EXTERNAL_PPD_IMG_PATH/package/ext-img2/Config.in"
EOF
    local n
    for n in 1 2; do
        cat > "$tree/package/ext-img$n/Config.in" <<EOF
config BR2_PACKAGE_EXT_IMG$n
	bool "ext-img$n"
EOF
        printf 'img %s v1\n' "$n" > "$tree/package/ext-img$n/src/img.txt"
        cat > "$tree/package/ext-img$n/ext-img$n.mk" <<EOF
EXT_IMG${n}_VERSION = 1.0
EXT_IMG${n}_SITE = \$(BR2_EXTERNAL_PPD_IMG_PATH)/package/ext-img$n/src
EXT_IMG${n}_SITE_METHOD = local
EXT_IMG${n}_INSTALL_TARGET = NO
EXT_IMG${n}_INSTALL_STAGING = NO
EXT_IMG${n}_INSTALL_IMAGES = YES

define EXT_IMG${n}_CONFIGURE_CMDS
	:
endef

define EXT_IMG${n}_BUILD_CMDS
	cp \$(<D)/img.txt \$(<D)/img-built.txt
endef

define EXT_IMG${n}_INSTALL_IMAGES_CMDS
	\$(INSTALL) -D -m 0644 \$(<D)/img-built.txt \$(BINARIES_DIR)/ext-img$n.txt
endef

\$(eval \$(generic-package))
EOF
    done
    { cat "$DEFCONFIG"; printf '\nBR2_PER_PACKAGE_DIRECTORIES=y\nBR2_PACKAGE_EXT_IMG1=y\nBR2_PACKAGE_EXT_IMG2=y\n'; } > "$def"

    echo "-- parallel cold build"
    build_config "$out" "$tmp/cold.log" "$cache" "$def" "$tree"
    grep -q '^BR2_PER_PACKAGE_DIRECTORIES=y$' "$out/.config" \
        || fail "PPD was not enabled in the cold build config"
    grep -q '^BR2_SSTATE_CACHE=y$' "$out/.config" \
        || fail "sstate-cache was not enabled in the PPD build config"
    verify_cache_manifests "$cache" >/dev/null
    snapshot_hashes "$out" "$tmp/hashes-cold.txt"
    snapshot_filelists "$out" "$tmp/filelists-cold.txt"
    [ -s "$tmp/hashes-cold.txt" ] || fail "no package hashes recorded in PPD build"
    [ -f "$out/build/packages-file-list.txt" ] \
        || fail "packages-file-list.txt missing after PPD cold build"
    grep -q '^busybox,' "$out/build/packages-file-list.txt" \
        || fail "busybox missing from packages-file-list.txt after PPD cold build"
    [ -d "$out/per-package/busybox/target" ] \
        || fail "busybox per-package target directory was not created"
    grep -aq "sstate cache miss - rebuilding (hash " "$tmp/cold.log" \
        || fail "PPD cold build did not log sstate cache miss messages"
    assert_eq "$(cat "$out/images/ext-img1.txt")" "img 1 v1" \
        "ext-img1 image output is wrong after PPD cold build"
    assert_eq "$(cat "$out/images/ext-img2.txt")" "img 2 v1" \
        "ext-img2 image output is wrong after PPD cold build"
    for n in 1 2; do
        local art
        art=$(ls "$cache"/ext-img"$n"-*-images.tar.gz 2>/dev/null | head -n1)
        [ -n "$art" ] || fail "ext-img$n images artifact was not published"
        assert_eq "$(tar tzf "$art" | LC_ALL=C sort | tr '\n' ' ')" "./ext-img$n.txt " \
            "ext-img$n images artifact contains unexpected files"
    done
    pass "parallel PPD cold build produced valid cache manifests and PPD contents"

    echo "-- parallel warm rebuild after make clean"
    make -s -C "$TOPDIR" O="$out" clean > "$tmp/clean.log" 2>&1
    if ! BR2_SSTATE_CACHE_DIR="$cache" make -C "$TOPDIR" O="$out" \
        BR2_EXTERNAL="$tree" -j"$JOBS" > "$tmp/warm.log" 2>&1; then
        tail -60 "$tmp/warm.log" >&2
        fail "parallel PPD warm build failed"
    fi
    snapshot_hashes "$out" "$tmp/hashes-warm.txt"
    diff -u "$tmp/hashes-cold.txt" "$tmp/hashes-warm.txt" \
        || fail "package hashes changed between PPD cold and warm builds"
    snapshot_filelists "$out" "$tmp/filelists-warm.txt"
    diff -u "$tmp/filelists-cold.txt" "$tmp/filelists-warm.txt" \
        || fail "package file lists changed on PPD cache hit"
    assert_hits_were_restore_only "$tmp/warm.log"
    local hits
    hits=$(grep -c "sstate cache hit - restoring artifacts" "$tmp/warm.log" || true)
    [ "$hits" -gt 0 ] || fail "parallel PPD warm rebuild did not use the cache"
    [ -f "$out/target/bin/busybox" ] || fail "target busybox missing after PPD warm build"
    [ -x "$out/host/bin/patchelf" ] || fail "host patchelf missing after PPD warm build"
    "$out/host/bin/patchelf" --version >/dev/null 2>&1 \
        || fail "restored host patchelf does not execute after PPD warm build"
    assert_eq "$(cat "$out/images/ext-img1.txt")" "img 1 v1" \
        "ext-img1 image output was not restored after PPD warm build"
    assert_eq "$(cat "$out/images/ext-img2.txt")" "img 2 v1" \
        "ext-img2 image output was not restored after PPD warm build"
    verify_cache_manifests "$cache" >/dev/null
    BR2_SSTATE_CACHE_DIR="$cache" make -s -C "$TOPDIR" O="$out" sstate-stats \
        > "$tmp/stats.log" 2>&1
    stats_hits=$(sed -n 's/^hits: //p' "$tmp/stats.log")
    [ -n "$stats_hits" ] && [ "$stats_hits" -gt 0 ] \
        || fail "sstate-stats did not report PPD cache hits"
    grep -q '^  busybox ' "$tmp/stats.log" \
        || fail "sstate-stats did not list restored PPD busybox package"
    pass "parallel PPD warm rebuild restored cache and finalized output ($hits hits)"

    echo "-- parallel PPD cross-output relocation"
    mv "$out" "$out-retired"
    build_config "$out2" "$tmp/cross.log" "$cache" "$def" "$tree"
    snapshot_hashes "$out2" "$tmp/hashes-cross.txt"
    diff -u "$tmp/hashes-cold.txt" "$tmp/hashes-cross.txt" \
        || fail "package hashes differ across PPD output directories"
    snapshot_filelists "$out2" "$tmp/filelists-cross.txt"
    diff -u "$tmp/filelists-cold.txt" "$tmp/filelists-cross.txt" \
        || fail "package file lists differ across PPD output directories"
    assert_hits_were_restore_only "$tmp/cross.log"
    if grep -aq "WARNING: sstate relocation failed" "$tmp/cross.log"; then
        fail "sstate relocation reported an error in PPD cross-output build"
    fi
    hits=$(grep -c "sstate cache hit - restoring artifacts" "$tmp/cross.log" || true)
    [ "$hits" -gt 0 ] || fail "PPD cross-output build did not use the cache"
    assert_relocated "$out" "$out2"
    assert_eq "$(cat "$out2/images/ext-img1.txt")" "img 1 v1" \
        "ext-img1 image output was not restored after PPD cross-output build"
    assert_eq "$(cat "$out2/images/ext-img2.txt")" "img 2 v1" \
        "ext-img2 image output was not restored after PPD cross-output build"
    mv "$out-retired" "$out"
    pass "parallel PPD cross-output build relocated and restored from cache ($hits hits)"
}

# ---------------------------------------------------------------------------
# External tree / local-site / override smoke tests
# ---------------------------------------------------------------------------

test_external() {
    echo "== external tree, local-site and override tests"
    if [ ! -x /opt/gcc-arm-9.2-2019.12-x86_64-aarch64-none-linux-gnu/bin/aarch64-none-linux-gnu-gcc ]; then
        echo "SKIP: preinstalled ARM GNU aarch64 toolchain not available"
        return 0
    fi

    local tmp="$WORK/external"
    local tree="$tmp/tree"
    local moved="$tmp/tree-moved"
    local def="$tmp/defconfig-ext"
    mkdir -p "$tmp" "$tree/package/ext-local/src/sub" \
        "$tree/package/ext-app/src" "$tree/board"

    cat > "$tree/external.desc" <<'EOF'
name: SSTATE_TEST
desc: sstate-cache external tree test
EOF
    cat > "$tree/Config.in" <<'EOF'
menu "SSTATE test packages"
source "$BR2_EXTERNAL_SSTATE_TEST_PATH/package/ext-local/Config.in"
source "$BR2_EXTERNAL_SSTATE_TEST_PATH/package/ext-app/Config.in"
endmenu
EOF
    cat > "$tree/external.mk" <<'EOF'
include $(sort $(wildcard $(BR2_EXTERNAL_SSTATE_TEST_PATH)/package/*/*.mk))
EOF
    cat > "$tree/package/ext-local/Config.in" <<'EOF'
config BR2_PACKAGE_EXT_LOCAL
	bool "ext-local"
	help
	  External local-site package for sstate-cache testing.

config BR2_PACKAGE_EXT_LOCAL_OPTION
	bool "ext-local option"
	default y
	help
	  Package-specific external configuration option.
EOF
    cat > "$tree/package/ext-local/ext-local.mk" <<'EOF'
EXT_LOCAL_VERSION = 1.0
EXT_LOCAL_SITE = $(BR2_EXTERNAL_SSTATE_TEST_PATH)/package/ext-local/src
EXT_LOCAL_SITE_METHOD = local
EXT_LOCAL_LICENSE = MIT
EXT_LOCAL_INSTALL_TARGET = YES
EXT_LOCAL_EXTRA_SOURCES = $(BR2_EXTERNAL_SSTATE_TEST_PATH)/board/extra.txt

define EXT_LOCAL_CONFIGURE_CMDS
	:
endef

define EXT_LOCAL_BUILD_CMDS
	cat $(@D)/payload.txt $(@D)/sub/data.txt > $(@D)/built.txt
endef

define EXT_LOCAL_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0644 $(@D)/built.txt $(TARGET_DIR)/usr/share/ext-local/built.txt
	$(INSTALL) -D -m 0644 $(EXT_LOCAL_PKGDIR)/aux.txt $(TARGET_DIR)/usr/share/ext-local/aux.txt
	$(INSTALL) -D -m 0644 $(BR2_EXTERNAL_SSTATE_TEST_PATH)/board/extra.txt $(TARGET_DIR)/usr/share/ext-local/extra.txt
endef

$(eval $(generic-package))
EOF
    cat > "$tree/package/ext-app/Config.in" <<'EOF'
config BR2_PACKAGE_EXT_APP
	bool "ext-app"
	depends on BR2_PACKAGE_EXT_LOCAL
	help
	  External package depending on ext-local.
EOF
    cat > "$tree/package/ext-app/ext-app.mk" <<'EOF'
EXT_APP_VERSION = 1.0
EXT_APP_SITE = $(BR2_EXTERNAL_SSTATE_TEST_PATH)/package/ext-app/src
EXT_APP_SITE_METHOD = local
EXT_APP_DEPENDENCIES = ext-local
EXT_APP_INSTALL_TARGET = YES

define EXT_APP_CONFIGURE_CMDS
	:
endef

define EXT_APP_BUILD_CMDS
	cp $(@D)/app.txt $(@D)/app-built.txt
endef

define EXT_APP_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0644 $(@D)/app-built.txt $(TARGET_DIR)/usr/share/ext-app/app.txt
endef

$(eval $(generic-package))
EOF
    printf 'payload v1\n' > "$tree/package/ext-local/src/payload.txt"
    printf 'sub data v1\n' > "$tree/package/ext-local/src/sub/data.txt"
    printf 'aux file\n' > "$tree/package/ext-local/aux.txt"
    printf 'board extra v1\n' > "$tree/board/extra.txt"
    printf 'app v1\n' > "$tree/package/ext-app/src/app.txt"
    {
        cat "$DEFCONFIG"
        printf '\nBR2_PACKAGE_EXT_LOCAL=y\nBR2_PACKAGE_EXT_APP=y\n'
    } > "$def"

    echo "-- external tree cold build"
    local extout="$tmp/out-ext-a"
    local extout2="$tmp/out-ext-b"
    local extcache="$tmp/cache-ext"
    build_config "$extout" "$tmp/ext-cold.log" "$extcache" "$def" "$tree"
    if grep -RFq "$tmp" "$extcache/hashes"/*.log; then
        fail "absolute external tree path leaked into hash logs"
    fi
    verify_cache_manifests "$extcache" >/dev/null
    assert_eq "$(cat "$extout/target/usr/share/ext-local/built.txt")" \
        "$(printf 'payload v1\nsub data v1')" \
        "external local-site package build output is wrong"
    assert_eq "$(cat "$extout/target/usr/share/ext-app/app.txt")" "app v1" \
        "external dependent package build output is wrong"
    pass "external tree packages built and cached with path-independent signatures"

    echo "-- external tree moved to a second output directory"
    snapshot_hashes "$extout" "$tmp/ext-hashes-before.txt"
    mv "$extout" "$extout-retired"
    mv "$tree" "$moved"
    build_config "$extout2" "$tmp/ext-cross.log" "$extcache" "$def" "$moved"
    snapshot_hashes "$extout2" "$tmp/ext-hashes-after.txt"
    diff -u "$tmp/ext-hashes-before.txt" "$tmp/ext-hashes-after.txt" \
        || fail "external tree hashes changed after moving tree/output"
    assert_hits_were_restore_only "$tmp/ext-cross.log"
    if grep -aq "WARNING: sstate relocation failed" "$tmp/ext-cross.log"; then
        fail "external cross-output build reported a relocation failure"
    fi
    assert_relocated "$extout" "$extout2"
    pass "moved external tree and cross-output build restored from cache"

    echo "-- external extra source change cascades to dependents"
    printf 'board extra v2\n' > "$moved/board/extra.txt"
    clean_and_build "$extout2" "$tmp/ext-extra.log" "$extcache" "$moved"
    snapshot_hashes "$extout2" "$tmp/ext-hashes-extra.txt"
    local changed
    changed=$(join "$tmp/ext-hashes-after.txt" "$tmp/ext-hashes-extra.txt" | \
        awk '$2 != $3 { print $1 }' | LC_ALL=C sort | tr '\n' ' ' | \
        sed 's/ $//')
    assert_eq "$changed" "ext-app ext-local" \
        "external extra-source change invalidated the wrong package set"
    grep -aq ">>> ext-local .* Building" "$tmp/ext-extra.log" \
        || fail "ext-local was not rebuilt after extra-source change"
    grep -aq ">>> busybox .* sstate cache hit" "$tmp/ext-extra.log" \
        || fail "unrelated busybox did not hit cache after external change"
    assert_eq "$(cat "$extout2/target/usr/share/ext-local/extra.txt")" \
        "board extra v2" "external extra source was not rebuilt"
    verify_cache_manifests "$extcache" >/dev/null
    pass "external extra-source change invalidated package and dependent only"

    echo "-- OVERRIDE_SRCDIR package and dependents bypass cache"
    local ovout="$tmp/out-ov"
    local ovcache="$tmp/cache-ov"
    local ovsrc="$tmp/override-src"
    mkdir -p "$ovout" "$ovsrc/sub"
    printf 'override payload\n' > "$ovsrc/payload.txt"
    printf 'override sub\n' > "$ovsrc/sub/data.txt"
    make -s -C "$TOPDIR" O="$ovout" BR2_DEFCONFIG="$def" \
        BR2_EXTERNAL="$moved" defconfig > "$tmp/ov-def.log" 2>&1
    printf 'EXT_LOCAL_OVERRIDE_SRCDIR = %s\n' "$ovsrc" > "$ovout/local.mk"
    if ! BR2_SSTATE_CACHE_DIR="$ovcache" make -C "$TOPDIR" O="$ovout" \
        BR2_EXTERNAL="$moved" -j"$JOBS" > "$tmp/ov-cold.log" 2>&1; then
        tail -60 "$tmp/ov-cold.log" >&2
        fail "override cold build failed"
    fi
    if compgen -G "$ovcache/ext-local-*.manifest" >/dev/null || \
       compgen -G "$ovcache/ext-app-*.manifest" >/dev/null; then
        fail "overridden package or dependent published a cache manifest"
    fi
    compgen -G "$ovout/build/ext-local*/.sstate-excluded" >/dev/null \
        || fail "overridden package lacks exclusion marker"
    compgen -G "$ovout/build/ext-app*/.sstate-excluded" >/dev/null \
        || fail "dependent of overridden package lacks exclusion marker"
    assert_eq "$(cat "$ovout/target/usr/share/ext-local/built.txt")" \
        "$(printf 'override payload\noverride sub')" \
        "overridden package did not use override source"
    verify_cache_manifests "$ovcache" >/dev/null

    clean_and_build "$ovout" "$tmp/ov-warm.log" "$ovcache" "$moved"
    grep -aq ">>> busybox .* sstate cache hit" "$tmp/ov-warm.log" \
        || fail "unrelated package did not hit cache with override active"
    grep -aq ">>> ext-local .* Building" "$tmp/ov-warm.log" \
        || fail "overridden package was not rebuilt"
    grep -aq ">>> ext-app .* Building" "$tmp/ov-warm.log" \
        || fail "dependent of overridden package was not rebuilt"
    if grep -aq ">>> ext-local .* sstate cache hit" "$tmp/ov-warm.log" || \
       grep -aq ">>> ext-app .* sstate cache hit" "$tmp/ov-warm.log"; then
        fail "overridden package or dependent unexpectedly hit cache"
    fi
    if compgen -G "$ovcache/ext-local-*.manifest" >/dev/null || \
       compgen -G "$ovcache/ext-app-*.manifest" >/dev/null; then
        fail "overridden package or dependent published a cache manifest"
    fi
    verify_cache_manifests "$ovcache" >/dev/null
    pass "override package and recursive dependents bypass cache; unrelated packages hit"

    echo "-- PPD external tree cold build"
    local ppddef="$tmp/defconfig-ext-ppd"
    { cat "$def"; printf '\nBR2_PER_PACKAGE_DIRECTORIES=y\n'; } > "$ppddef"
    local pextout="$tmp/out-ext-ppd-a"
    local pextout2="$tmp/out-ext-ppd-b"
    local pextcache="$tmp/cache-ext-ppd"
    local ppd_moved="$tmp/tree-ppd-moved"
    build_config "$pextout" "$tmp/ext-ppd-cold.log" "$pextcache" "$ppddef" "$moved"
    grep -q '^BR2_PER_PACKAGE_DIRECTORIES=y$' "$pextout/.config" \
        || fail "PPD was not enabled in external PPD build config"
    grep -q '^BR2_SSTATE_CACHE=y$' "$pextout/.config" \
        || fail "sstate-cache was not enabled in external PPD build config"
    if grep -RFq "$tmp" "$pextcache/hashes"/*.log; then
        fail "absolute external tree path leaked into PPD hash logs"
    fi
    verify_cache_manifests "$pextcache" >/dev/null
    assert_eq "$(cat "$pextout/target/usr/share/ext-local/built.txt")" \
        "$(printf 'payload v1\nsub data v1')" \
        "external local-site package PPD build output is wrong"
    assert_eq "$(cat "$pextout/target/usr/share/ext-app/app.txt")" "app v1" \
        "external dependent package PPD build output is wrong"
    [ -d "$pextout/per-package/ext-local/target" ] \
        || fail "ext-local per-package target directory was not created"
    [ -d "$pextout/per-package/ext-app/target" ] \
        || fail "ext-app per-package target directory was not created"
    pass "external tree packages built and cached under PPD"

    echo "-- PPD external tree moved to a second output directory"
    snapshot_hashes "$pextout" "$tmp/ext-ppd-hashes-before.txt"
    mv "$pextout" "$pextout-retired"
    mv "$moved" "$ppd_moved"
    build_config "$pextout2" "$tmp/ext-ppd-cross.log" "$pextcache" \
        "$ppddef" "$ppd_moved"
    snapshot_hashes "$pextout2" "$tmp/ext-ppd-hashes-after.txt"
    diff -u "$tmp/ext-ppd-hashes-before.txt" "$tmp/ext-ppd-hashes-after.txt" \
        || fail "external tree hashes changed after moving tree/output under PPD"
    assert_hits_were_restore_only "$tmp/ext-ppd-cross.log"
    if grep -aq "WARNING: sstate relocation failed" "$tmp/ext-ppd-cross.log"; then
        fail "external PPD cross-output build reported a relocation failure"
    fi
    assert_relocated "$pextout" "$pextout2"
    assert_eq "$(cat "$pextout2/target/usr/share/ext-local/built.txt")" \
        "$(printf 'payload v1\nsub data v1')" \
        "external local-site package PPD cross-output output is wrong"
    assert_eq "$(cat "$pextout2/target/usr/share/ext-app/app.txt")" "app v1" \
        "external dependent package PPD cross-output output is wrong"
    pass "moved external tree and cross-output build restored from cache under PPD"

    echo "-- PPD OVERRIDE_SRCDIR package and dependents bypass cache"
    local ovppdout="$tmp/out-ov-ppd"
    local ovppdcache="$tmp/cache-ov-ppd"
    make -s -C "$TOPDIR" O="$ovppdout" BR2_DEFCONFIG="$ppddef" \
        BR2_EXTERNAL="$ppd_moved" defconfig > "$tmp/ov-ppd-def.log" 2>&1
    grep -q '^BR2_PER_PACKAGE_DIRECTORIES=y$' "$ovppdout/.config" \
        || fail "PPD was not enabled in external PPD override config"
    printf 'EXT_LOCAL_OVERRIDE_SRCDIR = %s\n' "$ovsrc" > "$ovppdout/local.mk"
    if ! BR2_SSTATE_CACHE_DIR="$ovppdcache" make -C "$TOPDIR" O="$ovppdout" \
        BR2_EXTERNAL="$ppd_moved" -j"$JOBS" > "$tmp/ov-ppd-cold.log" 2>&1; then
        tail -60 "$tmp/ov-ppd-cold.log" >&2
        fail "PPD override cold build failed"
    fi
    if compgen -G "$ovppdcache/ext-local-*.manifest" >/dev/null || \
       compgen -G "$ovppdcache/ext-app-*.manifest" >/dev/null; then
        fail "PPD overridden package or dependent published a cache manifest"
    fi
    compgen -G "$ovppdout/build/ext-local*/.sstate-excluded" >/dev/null \
        || fail "PPD overridden package lacks exclusion marker"
    compgen -G "$ovppdout/build/ext-app*/.sstate-excluded" >/dev/null \
        || fail "PPD dependent of overridden package lacks exclusion marker"
    assert_eq "$(cat "$ovppdout/target/usr/share/ext-local/built.txt")" \
        "$(printf 'override payload\noverride sub')" \
        "PPD overridden package did not use override source"
    verify_cache_manifests "$ovppdcache" >/dev/null

    clean_and_build "$ovppdout" "$tmp/ov-ppd-warm.log" "$ovppdcache" "$ppd_moved"
    grep -aq ">>> busybox .* sstate cache hit" "$tmp/ov-ppd-warm.log" \
        || fail "PPD unrelated package did not hit cache with override active"
    grep -aq ">>> ext-local .* Building" "$tmp/ov-ppd-warm.log" \
        || fail "PPD overridden package was not rebuilt"
    grep -aq ">>> ext-app .* Building" "$tmp/ov-ppd-warm.log" \
        || fail "PPD dependent of overridden package was not rebuilt"
    if grep -aq ">>> ext-local .* sstate cache hit" "$tmp/ov-ppd-warm.log" || \
       grep -aq ">>> ext-app .* sstate cache hit" "$tmp/ov-ppd-warm.log"; then
        fail "PPD overridden package or dependent unexpectedly hit cache"
    fi
    if compgen -G "$ovppdcache/ext-local-*.manifest" >/dev/null || \
       compgen -G "$ovppdcache/ext-app-*.manifest" >/dev/null; then
        fail "PPD overridden package or dependent published a cache manifest"
    fi
    verify_cache_manifests "$ovppdcache" >/dev/null
    pass "PPD override package and recursive dependents bypass cache; unrelated packages hit"
}

test_kmod() {
    echo "== out-of-tree kernel module sstate tests"
    if [ ! -x /opt/gcc-arm-9.2-2019.12-x86_64-aarch64-none-linux-gnu/bin/aarch64-none-linux-gnu-gcc ]; then
        echo "SKIP: preinstalled ARM GNU aarch64 toolchain not available"
        return 0
    fi
    local ktar="$TOPDIR/dl/linux/linux-6.12.80.tar.xz"
    if [ ! -f "$ktar" ]; then
        echo "SKIP: Linux 6.12.80 tarball not available: $ktar"
        return 0
    fi

    local tmp="$WORK/kmod"
    local tree="$tmp/tree"
    local cache="$tmp/cache"
    local out="$tmp/out"
    mkdir -p "$tree/package/ext-kmod/src"
    cat > "$tree/external.desc" <<'EOF'
name: KMOD_TEST
desc: sstate-cache out-of-tree kernel module test
EOF
    cat > "$tree/external.mk" <<'EOF'
include $(sort $(wildcard $(BR2_EXTERNAL_KMOD_TEST_PATH)/package/*/*.mk))
EOF
    cat > "$tree/Config.in" <<'EOF'
source "$BR2_EXTERNAL_KMOD_TEST_PATH/package/ext-kmod/Config.in"
EOF
    cat > "$tree/package/ext-kmod/Config.in" <<'EOF'
config BR2_PACKAGE_EXT_KMOD
	bool "ext-kmod"
	depends on BR2_LINUX_KERNEL
	help
	  Out-of-tree kernel module used by the sstate-cache test harness.
EOF
    cat > "$tree/package/ext-kmod/ext-kmod.mk" <<'EOF'
EXT_KMOD_VERSION = 1.0
EXT_KMOD_SITE = $(BR2_EXTERNAL_KMOD_TEST_PATH)/package/ext-kmod/src
EXT_KMOD_SITE_METHOD = local
EXT_KMOD_LICENSE = GPL-2.0

$(eval $(kernel-module))
$(eval $(generic-package))
EOF
    cat > "$tree/package/ext-kmod/src/Makefile" <<'EOF'
obj-m += ext_kmod.o
EOF
    cat > "$tree/package/ext-kmod/src/ext_kmod.c" <<'EOF'
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/module.h>

static int __init ext_kmod_init(void)
{
	return 0;
}

static void __exit ext_kmod_exit(void)
{
}

module_init(ext_kmod_init);
module_exit(ext_kmod_exit);
MODULE_LICENSE("GPL");
EOF

    local def="$tmp/defconfig-kmod"
    {
        cat "$DEFCONFIG"
        printf '\nBR2_PACKAGE_EXT_KMOD=y\n'
        printf 'BR2_LINUX_KERNEL=y\n'
        printf 'BR2_LINUX_KERNEL_CUSTOM_TARBALL=y\n'
        printf 'BR2_LINUX_KERNEL_CUSTOM_TARBALL_LOCATION="file://%s"\n' "$ktar"
        printf 'BR2_LINUX_KERNEL_USE_CUSTOM_CONFIG=y\n'
        printf 'BR2_LINUX_KERNEL_CUSTOM_CONFIG_FILE="%s"\n' \
            "$TOPDIR/board/qemu/aarch64-virt/linux.config"
    } > "$def"

    echo "-- cold build with out-of-tree kernel module"
    build_config "$out" "$tmp/cold.log" "$cache" "$def" "$tree"
    verify_cache_manifests "$cache" >/dev/null
    local kos
    kos=$(find "$out/target/lib/modules" -name 'ext_kmod.ko' 2>/dev/null | head -n1 || true)
    [ -n "$kos" ] || fail "ext-kmod kernel module was not built in the cold build"
    compgen -G "$cache/ext-kmod-*.manifest" >/dev/null \
        || fail "ext-kmod manifest was not published"
    [ -f "$out/staging/usr/src/linux-kbuild/.config" ] \
        || fail "Linux staging kbuild SDK was not installed"
    pass "cold build built and cached the out-of-tree kernel module"

    echo "-- warm build: Linux from cache, kernel module rebuilt"
    # Force only ext-kmod to miss the cache while keeping the Linux cache hit.
    rm -f "$cache"/ext-kmod-*.manifest
    make -s -C "$TOPDIR" O="$out" clean > "$tmp/clean.log" 2>&1
    if ! BR2_SSTATE_CACHE_DIR="$cache" make -C "$TOPDIR" O="$out" \
        BR2_EXTERNAL="$tree" -j"$JOBS" > "$tmp/warm.log" 2>&1; then
        tail -80 "$tmp/warm.log" >&2
        fail "out-of-tree kernel module build failed after Linux sstate cache hit"
    fi
    grep -aq ">>> linux .*sstate cache hit" "$tmp/warm.log" \
        || fail "Linux did not hit the sstate cache in the warm module build"
    grep -aq ">>> ext-kmod .*Building" "$tmp/warm.log" \
        || fail "ext-kmod was not rebuilt in the warm module build"
    [ -f "$out/staging/usr/src/linux-kbuild/.config" ] \
        || fail "Linux staging kbuild SDK was not restored on cache hit"
    kos=$(find "$out/target/lib/modules" -name 'ext_kmod.ko' 2>/dev/null | head -n1 || true)
    [ -n "$kos" ] || fail "ext-kmod kernel module missing after warm cache-hit build"
    verify_cache_manifests "$cache" >/dev/null
    pass "out-of-tree kernel module built successfully with Linux restored from sstate cache"
}

run_relocation_tests() {
    if command -v python3 >/dev/null 2>&1; then
        test_relocate
        ( SSTATE_RELOCATE_BASH=1 test_relocate )
    else
        test_relocate
    fi
}

# ---------------------------------------------------------------------------

main() {
    local mode="${1:-all}"
    WORK=$(mktemp -d /tmp/sstate-cache-test.XXXXXX)
    case "$mode" in
        unit)
            test_compute_hash_real
            test_external_and_local_hash
            test_host_env_hash
            test_docker_run_cache_mount
            test_sstate_stats
            test_sstate_bench
            test_sstate_bench_suite
            test_manifest
            run_relocation_tests
            test_capture
            ;;
        smoke)
            test_smoke
            ;;
        ppd)
            test_ppd
            ;;
        external)
            test_external
            ;;
        kmod)
            test_kmod
            ;;
        all)
            test_compute_hash_real
            test_external_and_local_hash
            test_host_env_hash
            test_docker_run_cache_mount
            test_sstate_stats
            test_sstate_bench
            test_sstate_bench_suite
            test_manifest
            run_relocation_tests
            test_capture
            test_smoke
            test_ppd
            test_external
            test_kmod
            ;;
        -h|--help)
            sed -n '2,22p' "$0"
            ;;
        *)
            echo "Usage: $0 {unit|smoke|ppd|external|kmod|all}" >&2
            exit 1
            ;;
    esac
    echo "All selected tests passed."
}

main "$@"
