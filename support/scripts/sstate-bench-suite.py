#!/usr/bin/env python3
# Integrated sstate benchmark suite orchestrator.
#
# Takes a pool of candidate boards, runs the preflight overlap analysis,
# selects high-sharing board combinations (automatically or from explicit
# groups), runs each combination through sstate-bench.sh and combines the
# resulting per-group reports into a suite-level JSON/TSV/Markdown summary.
#
# Uses only the Python standard library.

import argparse
import datetime
import json
import os
import re
import shutil
import subprocess
import sys


TOPDIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
PREFLIGHT_SCRIPT = os.path.join(TOPDIR, "support/scripts",
                                "sstate-bench-preflight.py")
BENCH_SCRIPT = os.path.join(TOPDIR, "support/scripts", "sstate-bench.sh")


def die(message):
    sys.stderr.write("ERROR: {}\n".format(message))
    sys.exit(1)


def log(message):
    sys.stdout.write("==> {}\n".format(message))
    sys.stdout.flush()


def abspath(path):
    return os.path.abspath(path)


def is_tmp_path(path):
    norm = os.path.normpath(path)
    return (norm == "/tmp" or norm.startswith("/tmp/") or
            norm == "/dev/shm" or norm.startswith("/dev/shm/"))


def dir_has_entries(path):
    return os.path.isdir(path) and len(os.listdir(path)) > 0


def load_json(path):
    with open(path, "r") as handle:
        return json.load(handle)


def write_json(path, value):
    with open(path, "w") as handle:
        json.dump(value, handle, indent=2, sort_keys=False)
        handle.write("\n")


def git_metadata():
    commit = "unknown"
    branch = "unknown"
    dirty = "unknown"
    try:
        commit = subprocess.check_output(
            ["git", "-C", TOPDIR, "rev-parse", "HEAD"],
            stderr=subprocess.DEVNULL).decode("utf-8").strip()
        branch = subprocess.check_output(
            ["git", "-C", TOPDIR, "rev-parse", "--abbrev-ref", "HEAD"],
            stderr=subprocess.DEVNULL).decode("utf-8").strip()
        status = subprocess.check_output(
            ["git", "-C", TOPDIR, "status", "--porcelain",
             "--untracked-files=no"],
            stderr=subprocess.DEVNULL).decode("utf-8")
        dirty = "yes" if status.strip() else "no"
    except (OSError, subprocess.CalledProcessError):
        pass
    return commit, branch, dirty


def parse_board_specs(specs):
    boards = []
    seen = set()
    for spec in specs:
        if "=" in spec:
            name, defconfig = spec.split("=", 1)
        else:
            defconfig = spec
            base = os.path.basename(defconfig.rstrip("/"))
            name = re.sub(r'_defconfig$', '', base)
            if not name:
                name = base
        if not re.match(r'^[A-Za-z0-9_.-]+$', name):
            die("invalid board name: {}".format(name))
        if not defconfig:
            die("empty defconfig for board {}".format(name))
        if name in seen:
            die("duplicate board name: {}".format(name))
        seen.add(name)
        boards.append({"name": name, "defconfig": defconfig})
    return boards


def variant_map_from_preflight(preflight):
    result = {}
    for variant in preflight.get("variants", []):
        packages = {}
        for pkg, info in (variant.get("packages") or {}).items():
            packages[pkg] = {"full_sig": info.get("full_sig", ""),
                             "version": info.get("version", "")}
        result[variant["name"]] = {
            "name": variant["name"],
            "defconfig": variant["defconfig"],
            "packages": packages,
        }
    return result


def order_prediction(order, variants):
    """Predict hit/miss counts for an ordered chain of variants."""
    accumulated = {}
    predictions = []
    for name in order:
        packages = variants[name]["packages"]
        hits = 0
        new_packages = 0
        misses = []
        for pkg, info in sorted(packages.items()):
            sig = info["full_sig"]
            if pkg in accumulated and sig in accumulated[pkg]:
                hits += 1
                continue
            if pkg not in accumulated:
                new_packages += 1
                reason = "new-package"
            else:
                reason = "changed"
            misses.append({"package": pkg, "reason": reason})
        total = len(packages)
        predictions.append({
            "variant": name,
            "packages": total,
            "predicted_hits": hits,
            "predicted_misses": total - hits,
            "new_packages": new_packages,
            "predicted_hit_pct": round((hits * 100.0 / total)
                                       if total else 0.0, 2),
            "misses": misses,
        })
        for pkg, info in packages.items():
            accumulated.setdefault(pkg, set()).add(info["full_sig"])
    return predictions


