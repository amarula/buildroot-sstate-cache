#!/usr/bin/env bash
# Orchestration for reproducible Buildroot sstate-cache benchmarks.
#
# Runs each selected variant through a scenario matrix (no-sstate baseline,
# cold cache population, shared cache for subsequent variants, warm cache
# restore and warm rebuild after make clean), collects sstate statistics and
# timings, and invokes sstate-bench-report.py to produce results.

set -euo pipefail

TOPDIR=$(cd "$(dirname "$0")/../.." && pwd)
STATS_SCRIPT="$TOPDIR/support/scripts/sstate-stats.sh"
REPORT_SCRIPT="$TOPDIR/support/scripts/sstate-bench-report.py"
MERGE_CONFIG="$TOPDIR/support/kconfig/merge_config.sh"

usage() {
    cat <<'HELP'
Usage: sstate-bench.sh --variant NAME=DEFCONFIG [--variant ...] [options]

Required:
  --variant NAME=DEFCONFIG   Variant to benchmark. DEFCONFIG may be a path
                             relative to the Buildroot tree (configs/... is
                             also searched) or an absolute path. May be given
                             multiple times; the first variant populates the
                             cold cache and later variants use the shared
                             cache.

Options:
  --work-dir DIR           Working directory (must be new or empty; default:
                           ./sstate-bench-work). Never defaults to /tmp.
  --cache-dir DIR          Sstate cache directory (default:
                           WORK_DIR/sstate-cache). Must be empty for cold.
  --results-dir DIR        Results directory (default: WORK_DIR/results).
  --dl-dir DIR             Buildroot download directory (default:
                           $BR2_DL_DIR or TOPDIR/dl).
  --scenarios LIST         Comma-separated scenarios in canonical order:
                           no-sstate,cold,shared,warm,warm-clean
                           (default: no-sstate,cold,shared,warm).
                           warm-clean also runs warm first, then make clean
                           and a timed rebuild.
  --jobs N                 Parallel make jobs (default: nproc).
  --make-arg ARG           Extra argument passed to every make invocation.
                           May be given multiple times (e.g. BR2_EXTERNAL=...).
  --repeat N               Run the matrix N times with separate caches/outputs
                           (default: 1).
  --keep-outputs           Keep output directories after collecting stats.
  --no-prefetch            Skip the untimed `make source` source prefetch.
  --min-free-gb N          Minimum free space required in work-dir filesystem
                           before starting (default: 5; 0 disables).
  --allow-tmp              Allow work/cache/results/dl paths under /tmp or
                           /dev/shm. Refused by default to avoid tmpfs use.
  --drop-caches            Sync and drop Linux filesystem caches before
                           every timed phase using /proc/sys/vm/drop_caches.
                           Requires root or passwordless sudo.
  --drop-caches-cmd CMD    Custom command to drop caches when --drop-caches
                           is enabled (run with sh -c after sync).
  --baseline results.json  Compare against a previous results.json.
  --dry-run                Validate inputs and print planned phases only.
  -h, --help               Show this help.

Environment:
  TMPDIR is forced to WORK_DIR/tmp after work-dir validation so temporary
  files created by the build stay on disk-backed storage.
HELP
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

log() {
    echo "==> $*"
}

abspath() {
    local path="$1"
    if command -v realpath >/dev/null 2>&1; then
        realpath -m -- "$path"
    elif command -v readlink >/dev/null 2>&1; then
        readlink -m -- "$path"
    else
        case "$path" in
            /*) printf '%s\n' "$path" ;;
            *) printf '%s/%s\n' "$PWD" "$path" ;;
        esac
    fi
}

is_tmp_path() {
    case "$1" in
        /tmp|/tmp/*|/dev/shm|/dev/shm/*) return 0 ;;
        *) return 1 ;;
    esac
}

dir_has_entries() {
    [ -d "$1" ] && [ -n "$(ls -A "$1" 2>/dev/null || true)" ]
}

WORK_DIR=""
CACHE_DIR=""
RESULTS_DIR=""
DL_DIR="${BR2_DL_DIR:-$TOPDIR/dl}"
SCENARIOS="no-sstate,cold,shared,warm"
JOBS=$(nproc 2>/dev/null || echo 1)
REPEAT=1
KEEP_OUTPUTS=0
NO_PREFETCH=0
MIN_FREE_GB=5
ALLOW_TMP=0
DROP_CACHES=0
DROP_CACHES_CMD=""
BASELINE=""
DRY_RUN=0
declare -a VARIANT_SPECS=()
declare -a MAKE_ARGS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --variant)
            [ $# -ge 2 ] || die "--variant requires an argument"
            VARIANT_SPECS+=("$2"); shift 2 ;;
        --work-dir)
            [ $# -ge 2 ] || die "--work-dir requires an argument"
            WORK_DIR="$2"; shift 2 ;;
        --cache-dir)
            [ $# -ge 2 ] || die "--cache-dir requires an argument"
            CACHE_DIR="$2"; shift 2 ;;
        --results-dir)
            [ $# -ge 2 ] || die "--results-dir requires an argument"
            RESULTS_DIR="$2"; shift 2 ;;
        --dl-dir)
            [ $# -ge 2 ] || die "--dl-dir requires an argument"
            DL_DIR="$2"; shift 2 ;;
        --scenarios)
            [ $# -ge 2 ] || die "--scenarios requires an argument"
            SCENARIOS="$2"; shift 2 ;;
        --jobs)
            [ $# -ge 2 ] || die "--jobs requires an argument"
            JOBS="$2"; shift 2 ;;
        --make-arg)
            [ $# -ge 2 ] || die "--make-arg requires an argument"
            MAKE_ARGS+=("$2"); shift 2 ;;
        --repeat)
            [ $# -ge 2 ] || die "--repeat requires an argument"
            REPEAT="$2"; shift 2 ;;
        --keep-outputs)
            KEEP_OUTPUTS=1; shift ;;
        --no-prefetch)
            NO_PREFETCH=1; shift ;;
        --min-free-gb)
            [ $# -ge 2 ] || die "--min-free-gb requires an argument"
            MIN_FREE_GB="$2"; shift 2 ;;
        --allow-tmp)
            ALLOW_TMP=1; shift ;;
        --drop-caches)
            DROP_CACHES=1; shift ;;
        --drop-caches-cmd)
            [ $# -ge 2 ] || die "--drop-caches-cmd requires an argument"
            DROP_CACHES=1
            DROP_CACHES_CMD="$2"; shift 2 ;;
        --baseline)
            [ $# -ge 2 ] || die "--baseline requires an argument"
            BASELINE="$2"; shift 2 ;;
        --dry-run)
            DRY_RUN=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            echo "ERROR: unknown argument: $1" >&2
            usage >&2
            exit 1 ;;
    esac
done

[ "${#VARIANT_SPECS[@]}" -gt 0 ] || die "at least one --variant NAME=DEFCONFIG is required"
[[ "$REPEAT" =~ ^[1-9][0-9]*$ ]] || die "--repeat must be a positive integer"
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer"
[[ "$MIN_FREE_GB" =~ ^[0-9]+$ ]] || die "--min-free-gb must be a non-negative integer"
[ -z "$BASELINE" ] || [ -f "$BASELINE" ] || die "baseline file not found: $BASELINE"

# Resolve and validate variants (order is significant: first variant is cold).
declare -a VARIANT_NAMES=()
declare -a VARIANT_DEFCONFIGS=()
for spec in "${VARIANT_SPECS[@]}"; do
    case "$spec" in
        *=*) ;;
        *) die "invalid --variant '$spec' (expected NAME=DEFCONFIG)" ;;
    esac
    name="${spec%%=*}"
    defconfig="${spec#*=}"
    [[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]] || die "invalid variant name: $name"
    [ -n "$defconfig" ] || die "empty defconfig for variant $name"
    for existing in "${VARIANT_NAMES[@]}"; do
        [ "$existing" = "$name" ] && die "duplicate variant name: $name"
    done
    if [[ "$defconfig" != /* ]]; then
        if [ -f "$TOPDIR/$defconfig" ]; then
            defconfig="$TOPDIR/$defconfig"
        elif [ -f "$TOPDIR/configs/$defconfig" ]; then
            defconfig="$TOPDIR/configs/$defconfig"
        else
            die "defconfig not found for variant $name: $defconfig"
        fi
    fi
    [ -f "$defconfig" ] || die "defconfig not found for variant $name: $defconfig"
    defconfig=$(abspath "$defconfig")
    VARIANT_NAMES+=("$name")
    VARIANT_DEFCONFIGS+=("$defconfig")
done

# Parse scenarios into canonical booleans.
SEL_NO_SSTATE=0
SEL_COLD=0
SEL_SHARED=0
SEL_WARM=0
SEL_WARM_CLEAN=0
IFS=',' read -r -a SCENARIO_TOKENS <<< "$SCENARIOS"
for token in "${SCENARIO_TOKENS[@]}"; do
    token="${token//[[:space:]]/}"
    [ -n "$token" ] || continue
    case "$token" in
        no-sstate)   SEL_NO_SSTATE=1 ;;
        cold)        SEL_COLD=1 ;;
        shared)      SEL_SHARED=1 ;;
        warm)        SEL_WARM=1 ;;
        warm-clean)  SEL_WARM_CLEAN=1; SEL_WARM=1 ;;
        *) die "unknown scenario: $token" ;;
    esac
done
[ $((SEL_NO_SSTATE + SEL_COLD + SEL_SHARED + SEL_WARM + SEL_WARM_CLEAN)) -gt 0 ] \
    || die "no scenarios selected"

SCENARIO_LIST=""
add_scenario_name() {
    if [ -n "$SCENARIO_LIST" ]; then
        SCENARIO_LIST="$SCENARIO_LIST,$1"
    else
        SCENARIO_LIST="$1"
    fi
}
[ "$SEL_NO_SSTATE" -eq 1 ] && add_scenario_name "no-sstate"
[ "$SEL_COLD" -eq 1 ] && add_scenario_name "cold"
[ "$SEL_SHARED" -eq 1 ] && add_scenario_name "shared"
[ "$SEL_WARM" -eq 1 ] && add_scenario_name "warm"
[ "$SEL_WARM_CLEAN" -eq 1 ] && add_scenario_name "warm-clean"

# Defaults and normalization.
[ -n "$WORK_DIR" ] || WORK_DIR="$PWD/sstate-bench-work"
WORK_DIR=$(abspath "$WORK_DIR")
[ -n "$CACHE_DIR" ] || CACHE_DIR="$WORK_DIR/sstate-cache"
CACHE_DIR=$(abspath "$CACHE_DIR")
[ -n "$RESULTS_DIR" ] || RESULTS_DIR="$WORK_DIR/results"
RESULTS_DIR=$(abspath "$RESULTS_DIR")
DL_DIR=$(abspath "$DL_DIR")

if [ "$ALLOW_TMP" -ne 1 ]; then
    for path in "$WORK_DIR" "$CACHE_DIR" "$RESULTS_DIR" "$DL_DIR"; do
        if is_tmp_path "$path"; then
            die "refusing tmpfs path '$path'; choose disk-backed storage or pass --allow-tmp"
        fi
    done
fi

if [ -e "$WORK_DIR" ]; then
    [ -d "$WORK_DIR" ] || die "work-dir exists and is not a directory: $WORK_DIR"
    if dir_has_entries "$WORK_DIR"; then
        die "work-dir must be new or empty: $WORK_DIR"
    fi
fi

# Validate cache lifecycle before doing any work.
cache_for_repeat() {
    local r="$1"
    if [ "$REPEAT" -eq 1 ]; then
        printf '%s' "$CACHE_DIR"
    else
        printf '%s-r%s' "$CACHE_DIR" "$r"
    fi
}

NEED_CACHE=0
if [ "$SEL_COLD" -eq 1 ] || [ "$SEL_SHARED" -eq 1 ] || \
   [ "$SEL_WARM" -eq 1 ] || [ "$SEL_WARM_CLEAN" -eq 1 ]; then
    NEED_CACHE=1
fi
for ((r = 1; r <= REPEAT; r++)); do
    cache_r=$(cache_for_repeat "$r")
    if [ "$SEL_COLD" -eq 1 ]; then
        if dir_has_entries "$cache_r"; then
            die "cache directory must be empty for cold scenario: $cache_r"
        fi
    elif [ "$NEED_CACHE" -eq 1 ]; then
        if ! dir_has_entries "$cache_r"; then
            die "cache directory is empty and cold scenario is not selected: $cache_r"
        fi
    fi
done

phase_name() {
    local mode="$1" variant="$2" repeat="$3"
    if [ "$REPEAT" -gt 1 ]; then
        printf '%s-%s-r%s' "$mode" "$variant" "$repeat"
    else
        printf '%s-%s' "$mode" "$variant"
    fi
}

print_dry_run_plan() {
    echo "[dry-run] work-dir: $WORK_DIR"
    echo "[dry-run] results-dir: $RESULTS_DIR"
    echo "[dry-run] dl-dir: $DL_DIR"
    echo "[dry-run] scenarios: $SCENARIO_LIST"
    echo "[dry-run] variants: ${VARIANT_SPECS[*]}"
    echo "[dry-run] repeat: $REPEAT jobs: $JOBS"
    local r cache_r variant mode phase out
    for ((r = 1; r <= REPEAT; r++)); do
        cache_r=$(cache_for_repeat "$r")
        if [ "$SEL_NO_SSTATE" -eq 1 ]; then
            for variant in "${VARIANT_NAMES[@]}"; do
                phase=$(phase_name "no-sstate" "$variant" "$r")
                out="$WORK_DIR/outputs/$phase"
                echo "[dry-run] phase $phase: variant=$variant mode=no-sstate output=$out cache=disabled"
            done
        fi
        if [ "$SEL_COLD" -eq 1 ]; then
            variant="${VARIANT_NAMES[0]}"
            phase=$(phase_name "cold" "$variant" "$r")
            out="$WORK_DIR/outputs/$phase"
            echo "[dry-run] phase $phase: variant=$variant mode=cold output=$out cache=$cache_r"
        fi
        if [ "$SEL_SHARED" -eq 1 ]; then
            for ((i = 1; i < ${#VARIANT_NAMES[@]}; i++)); do
                variant="${VARIANT_NAMES[$i]}"
                phase=$(phase_name "shared" "$variant" "$r")
                out="$WORK_DIR/outputs/$phase"
                echo "[dry-run] phase $phase: variant=$variant mode=shared output=$out cache=$cache_r"
            done
        fi
        if [ "$SEL_WARM" -eq 1 ]; then
            for variant in "${VARIANT_NAMES[@]}"; do
                phase=$(phase_name "warm" "$variant" "$r")
                out="$WORK_DIR/outputs/$phase"
                echo "[dry-run] phase $phase: variant=$variant mode=warm output=$out cache=$cache_r"
                if [ "$SEL_WARM_CLEAN" -eq 1 ]; then
                    local clean_phase
                    clean_phase=$(phase_name "warm-clean" "$variant" "$r")
                    echo "[dry-run] phase $clean_phase: variant=$variant mode=warm-clean output=$out cache=$cache_r (after make clean)"
                fi
            done
        fi
    done
    if [ "$DROP_CACHES" -eq 1 ]; then
        echo "[dry-run] drop-caches: enabled before every timed phase (${DROP_CACHES_CMD:-default /proc/sys/vm/drop_caches})"
    fi
    echo "[dry-run] planned commands: make defconfig + merge BR2_SSTATE_CACHE fragment + olddefconfig; make -j$JOBS; sstate-stats --format json; sstate-bench-report.py"
    if [ "$NO_PREFETCH" -eq 0 ]; then
        echo "[dry-run] prefetch: make source for each variant into $DL_DIR (untimed)"
    fi
    echo "[dry-run] report: $RESULTS_DIR/results.json $RESULTS_DIR/results.tsv $RESULTS_DIR/summary.md"
}

if [ "$DRY_RUN" -eq 1 ]; then
    print_dry_run_plan
    exit 0
fi

command -v python3 >/dev/null 2>&1 || die "python3 is required for sstate-bench-report.py"

# Preflight free disk space on the filesystem that will hold work-dir.
if [ "$MIN_FREE_GB" -gt 0 ]; then
    probe="$WORK_DIR"
    while [ ! -d "$probe" ]; do
        parent=$(dirname "$probe")
        [ "$parent" != "$probe" ] || break
        probe="$parent"
    done
    avail_kb=$(df -Pk "$probe" | awk 'NR == 2 { print $4 }')
    [ -n "$avail_kb" ] || die "could not determine free space for $WORK_DIR"
    need_kb=$((MIN_FREE_GB * 1024 * 1024))
    if [ "$avail_kb" -lt "$need_kb" ]; then
        die "insufficient free space in $probe: need ${MIN_FREE_GB} GiB, available $((avail_kb / 1024 / 1024)) GiB"
    fi
fi

mkdir -p "$WORK_DIR" "$RESULTS_DIR" "$RESULTS_DIR/logs" \
    "$WORK_DIR/configs" "$WORK_DIR/outputs" "$WORK_DIR/tmp"
export TMPDIR="$WORK_DIR/tmp"
export TMP="$TMPDIR"
export TEMP="$TMPDIR"

PHASES_TSV="$RESULTS_DIR/phases.tsv"
METADATA_TSV="$RESULTS_DIR/metadata.tsv"
printf 'phase\tvariant\tmode\trepeat\tdefconfig\toutput\tcache\tstart_epoch\tend_epoch\tduration_sec\trc\tstats_json\ttiming_tsv\tbuild_time_log\tlog\n' > "$PHASES_TSV"

meta_line() {
    printf '%s\t%s\n' "$1" "$2" >> "$METADATA_TSV"
}
: > "$METADATA_TSV"
git_commit=$(git -C "$TOPDIR" rev-parse HEAD 2>/dev/null || echo unknown)
git_branch=$(git -C "$TOPDIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)
if [ -n "$(git -C "$TOPDIR" status --porcelain --untracked-files=no 2>/dev/null || true)" ]; then
    git_dirty="yes"
else
    git_dirty="no"
fi
variant_meta=""
for ((i = 0; i < ${#VARIANT_NAMES[@]}; i++)); do
    [ -z "$variant_meta" ] || variant_meta="$variant_meta,"
    variant_meta="${variant_meta}${VARIANT_NAMES[$i]}=${VARIANT_DEFCONFIGS[$i]}"
done
meta_line "date" "$(date -Is)"
meta_line "git_commit" "$git_commit"
meta_line "git_branch" "$git_branch"
meta_line "git_dirty" "$git_dirty"
meta_line "work_dir" "$WORK_DIR"
meta_line "cache_dir" "$CACHE_DIR"
meta_line "results_dir" "$RESULTS_DIR"
meta_line "dl_dir" "$DL_DIR"
meta_line "nproc" "$(nproc 2>/dev/null || echo 1)"
meta_line "jobs" "$JOBS"
meta_line "scenarios" "$SCENARIO_LIST"
meta_line "variants" "$variant_meta"
meta_line "repeat" "$REPEAT"
if [ "$DROP_CACHES" -eq 1 ]; then
    meta_line "drop_caches" "yes"
    if [ -n "$DROP_CACHES_CMD" ]; then
        meta_line "drop_caches_cmd" "custom"
    else
        meta_line "drop_caches_cmd" "default"
    fi
else
    meta_line "drop_caches" "no"
fi

make_defconfig() {
    local out="$1" defconfig="$2" logfile="$3"
    mkdir -p "$out"
    local -a cmd=(make -s -C "$TOPDIR" O="$out" BR2_DL_DIR="$DL_DIR")
    if [ "${#MAKE_ARGS[@]}" -gt 0 ]; then
        cmd+=("${MAKE_ARGS[@]}")
    fi
    cmd+=(BR2_DEFCONFIG="$defconfig" defconfig)
    if ! "${cmd[@]}" > "$logfile" 2>&1; then
        tail -n 60 "$logfile" >&2 || true
        die "defconfig failed for $defconfig (see $logfile)"
    fi
}

prepare_phase_output() {
    local variant="$1" defconfig="$2" mode="$3" out="$4" logfile="$5"
    make_defconfig "$out" "$defconfig" "$logfile"
    local frag="$WORK_DIR/configs/${variant}.${mode}.config"
    if [ "$mode" = "no-sstate" ]; then
        printf '# BR2_SSTATE_CACHE is not set\n' > "$frag"
    else
        printf 'BR2_SSTATE_CACHE=y\n' > "$frag"
    fi
    if ! CONFIG_="" "$MERGE_CONFIG" -m -O "$out" "$out/.config" "$frag" >> "$logfile" 2>&1; then
        tail -n 60 "$logfile" >&2 || true
        die "failed to merge sstate configuration for $variant/$mode"
    fi
    local -a cmd=(make -s -C "$TOPDIR" O="$out" BR2_DL_DIR="$DL_DIR")
    if [ "${#MAKE_ARGS[@]}" -gt 0 ]; then
        cmd+=("${MAKE_ARGS[@]}")
    fi
    cmd+=(olddefconfig)
    if ! "${cmd[@]}" >> "$logfile" 2>&1; then
        tail -n 60 "$logfile" >&2 || true
        die "olddefconfig failed for $variant/$mode"
    fi
    if [ "$mode" = "no-sstate" ]; then
        grep -qx '# BR2_SSTATE_CACHE is not set' "$out/.config" || \
            die "failed to disable BR2_SSTATE_CACHE for $variant/$mode"
    else
        grep -qx 'BR2_SSTATE_CACHE=y' "$out/.config" || \
            die "failed to enable BR2_SSTATE_CACHE for $variant/$mode"
    fi
}

drop_filesystem_caches() {
    local phase="$1"
    [ "$DROP_CACHES" -eq 1 ] || return 0
    log "dropping filesystem caches before phase $phase"
    sync
    if [ -n "$DROP_CACHES_CMD" ]; then
        if ! sh -c "$DROP_CACHES_CMD"; then
            die "failed to drop filesystem caches using --drop-caches-cmd"
        fi
    elif [ -w /proc/sys/vm/drop_caches ]; then
        if ! printf '3\n' > /proc/sys/vm/drop_caches; then
            die "failed to write /proc/sys/vm/drop_caches"
        fi
    elif command -v sudo >/dev/null 2>&1; then
        if ! sudo -n sh -c 'printf "3\n" > /proc/sys/vm/drop_caches'; then
            die "cannot drop filesystem caches: passwordless sudo is unavailable; run as root or pass --drop-caches-cmd"
        fi
    else
        die "cannot drop filesystem caches: /proc/sys/vm/drop_caches requires root; run as root or pass --drop-caches-cmd"
    fi
}

run_timed_phase() {
    local variant="$1" mode="$2" repeat="$3" defconfig="$4" out="$5" \
        cache="$6" use_sstate="$7" phase="$8"
    local logfile="$RESULTS_DIR/logs/$phase.log"
    local timing_tsv="$RESULTS_DIR/$phase.timing.tsv"
    local stats_json="$RESULTS_DIR/$phase.stats.json"
    local build_time_copy="$RESULTS_DIR/$phase.build-time.log"
    rm -f "$timing_tsv" "$stats_json" "$build_time_copy"

    local -a env_prefix=(env -u BR2_SSTATE_CACHE_DIR)
    if [ "$use_sstate" = "yes" ]; then
        env_prefix+=(BR2_SSTATE_CACHE_DIR="$cache")
    fi
    local -a cmd=(make -s -C "$TOPDIR" O="$out" BR2_DL_DIR="$DL_DIR")
    if [ "${#MAKE_ARGS[@]}" -gt 0 ]; then
        cmd+=("${MAKE_ARGS[@]}")
    fi
    cmd+=(-j"$JOBS" SSTATE_TIMING=1 SSTATE_TIMING_LOG="$timing_tsv")

    drop_filesystem_caches "$phase"
    log "phase $phase ($mode/$variant) start"
    local start end duration rc
    start=$(date +%s.%N)
    set +e
    "${env_prefix[@]}" "${cmd[@]}" > "$logfile" 2>&1
    rc=$?
    set -e
    end=$(date +%s.%N)
    duration=$(awk -v a="$start" -v b="$end" 'BEGIN { printf "%.3f", b - a }')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$phase" "$variant" "$mode" "$repeat" "$defconfig" "$out" "$cache" \
        "$start" "$end" "$duration" "$rc" "$stats_json" "$timing_tsv" \
        "$build_time_copy" "$logfile" >> "$PHASES_TSV"

    if ! "$STATS_SCRIPT" \
        --build-dir "$out/build" \
        --cache-dir "$cache" \
        --hash-dir "$cache/hashes" \
        --timing-log "$timing_tsv" \
        --format json > "$stats_json" 2> "$RESULTS_DIR/logs/$phase.stats.err"; then
        rm -f "$stats_json" || true
    fi
    if [ -f "$out/build/build-time.log" ]; then
        cp "$out/build/build-time.log" "$build_time_copy"
    fi
    log "phase $phase done rc=$rc duration=${duration}s"
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: build failed for phase $phase; see $logfile" >&2
        tail -n 60 "$logfile" >&2 || true
        return 1
    fi
}

cleanup_output() {
    local out="$1"
    if [ "$KEEP_OUTPUTS" -eq 1 ]; then
        log "keeping output directory $out"
    else
        rm -rf "$out"
    fi
}

if [ "$NO_PREFETCH" -eq 0 ]; then
    log "prefetching sources for ${#VARIANT_NAMES[@]} variant(s)"
    for ((i = 0; i < ${#VARIANT_NAMES[@]}; i++)); do
        variant="${VARIANT_NAMES[$i]}"
        defconfig="${VARIANT_DEFCONFIGS[$i]}"
        out="$WORK_DIR/prefetch/$variant"
        logfile="$RESULTS_DIR/logs/prefetch-$variant.log"
        make_defconfig "$out" "$defconfig" "$logfile"
        log "prefetch variant $variant (make source)"
        local_cmd=(make -s -C "$TOPDIR" O="$out" BR2_DL_DIR="$DL_DIR")
        if [ "${#MAKE_ARGS[@]}" -gt 0 ]; then
            local_cmd+=("${MAKE_ARGS[@]}")
        fi
        local_cmd+=(source)
        set +e
        env -u BR2_SSTATE_CACHE_DIR "${local_cmd[@]}" >> "$logfile" 2>&1
        rc=$?
        set -e
        if [ "$rc" -ne 0 ]; then
            tail -n 60 "$logfile" >&2 || true
            die "source prefetch failed for variant $variant (see $logfile)"
        fi
        rm -rf "$out"
    done
    rm -rf "$WORK_DIR/prefetch"
fi

for ((r = 1; r <= REPEAT; r++)); do
    cache_r=$(cache_for_repeat "$r")
    log "repeat $r/$REPEAT using cache $cache_r"

    if [ "$SEL_NO_SSTATE" -eq 1 ]; then
        for ((i = 0; i < ${#VARIANT_NAMES[@]}; i++)); do
            variant="${VARIANT_NAMES[$i]}"
            defconfig="${VARIANT_DEFCONFIGS[$i]}"
            phase=$(phase_name "no-sstate" "$variant" "$r")
            out="$WORK_DIR/outputs/$phase"
            prepare_phase_output "$variant" "$defconfig" "no-sstate" "$out" \
                "$RESULTS_DIR/logs/$phase.config.log"
            run_timed_phase "$variant" "no-sstate" "$r" "$defconfig" \
                "$out" "$cache_r" "no" "$phase"
            cleanup_output "$out"
        done
    fi

    if [ "$SEL_COLD" -eq 1 ]; then
        variant="${VARIANT_NAMES[0]}"
        defconfig="${VARIANT_DEFCONFIGS[0]}"
        phase=$(phase_name "cold" "$variant" "$r")
        out="$WORK_DIR/outputs/$phase"
        prepare_phase_output "$variant" "$defconfig" "sstate" "$out" \
            "$RESULTS_DIR/logs/$phase.config.log"
        run_timed_phase "$variant" "cold" "$r" "$defconfig" \
            "$out" "$cache_r" "yes" "$phase"
        cleanup_output "$out"
    fi

    if [ "$SEL_SHARED" -eq 1 ]; then
        for ((i = 1; i < ${#VARIANT_NAMES[@]}; i++)); do
            variant="${VARIANT_NAMES[$i]}"
            defconfig="${VARIANT_DEFCONFIGS[$i]}"
            phase=$(phase_name "shared" "$variant" "$r")
            out="$WORK_DIR/outputs/$phase"
            prepare_phase_output "$variant" "$defconfig" "sstate" "$out" \
                "$RESULTS_DIR/logs/$phase.config.log"
            run_timed_phase "$variant" "shared" "$r" "$defconfig" \
                "$out" "$cache_r" "yes" "$phase"
            cleanup_output "$out"
        done
    fi

    if [ "$SEL_WARM" -eq 1 ]; then
        for ((i = 0; i < ${#VARIANT_NAMES[@]}; i++)); do
            variant="${VARIANT_NAMES[$i]}"
            defconfig="${VARIANT_DEFCONFIGS[$i]}"
            phase=$(phase_name "warm" "$variant" "$r")
            out="$WORK_DIR/outputs/$phase"
            prepare_phase_output "$variant" "$defconfig" "sstate" "$out" \
                "$RESULTS_DIR/logs/$phase.config.log"
            run_timed_phase "$variant" "warm" "$r" "$defconfig" \
                "$out" "$cache_r" "yes" "$phase"

            if [ "$SEL_WARM_CLEAN" -eq 1 ]; then
                clean_phase=$(phase_name "warm-clean" "$variant" "$r")
                log "cleaning output for phase $clean_phase"
                clean_cmd=(make -s -C "$TOPDIR" O="$out" BR2_DL_DIR="$DL_DIR")
                if [ "${#MAKE_ARGS[@]}" -gt 0 ]; then
                    clean_cmd+=("${MAKE_ARGS[@]}")
                fi
                clean_cmd+=(clean)
                if ! "${clean_cmd[@]}" > "$RESULTS_DIR/logs/$clean_phase.clean.log" 2>&1; then
                    tail -n 60 "$RESULTS_DIR/logs/$clean_phase.clean.log" >&2 || true
                    die "make clean failed for $clean_phase"
                fi
                run_timed_phase "$variant" "warm-clean" "$r" "$defconfig" \
                    "$out" "$cache_r" "yes" "$clean_phase"
            fi
            cleanup_output "$out"
        done
    fi
done

log "generating benchmark report"
report_args=(
    --results-dir "$RESULTS_DIR"
    --phases-tsv "$PHASES_TSV"
    --metadata-tsv "$METADATA_TSV"
)
if [ -n "$BASELINE" ]; then
    report_args+=(--compare "$BASELINE")
fi
python3 "$REPORT_SCRIPT" "${report_args[@]}"

log "results written to:"
log "  $RESULTS_DIR/results.json"
log "  $RESULTS_DIR/results.tsv"
log "  $RESULTS_DIR/summary.md"