def pair_shared_count(source, target, variants):
    source_pkgs = variants[source]["packages"]
    target_pkgs = variants[target]["packages"]
    shared = 0
    for pkg, info in target_pkgs.items():
        if pkg in source_pkgs and \
                source_pkgs[pkg]["full_sig"] == info["full_sig"]:
            shared += 1
    return shared


def auto_select_groups(variants, min_hit_pct, max_group_size):
    names = list(variants.keys())
    adjacency = {name: set() for name in names}
    for idx, first in enumerate(names):
        for second in names[idx + 1:]:
            shared_ab = pair_shared_count(first, second, variants)
            shared_ba = pair_shared_count(second, first, variants)
            shared = max(shared_ab, shared_ba)
            if shared == 0:
                continue
            total_a = len(variants[first]["packages"])
            total_b = len(variants[second]["packages"])
            pct_a = (shared_ba * 100.0 / total_a) if total_a else 0.0
            pct_b = (shared_ab * 100.0 / total_b) if total_b else 0.0
            if max(pct_a, pct_b) >= min_hit_pct:
                adjacency[first].add(second)
                adjacency[second].add(first)

    # Connected components, preserving candidate order.
    visited = set()
    components = []
    for start in names:
        if start in visited:
            continue
        stack = [start]
        component = []
        visited.add(start)
        while stack:
            current = stack.pop()
            component.append(current)
            for neighbor in reversed(names):
                if neighbor in adjacency[current] and neighbor not in visited:
                    visited.add(neighbor)
                    stack.append(neighbor)
        components.append([name for name in names if name in component])

    groups = []
    group_index = 1
    for component in components:
        remaining = list(component)
        while len(remaining) >= 2:
            best_chain = None
            best_prediction = None
            best_hits = -1
            for start in remaining:
                chain = [start]
                rest = [name for name in remaining if name != start]
                accumulated = {}
                for pkg, info in variants[start]["packages"].items():
                    accumulated.setdefault(pkg, set()).add(info["full_sig"])
                while len(chain) < max_group_size and rest:
                    best_candidate = None
                    best_candidate_hits = -1
                    best_candidate_pct = -1.0
                    for candidate in rest:
                        packages = variants[candidate]["packages"]
                        hits = 0
                        for pkg, info in packages.items():
                            if pkg in accumulated and \
                                    info["full_sig"] in accumulated[pkg]:
                                hits += 1
                        total = len(packages)
                        pct = (hits * 100.0 / total) if total else 0.0
                        if hits > best_candidate_hits or \
                                (hits == best_candidate_hits and
                                 pct > best_candidate_pct):
                            best_candidate = candidate
                            best_candidate_hits = hits
                            best_candidate_pct = pct
                    if best_candidate is None or best_candidate_hits <= 0:
                        break
                    chain.append(best_candidate)
                    rest.remove(best_candidate)
                    for pkg, info in variants[best_candidate]["packages"].items():
                        accumulated.setdefault(pkg, set()).add(
                            info["full_sig"])
                prediction = order_prediction(chain, variants)
                total_hits = sum(item["predicted_hits"]
                                 for item in prediction)
                if total_hits > best_hits:
                    best_hits = total_hits
                    best_chain = chain
                    best_prediction = prediction
            if best_chain is None or len(best_chain) < 2 or best_hits <= 0:
                break
            groups.append({
                "name": "group-{}".format(group_index),
                "variants": best_chain,
                "predicted": best_prediction,
            })
            group_index += 1
            remaining = [name for name in remaining
                         if name not in best_chain]
    return groups


def explicit_groups(group_specs, variants):
    groups = []
    used_names = set()
    for idx, spec in enumerate(group_specs):
        if "=" in spec:
            label, members_text = spec.split("=", 1)
            if "," not in label:
                pass
            else:
                die("invalid --group '{}': expected NAME=v1,v2".format(spec))
        else:
            label = "group-{}".format(idx + 1)
            members_text = spec
        if not re.match(r'^[A-Za-z0-9_.-]+$', label):
            die("invalid group name: {}".format(label))
        if label in used_names:
            die("duplicate group name: {}".format(label))
        used_names.add(label)
        members = [item.strip() for item in members_text.split(",")
                   if item.strip()]
        if len(members) < 2:
            die("group '{}' must contain at least two variants".format(label))
        for member in members:
            if member not in variants:
                die("group '{}' references unknown board '{}'".format(
                    label, member))
        if len(set(members)) != len(members):
            die("group '{}' contains duplicate members".format(label))
        groups.append({
            "name": label,
            "variants": members,
            "predicted": order_prediction(members, variants),
        })
    return groups


def group_prediction_summary(group):
    prediction = group.get("predicted") or []
    return " -> ".join(
        "{}: {}/{} predicted hits ({:.1f}%)".format(
            item["variant"], item["predicted_hits"], item["packages"],
            item["predicted_hit_pct"])
        for item in prediction)


def bench_command(group, variants, group_work, group_results, args):
    cmd = [
        BENCH_SCRIPT,
        "--work-dir", group_work,
        "--results-dir", group_results,
        "--scenarios", args.scenarios,
    ]
    for name in group["variants"]:
        cmd.extend(["--variant", "{}={}".format(
            name, variants[name]["defconfig"])])
    if args.jobs is not None:
        cmd.extend(["--jobs", str(args.jobs)])
    if args.dl_dir:
        cmd.extend(["--dl-dir", args.dl_dir])
    for make_arg in args.make_arg:
        cmd.extend(["--make-arg", make_arg])
    if args.repeat is not None:
        cmd.extend(["--repeat", str(args.repeat)])
    if args.keep_outputs:
        cmd.append("--keep-outputs")
    if args.no_prefetch:
        cmd.append("--no-prefetch")
    if args.min_free_gb is not None:
        cmd.extend(["--min-free-gb", str(args.min_free_gb)])
    if args.allow_tmp:
        cmd.append("--allow-tmp")
    if args.drop_caches:
        cmd.append("--drop-caches")
    if args.drop_caches_cmd:
        cmd.extend(["--drop-caches-cmd", args.drop_caches_cmd])
    if args.baseline:
        cmd.extend(["--baseline", args.baseline])
    return cmd


def phase_summary(phase):
    stats = phase.get("stats") or {}
    build = stats.get("build") or {}
    cache = stats.get("cache") or {}
    timing = phase.get("timing") or {}
    saving = phase.get("savings") or {}
    return {
        "phase": phase.get("phase", ""),
        "variant": phase.get("variant", ""),
        "mode": phase.get("mode", ""),
        "repeat": phase.get("repeat", ""),
        "duration_sec": phase.get("duration_sec", 0),
        "rc": phase.get("rc", 1),
        "baseline_sec": saving.get("baseline_sec"),
        "saved_sec": saving.get("saved_sec"),
        "saved_pct": saving.get("saved_pct"),
        "speedup": saving.get("speedup"),
        "packages": build.get("packages", 0),
        "hits": build.get("hits", 0),
        "misses": build.get("misses", 0),
        "excluded": build.get("excluded", 0),
        "cache_manifests": cache.get("manifests", 0),
        "cache_artifacts": cache.get("artifacts", 0),
        "cache_size_kb": cache.get("size_kb", 0),
        "timing": timing,
    }


def extract_package_rows(group_name, phases):
    rows = []
    for phase in phases:
        stats = phase.get("stats") or {}
        build = stats.get("build") or {}
        mappings = [
            ("restored", "restored_packages"),
            ("missed", "missed_packages"),
            ("excluded", "excluded_packages"),
        ]
        for status, key in mappings:
            for item in build.get(key) or []:
                if isinstance(item, dict):
                    pkg = item.get("name", "")
                    pkg_hash = item.get("hash", "")
                else:
                    pkg = str(item)
                    pkg_hash = ""
                rows.append({
                    "group": group_name,
                    "phase": phase.get("phase", ""),
                    "variant": phase.get("variant", ""),
                    "mode": phase.get("mode", ""),
                    "status": status,
                    "package": pkg,
                    "hash": pkg_hash,
                })
    return rows


def compute_chain_summary(phases):
    baselines = {}
    for phase in phases:
        if phase.get("mode") == "no-sstate":
            baselines[phase.get("variant", "")] = phase.get(
                "duration_sec", 0)
    chain_phases = [phase for phase in phases
                    if phase.get("mode") in ("cold", "shared")]
    if not chain_phases:
        return {
            "variants": [],
            "baseline_total_sec": None,
            "chain_total_sec": 0.0,
            "saved_sec": None,
            "saved_pct": None,
            "speedup": None,
            "hits": 0,
            "misses": 0,
            "excluded": 0,
            "hit_pct": None,
            "shared_phase_hits": 0,
            "shared_phase_misses": 0,
            "shared_phase_hit_pct": None,
        }
    chain_variants = []
    for phase in chain_phases:
        variant = phase.get("variant", "")
        if variant not in chain_variants:
            chain_variants.append(variant)
    chain_total = sum(float(phase.get("duration_sec", 0) or 0)
                      for phase in chain_phases)
    complete_baseline = all(variant in baselines
                            for variant in chain_variants)
    baseline_total = None
    if complete_baseline:
        baseline_total = sum(float(baselines[variant])
                             for variant in chain_variants)
    hits = 0
    misses = 0
    excluded = 0
    for phase in chain_phases:
        stats = phase.get("stats") or {}
        build = stats.get("build") or {}
        hits += int(build.get("hits", 0) or 0)
        misses += int(build.get("misses", 0) or 0)
        excluded += int(build.get("excluded", 0) or 0)
    cacheable = hits + misses
    hit_pct = round(hits * 100.0 / cacheable, 2) if cacheable else None
    shared_phases = [phase for phase in chain_phases
                     if phase.get("mode") == "shared"]
    shared_hits = 0
    shared_misses = 0
    for phase in shared_phases:
        stats = phase.get("stats") or {}
        build = stats.get("build") or {}
        shared_hits += int(build.get("hits", 0) or 0)
        shared_misses += int(build.get("misses", 0) or 0)
    shared_cacheable = shared_hits + shared_misses
    shared_hit_pct = (round(shared_hits * 100.0 / shared_cacheable, 2)
                      if shared_cacheable else None)
    saved = None
    saved_pct = None
    speedup = None
    if baseline_total is not None:
        saved = baseline_total - chain_total
        if baseline_total > 0:
            saved_pct = round(saved * 100.0 / baseline_total, 2)
        if chain_total > 0:
            speedup = baseline_total / chain_total
    return {
        "variants": chain_variants,
        "baseline_total_sec": baseline_total,
        "chain_total_sec": chain_total,
        "saved_sec": saved,
        "saved_pct": saved_pct,
        "speedup": speedup,
        "hits": hits,
        "misses": misses,
        "excluded": excluded,
        "hit_pct": hit_pct,
        "shared_phase_hits": shared_hits,
        "shared_phase_misses": shared_misses,
        "shared_phase_hit_pct": shared_hit_pct,
    }


def fmt_opt(value, fmt="{:.3f}"):
    if value is None:
        return ""
    try:
        return fmt.format(value)
    except (ValueError, TypeError):
        return str(value)


def fmt_int(value):
    if value is None:
        return ""
    return str(value)


def write_suite_matrix(path, group_reports):
    columns = [
        "group", "phase", "variant", "mode", "duration_sec", "rc",
        "baseline_sec", "saved_sec", "saved_pct", "speedup", "hits",
        "misses", "excluded", "cache_manifests", "cache_size_kb",
        "check_total_ms", "check_restore_ms", "check_relocate_ms",
        "capture_total_ms", "filelist_ms",
    ]
    with open(path, "w") as handle:
        handle.write("\t".join(columns) + "\n")
        for group in group_reports:
            for phase in group["phases"]:
                timing = phase.get("timing") or {}
                values = [
                    group["name"],
                    phase["phase"],
                    phase["variant"],
                    phase["mode"],
                    fmt_opt(phase["duration_sec"]),
                    fmt_int(phase["rc"]),
                    fmt_opt(phase["baseline_sec"]),
                    fmt_opt(phase["saved_sec"]),
                    fmt_opt(phase["saved_pct"], "{:.2f}"),
                    fmt_opt(phase["speedup"], "{:.2f}"),
                    fmt_int(phase["hits"]),
                    fmt_int(phase["misses"]),
                    fmt_int(phase["excluded"]),
                    fmt_int(phase["cache_manifests"]),
                    fmt_int(phase["cache_size_kb"]),
                    fmt_int(timing.get("check_total_ms", 0)),
                    fmt_int(timing.get("check_restore_ms", 0)),
                    fmt_int(timing.get("check_relocate_ms", 0)),
                    fmt_int(timing.get("capture_total_ms", 0)),
                    fmt_int(timing.get("filelist_ms", 0)),
                ]
                handle.write("\t".join(values) + "\n")


def write_suite_packages(path, package_rows):
    with open(path, "w") as handle:
        handle.write("group\tphase\tvariant\tmode\tstatus\tpackage\thash\n")
        for row in package_rows:
            handle.write("{}\t{}\t{}\t{}\t{}\t{}\t{}\n".format(
                row["group"], row["phase"], row["variant"], row["mode"],
                row["status"], row["package"], row["hash"]))


def write_suite_chain(path, group_reports):
    columns = [
        "group", "variants", "baseline_total_sec", "chain_total_sec",
        "saved_sec", "saved_pct", "speedup", "hits", "misses", "excluded",
        "hit_pct", "shared_phase_hits", "shared_phase_misses",
        "shared_phase_hit_pct",
    ]
    with open(path, "w") as handle:
        handle.write("\t".join(columns) + "\n")
        for group in group_reports:
            chain = group["chain"]
            values = [
                group["name"],
                ",".join(group["variants"]),
                fmt_opt(chain.get("baseline_total_sec")),
                fmt_opt(chain.get("chain_total_sec")),
                fmt_opt(chain.get("saved_sec")),
                fmt_opt(chain.get("saved_pct"), "{:.2f}"),
                fmt_opt(chain.get("speedup"), "{:.2f}"),
                fmt_int(chain.get("hits")),
                fmt_int(chain.get("misses")),
                fmt_int(chain.get("excluded")),
                fmt_opt(chain.get("hit_pct"), "{:.2f}"),
                fmt_int(chain.get("shared_phase_hits")),
                fmt_int(chain.get("shared_phase_misses")),
                fmt_opt(chain.get("shared_phase_hit_pct"), "{:.2f}"),
            ]
            handle.write("\t".join(values) + "\n")


def write_summary(path, metadata, selection, group_reports, preflight_path):
    lines = []
    lines.append("# sstate benchmark suite report")
    lines.append("")
    lines.append("- Buildroot commit: `{}`".format(metadata.get("git_commit")))
    lines.append("- Git branch: `{}` (dirty: {})".format(
        metadata.get("git_branch"), metadata.get("git_dirty")))
    lines.append("- Date: {}".format(metadata.get("date")))
    lines.append("- Work dir: `{}`".format(metadata.get("work_dir")))
    lines.append("- Results dir: `{}`".format(metadata.get("results_dir")))
    lines.append("- Scenarios: {}".format(metadata.get("scenarios")))
    lines.append("- Selection mode: {}".format(selection.get("mode")))
    if selection.get("mode") == "auto":
        lines.append("- Auto thresholds: min-hit-pct={}, max-group-size={}".format(
            selection.get("min_hit_pct"), selection.get("max_group_size")))
    lines.append("- Preflight report: `{}`".format(preflight_path))
    lines.append("")
    lines.append("## Selected combinations")
    lines.append("")
    lines.append("| Group | Ordered variants | Predicted sharing |")
    lines.append("|---|---|---|")
    for group in selection.get("groups", []):
        lines.append("| {} | {} | {} |".format(
            group["name"], " -> ".join(group["variants"]),
            group_prediction_summary(group)))
    lines.append("")
    chain_by_name = {group["name"]: group["chain"]
                     for group in group_reports}
    lines.append("## Group chain summary")
    lines.append("")
    lines.append("| Group | Chain | Baseline (s) | Chain (s) | Saved (s) | Saved (%) | Speedup | Chain hits/misses | Hit (%) | Shared-phase hit (%) |")
    lines.append("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|")
    for group in selection.get("groups", []):
        name = group["name"]
        chain = chain_by_name.get(name, {})
        lines.append("| {} | {} | {} | {} | {} | {} | {} | {}/{} | {} | {} |".format(
            name, " -> ".join(group["variants"]),
            fmt_opt(chain.get("baseline_total_sec")),
            fmt_opt(chain.get("chain_total_sec")),
            fmt_opt(chain.get("saved_sec")),
            fmt_opt(chain.get("saved_pct"), "{:.2f}"),
            fmt_opt(chain.get("speedup"), "{:.2f}"),
            fmt_int(chain.get("hits")), fmt_int(chain.get("misses")),
            fmt_opt(chain.get("hit_pct"), "{:.2f}"),
            fmt_opt(chain.get("shared_phase_hit_pct"), "{:.2f}")))
    lines.append("")
    for group in group_reports:
        lines.append("## Group {}: {}".format(
            group["name"], " -> ".join(group["variants"])))
        lines.append("")
        lines.append("Predicted: {}".format(
            group_prediction_summary({"predicted": group["predicted"]})))
        lines.append("")
        lines.append("| Phase | Variant | Mode | Duration (s) | Saved vs baseline | Hits | Misses | Excluded | check ms | restore ms | relocate ms | capture ms | filelist ms |")
        lines.append("|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
        for phase in group["phases"]:
            timing = phase.get("timing") or {}
            saved = ""
            if phase.get("saved_sec") is not None:
                saved = "{}s ({:.1f}%, {:.2f}x)".format(
                    fmt_opt(phase["saved_sec"]),
                    phase["saved_pct"] if phase.get("saved_pct") is not None
                    else 0.0,
                    phase["speedup"] if phase.get("speedup") is not None
                    else 0.0)
            lines.append("| {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} | {} |".format(
                phase["phase"], phase["variant"], phase["mode"],
                fmt_opt(phase["duration_sec"]), saved,
                fmt_int(phase["hits"]), fmt_int(phase["misses"]),
                fmt_int(phase["excluded"]),
                fmt_int(timing.get("check_total_ms", 0)),
                fmt_int(timing.get("check_restore_ms", 0)),
                fmt_int(timing.get("check_relocate_ms", 0)),
                fmt_int(timing.get("capture_total_ms", 0)),
                fmt_int(timing.get("filelist_ms", 0))))
        lines.append("")
        chain = group["chain"]
        lines.append("Chain incremental summary: baseline {:.3f}s, chain "
                     "{:.3f}s, saved {}, speedup {}, shared-phase hits/misses "
                     "{}/{}, shared-phase hit {}%".format(
                         chain.get("baseline_total_sec") or 0.0,
                         chain.get("chain_total_sec") or 0.0,
                         fmt_opt(chain.get("saved_sec")) or "n/a",
                         fmt_opt(chain.get("speedup"), "{:.2f}") or "n/a",
                         chain.get("shared_phase_hits", 0),
                         chain.get("shared_phase_misses", 0),
                         fmt_opt(chain.get("shared_phase_hit_pct"),
                                 "{:.2f}") or "n/a"))
        lines.append("")
    lines.append("## Artifacts")
    lines.append("")
    lines.append("- `suite-results.json`: complete machine-readable suite results")
    lines.append("- `suite-matrix.tsv`: phase-level metrics across groups")
    lines.append("- `suite-chain.tsv`: chain-level incremental savings")
    lines.append("- `suite-packages.tsv`: per-phase package hit/miss/excluded rows")
    lines.append("- `selection.json`: selected groups and predicted sharing")
    lines.append("- `preflight.json`: full preflight analysis")
    lines.append("")
    with open(path, "w") as handle:
        handle.write("\n".join(lines))


def main(argv):
    parser = argparse.ArgumentParser(
        description="Select and benchmark sstate-sharing board combinations")
    parser.add_argument("--board", action="append", default=[],
                        help="Candidate board NAME=DEFCONFIG (repeatable)")
    parser.add_argument("--group", action="append", default=[],
                        help="Explicit ordered group NAME=v1,v2[,v3] "
                             "(repeatable; labels refer to --board names)")
    parser.add_argument("--selection", choices=["auto", "explicit"],
                        default=None)
    parser.add_argument("--min-hit-pct", type=float, default=10.0,
                        help="Auto-selection similarity threshold (default: 10)")
    parser.add_argument("--max-group-size", type=int, default=4,
                        help="Maximum variants per auto-selected group "
                             "(default: 4)")
    parser.add_argument("--work-dir", default=os.path.join(
        os.getcwd(), "sstate-suite-work"))
    parser.add_argument("--results-dir", default="")
    parser.add_argument("--preflight-json", default="",
                        help="Reuse an existing preflight JSON report")
    parser.add_argument("--scenarios", default="no-sstate,cold,shared,warm")
    parser.add_argument("--jobs", type=int, default=None)
    parser.add_argument("--dl-dir", default="")
    parser.add_argument("--make-arg", action="append", default=[])
    parser.add_argument("--repeat", type=int, default=None)
    parser.add_argument("--keep-outputs", action="store_true")
    parser.add_argument("--no-prefetch", action="store_true")
    parser.add_argument("--min-free-gb", type=int, default=None)
    parser.add_argument("--allow-tmp", action="store_true")
    parser.add_argument("--drop-caches", action="store_true",
                        help="Drop filesystem caches before every timed phase")
    parser.add_argument("--drop-caches-cmd", default="",
                        help="Custom cache-drop command (implies --drop-caches)")
    parser.add_argument("--baseline", default="")
    parser.add_argument("--force", action="store_true",
                        help="Rerun/overwrite managed group directories")
    parser.add_argument("--dry-run", action="store_true",
                        help="Run preflight/selection and print the plan")
    args = parser.parse_args(argv)

    if args.drop_caches_cmd:
        args.drop_caches = True
    if args.max_group_size < 2:
        die("--max-group-size must be at least 2")
    if args.selection is None:
        args.selection = "explicit" if args.group else "auto"
    if args.selection == "explicit" and not args.group:
        die("--selection explicit requires at least one --group")
    if args.selection == "auto" and args.group:
        die("--group cannot be combined with --selection auto")

    work_dir = abspath(args.work_dir)
    results_dir = abspath(args.results_dir) if args.results_dir else \
        os.path.join(work_dir, "results")
    if not args.allow_tmp:
        for path in (work_dir, results_dir):
            if is_tmp_path(path):
                die("refusing tmpfs path '{}'; use disk-backed storage or "
                    "--allow-tmp".format(path))
    if os.path.exists(work_dir) and not os.path.isdir(work_dir):
        die("work dir is not a directory: {}".format(work_dir))
    if dir_has_entries(work_dir) and not args.force:
        die("work dir must be new or empty: {} (use --force to reuse "
            "managed outputs)".format(work_dir))
    os.makedirs(work_dir, exist_ok=True)
    os.makedirs(results_dir, exist_ok=True)
    os.makedirs(os.path.join(work_dir, "tmp"), exist_ok=True)

    env = os.environ.copy()
    env["TMPDIR"] = os.path.join(work_dir, "tmp")
    env["TMP"] = env["TMPDIR"]
    env["TEMP"] = env["TMPDIR"]

    preflight_path = os.path.join(results_dir, "preflight.json")
    if args.preflight_json:
        source = abspath(args.preflight_json)
        if not os.path.isfile(source):
            die("preflight JSON not found: {}".format(source))
        preflight = load_json(source)
        if source != preflight_path:
            shutil.copyfile(source, preflight_path)
        log("using existing preflight report {}".format(source))
    else:
        boards = parse_board_specs(args.board)
        if not boards:
            die("at least one --board is required unless --preflight-json "
                "is given")
        preflight_work = os.path.join(work_dir, "preflight")
        cmd = [PREFLIGHT_SCRIPT]
        for board in boards:
            cmd.extend(["--variant", "{}={}".format(
                board["name"], board["defconfig"])])
        cmd.extend([
            "--work-dir", preflight_work,
            "--format", "json",
            "--output", preflight_path,
        ])
        if args.allow_tmp:
            cmd.append("--allow-tmp")
        log("running preflight analysis for {} board(s)".format(len(boards)))
        rc = subprocess.call(cmd, env=env)
        if rc != 0:
            die("preflight analysis failed (rc={})".format(rc))
        preflight = load_json(preflight_path)

    variants = variant_map_from_preflight(preflight)
    if not variants:
        die("preflight report contains no variants")

    if args.selection == "auto":
        groups = auto_select_groups(variants, args.min_hit_pct,
                                    args.max_group_size)
        if not groups:
            die("no board combination met --min-hit-pct {}; lower the "
                "threshold, add better candidates, or use --group".format(
                    args.min_hit_pct))
    else:
        groups = explicit_groups(args.group, variants)

    selection = {
        "schema": "sstate-bench-selection-v1",
        "mode": args.selection,
        "min_hit_pct": args.min_hit_pct if args.selection == "auto" else None,
        "max_group_size": args.max_group_size
        if args.selection == "auto" else None,
        "boards": [
            {"name": name, "defconfig": variants[name]["defconfig"]}
            for name in variants
        ],
        "groups": groups,
    }
    selection_path = os.path.join(results_dir, "selection.json")
    write_json(selection_path, selection)

    log("selected {} group(s):".format(len(groups)))
    for group in groups:
        log("  {}: {} ({})".format(
            group["name"], " -> ".join(group["variants"]),
            group_prediction_summary(group)))

    if args.dry_run:
        print("[dry-run] selection file: {}".format(selection_path))
        print("[dry-run] preflight file: {}".format(preflight_path))
        for group in groups:
            group_work = os.path.join(work_dir, "groups", group["name"])
            group_results = os.path.join(results_dir, "groups",
                                         group["name"])
            print("[dry-run] group {}: work={} results={}".format(
                group["name"], group_work, group_results))
            print("          command: {}".format(" ".join(
                bench_command(group, variants, group_work, group_results,
                              args))))
        return 0

    if args.baseline and not os.path.isfile(args.baseline):
        die("baseline results JSON not found: {}".format(args.baseline))

    group_reports = []
    for group in groups:
        group_name = group["name"]
        group_work = os.path.join(work_dir, "groups", group_name)
        group_results = os.path.join(results_dir, "groups", group_name)
        result_json = os.path.join(group_results, "results.json")
        if os.path.isfile(result_json) and not args.force:
            log("group {} already has results, skipping (use --force to "
                "rerun): {}".format(group_name, result_json))
        else:
            if args.force:
                if os.path.isdir(group_work):
                    shutil.rmtree(group_work)
                if os.path.isdir(group_results):
                    shutil.rmtree(group_results)
            elif dir_has_entries(group_work):
                die("group work dir exists without results: {} (use --force "
                    "to clean and rerun)".format(group_work))
            cmd = bench_command(group, variants, group_work, group_results,
                                args)
            log("running group {}: {}".format(
                group_name, " -> ".join(group["variants"])))
            rc = subprocess.call(cmd, env=env)
            if rc != 0:
                die("benchmark failed for group {} (rc={})".format(
                    group_name, rc))
            if not os.path.isfile(result_json):
                die("benchmark for group {} did not produce {}".format(
                    group_name, result_json))

        group_data = load_json(result_json)
        phases = group_data.get("phases") or []
        summaries = [phase_summary(phase) for phase in phases]
        package_rows = extract_package_rows(group_name, phases)
        group_reports.append({
            "name": group_name,
            "variants": group["variants"],
            "predicted": group["predicted"],
            "results_dir": group_results,
            "results_json": result_json,
            "phases": summaries,
            "chain": compute_chain_summary(phases),
            "package_rows": package_rows,
        })

    git_commit, git_branch, git_dirty = git_metadata()
    metadata = {
        "date": datetime.datetime.now().astimezone().isoformat(
            timespec="seconds"),
        "git_commit": git_commit,
        "git_branch": git_branch,
        "git_dirty": git_dirty,
        "work_dir": work_dir,
        "results_dir": results_dir,
        "scenarios": args.scenarios,
        "drop_caches": "yes" if args.drop_caches else "no",
        "preflight_json": preflight_path,
    }
    suite = {
        "schema": "sstate-bench-suite-v1",
        "metadata": metadata,
        "selection": selection,
        "groups": [
            {
                "name": group["name"],
                "variants": group["variants"],
                "predicted": group["predicted"],
                "results_dir": group["results_dir"],
                "results_json": group["results_json"],
                "phases": group["phases"],
                "chain": group["chain"],
            }
            for group in group_reports
        ],
    }
    write_json(os.path.join(results_dir, "suite-results.json"), suite)
    write_suite_matrix(os.path.join(results_dir, "suite-matrix.tsv"),
                       group_reports)
    write_suite_chain(os.path.join(results_dir, "suite-chain.tsv"),
                      group_reports)
    package_rows = []
    for group in group_reports:
        package_rows.extend(group["package_rows"])
    write_suite_packages(os.path.join(results_dir, "suite-packages.tsv"),
                         package_rows)
    write_summary(os.path.join(results_dir, "suite-summary.md"),
                  metadata, selection, group_reports, preflight_path)

    log("suite results written to:")
    log("  {}".format(os.path.join(results_dir, "suite-results.json")))
    log("  {}".format(os.path.join(results_dir, "suite-matrix.tsv")))
    log("  {}".format(os.path.join(results_dir, "suite-chain.tsv")))
    log("  {}".format(os.path.join(results_dir, "suite-packages.tsv")))
    log("  {}".format(os.path.join(results_dir, "suite-summary.md")))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
