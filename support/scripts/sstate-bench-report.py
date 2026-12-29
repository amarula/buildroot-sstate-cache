#!/usr/bin/env python3
# Aggregate sstate-bench phase results into JSON, TSV and Markdown reports.
# Uses only the Python standard library.

import argparse
import json
import os
import sys


def read_tsv(path):
    rows = []
    if not os.path.isfile(path):
        return rows
    with open(path, "r") as handle:
        header = None
        for raw in handle:
            line = raw.rstrip("\n")
            if not line:
                continue
            fields = line.split("\t")
            if header is None:
                header = fields
                continue
            row = {}
            for i, name in enumerate(header):
                row[name] = fields[i] if i < len(fields) else ""
            rows.append(row)
    return rows


def read_metadata(path):
    meta = {}
    if not os.path.isfile(path):
        return meta
    with open(path, "r") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if not line or "\t" not in line:
                continue
            key, value = line.split("\t", 1)
            meta[key] = value
    return meta


def load_json(path):
    if not path or not os.path.isfile(path):
        return None
    try:
        with open(path, "r") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None


def timing_from_stats(stats):
    if not stats:
        return {}
    timing = stats.get("timing") or {}
    check = timing.get("check") or {}
    capture = timing.get("capture") or {}
    filelist = timing.get("filelist") or {}
    return {
        "check_hash_ms": check.get("hash_ms", 0),
        "check_lock_ms": check.get("lock_ms", 0),
        "check_verify_ms": check.get("verify_ms", 0),
        "check_prepare_ms": check.get("prepare_ms", 0),
        "check_restore_ms": check.get("restore_ms", 0),
        "check_relocate_ms": check.get("relocate_ms", 0),
        "check_total_ms": check.get("total_ms", 0),
        "capture_total_ms": capture.get("total_ms", 0),
        "filelist_ms": filelist.get("ms", 0),
    }


def fmt_sec(value):
    return "{:.3f}".format(value)


def build_report(results_dir, metadata, phase_rows, baseline_path):
    phases = []
    for row in phase_rows:
        stats = load_json(row.get("stats_json", ""))
        duration = float(row.get("duration_sec", "0") or 0)
        phase = {
            "phase": row.get("phase", ""),
            "variant": row.get("variant", ""),
            "mode": row.get("mode", ""),
            "repeat": row.get("repeat", ""),
            "defconfig": row.get("defconfig", ""),
            "output": row.get("output", ""),
            "cache": row.get("cache", ""),
            "start_epoch": float(row.get("start_epoch", "0") or 0),
            "end_epoch": float(row.get("end_epoch", "0") or 0),
            "duration_sec": duration,
            "rc": int(row.get("rc", "1") or 1),
            "logs": {
                "build": row.get("log", ""),
                "stats": row.get("stats_json", ""),
                "timing": row.get("timing_tsv", ""),
                "build_time": row.get("build_time_log", ""),
            },
            "stats": stats,
            "timing": timing_from_stats(stats),
        }
        phases.append(phase)

    baselines = {}
    baselines_by_key = {}
    baseline_lists = {}
    for phase in phases:
        if phase["mode"] == "no-sstate":
            repeat = phase.get("repeat", "") or ""
            baselines_by_key[(phase["variant"], repeat)] = phase["duration_sec"]
            baseline_lists.setdefault(phase["variant"], []).append(
                phase["duration_sec"])
    for variant, values in baseline_lists.items():
        baselines[variant] = sum(values) / len(values)

    savings = []
    for phase in phases:
        repeat = phase.get("repeat", "") or ""
        base = None
        if phase["mode"] != "no-sstate":
            base = baselines_by_key.get((phase["variant"], repeat))
            if base is None:
                base = baselines.get(phase["variant"])
        entry = {
            "phase": phase["phase"],
            "variant": phase["variant"],
            "mode": phase["mode"],
            "baseline_sec": base,
            "duration_sec": phase["duration_sec"],
            "saved_sec": None,
            "saved_pct": None,
            "speedup": None,
        }
        if base is not None and phase["mode"] != "no-sstate":
            saved = base - phase["duration_sec"]
            entry["saved_sec"] = saved
            if base > 0:
                entry["saved_pct"] = (saved / base) * 100.0
            if phase["duration_sec"] > 0:
                entry["speedup"] = base / phase["duration_sec"]
        savings.append(entry)
        phase["savings"] = entry

    comparison = []
    if baseline_path:
        previous = load_json(baseline_path)
        if previous:
            prev_map = {}
            prev_map_no_repeat = {}
            for item in previous.get("phases") or []:
                repeat = str(item.get("repeat", "") or "")
                key = (item.get("variant", ""), item.get("mode", ""), repeat)
                prev_map[key] = item
                prev_map_no_repeat[(item.get("variant", ""),
                                    item.get("mode", ""))] = item
            for phase in phases:
                repeat = str(phase.get("repeat", "") or "")
                key = (phase["variant"], phase["mode"], repeat)
                old = prev_map.get(key)
                if not old:
                    old = prev_map_no_repeat.get((phase["variant"],
                                                  phase["mode"]))
                if not old:
                    continue
                old_dur = float(old.get("duration_sec", 0) or 0)
                cur_dur = phase["duration_sec"]
                old_stats = old.get("stats") or {}
                cur_stats = phase.get("stats") or {}
                old_build = old_stats.get("build") or {}
                cur_build = cur_stats.get("build") or {}
                old_timing = timing_from_stats(old_stats)
                cur_timing = timing_from_stats(cur_stats)
                entry = {
                    "phase": phase["phase"],
                    "variant": phase["variant"],
                    "mode": phase["mode"],
                    "previous_sec": old_dur,
                    "current_sec": cur_dur,
                    "delta_sec": cur_dur - old_dur,
                    "delta_pct": ((cur_dur - old_dur) / old_dur * 100.0)
                                 if old_dur > 0 else None,
                    "hits_delta": (cur_build.get("hits", 0) or 0) -
                                  (old_build.get("hits", 0) or 0),
                    "misses_delta": (cur_build.get("misses", 0) or 0) -
                                    (old_build.get("misses", 0) or 0),
                    "timing_delta_ms": {
                        k: (cur_timing.get(k, 0) or 0) -
                           (old_timing.get(k, 0) or 0)
                        for k in cur_timing
                    },
                }
                comparison.append(entry)

    report = {
        "schema": "sstate-bench-v1",
        "metadata": metadata,
        "phases": phases,
        "summary": {
            "baselines": baselines,
            "savings": savings,
        },
        "comparison": comparison,
    }
    return report


def write_tsv(path, report):
    columns = [
        "phase", "variant", "mode", "duration_sec", "rc", "baseline_sec",
        "saved_sec", "saved_pct", "speedup", "hits", "misses", "excluded",
        "cache_manifests", "cache_size_kb", "check_total_ms",
        "check_restore_ms", "check_relocate_ms", "capture_total_ms",
        "filelist_ms",
    ]
    with open(path, "w") as handle:
        handle.write("\t".join(columns) + "\n")
        for phase in report["phases"]:
            stats = phase.get("stats") or {}
            build = stats.get("build") or {}
            cache = stats.get("cache") or {}
            timing = phase.get("timing") or {}
            saving = phase.get("savings") or {}
            values = [
                phase["phase"],
                phase["variant"],
                phase["mode"],
                fmt_sec(phase["duration_sec"]),
                str(phase["rc"]),
                "" if saving.get("baseline_sec") is None
                   else fmt_sec(saving["baseline_sec"]),
                "" if saving.get("saved_sec") is None
                   else fmt_sec(saving["saved_sec"]),
                "" if saving.get("saved_pct") is None
                   else "{:.2f}".format(saving["saved_pct"]),
                "" if saving.get("speedup") is None
                   else "{:.2f}".format(saving["speedup"]),
                str(build.get("hits", "")),
                str(build.get("misses", "")),
                str(build.get("excluded", "")),
                str(cache.get("manifests", "")),
                str(cache.get("size_kb", "")),
                str(timing.get("check_total_ms", "")),
                str(timing.get("check_restore_ms", "")),
                str(timing.get("check_relocate_ms", "")),
                str(timing.get("capture_total_ms", "")),
                str(timing.get("filelist_ms", "")),
            ]
            handle.write("\t".join(values) + "\n")


def write_markdown(path, report):
    meta = report.get("metadata") or {}
    lines = []
    lines.append("# sstate-bench report")
    lines.append("")
    if meta:
        lines.append("- Buildroot commit: `{}`".format(meta.get("git_commit", "unknown")))
        lines.append("- Date: {}".format(meta.get("date", "unknown")))
        lines.append("- Work dir: `{}`".format(meta.get("work_dir", "")))
        lines.append("- Cache dir: `{}`".format(meta.get("cache_dir", "")))
        lines.append("- CPUs: {}".format(meta.get("nproc", "unknown")))
        lines.append("- Scenarios: {}".format(meta.get("scenarios", "")))
        lines.append("")
    lines.append("## Phases")
    lines.append("")
    lines.append("| Phase | Variant | Mode | Duration (s) | Saved vs baseline | Hits | Misses | Excluded | Cache manifests | rc |")
    lines.append("|---|---|---|---:|---:|---:|---:|---:|---:|---:|")
    for phase in report["phases"]:
        stats = phase.get("stats") or {}
        build = stats.get("build") or {}
        cache = stats.get("cache") or {}
        saving = phase.get("savings") or {}
        saved = ""
        if saving.get("saved_sec") is not None:
            saved = "{}s ({:.1f}%, {:.2f}x)".format(
                fmt_sec(saving["saved_sec"]), saving["saved_pct"],
                saving["speedup"] if saving["speedup"] else 0)
        lines.append("| {} | {} | {} | {} | {} | {} | {} | {} | {} | {} |".format(
            phase["phase"], phase["variant"], phase["mode"],
            fmt_sec(phase["duration_sec"]), saved,
            build.get("hits", ""), build.get("misses", ""),
            build.get("excluded", ""), cache.get("manifests", ""),
            phase["rc"]))
    lines.append("")
    lines.append("## Sstate timing (ms)")
    lines.append("")
    lines.append("| Phase | check total | hash | lock | verify | prepare | restore | relocate | capture | filelist |")
    lines.append("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for phase in report["phases"]:
        t = phase.get("timing") or {}
        lines.append("| {} | {} | {} | {} | {} | {} | {} | {} | {} | {} |".format(
            phase["phase"], t.get("check_total_ms", ""),
            t.get("check_hash_ms", ""), t.get("check_lock_ms", ""),
            t.get("check_verify_ms", ""), t.get("check_prepare_ms", ""),
            t.get("check_restore_ms", ""), t.get("check_relocate_ms", ""),
            t.get("capture_total_ms", ""), t.get("filelist_ms", "")))
    lines.append("")
    if report.get("comparison"):
        lines.append("## Comparison with baseline")
        lines.append("")
        lines.append("| Phase | Previous (s) | Current (s) | Delta (s) | Delta (%) | Hits delta | Misses delta |")
        lines.append("|---|---:|---:|---:|---:|---:|---:|")
        for item in report["comparison"]:
            delta_pct = "" if item.get("delta_pct") is None \
                else "{:.1f}".format(item["delta_pct"])
            lines.append("| {} | {} | {} | {} | {} | {} | {} |".format(
                item["phase"], fmt_sec(item["previous_sec"]),
                fmt_sec(item["current_sec"]), fmt_sec(item["delta_sec"]),
                delta_pct, item["hits_delta"], item["misses_delta"]))
        lines.append("")
    with open(path, "w") as handle:
        handle.write("\n".join(lines) + "\n")


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--results-dir", required=True)
    parser.add_argument("--phases-tsv", required=True)
    parser.add_argument("--metadata-tsv", required=True)
    parser.add_argument("--compare", default="")
    args = parser.parse_args(argv)

    metadata = read_metadata(args.metadata_tsv)
    phase_rows = read_tsv(args.phases_tsv)
    report = build_report(args.results_dir, metadata, phase_rows, args.compare)

    os.makedirs(args.results_dir, exist_ok=True)
    with open(os.path.join(args.results_dir, "results.json"), "w") as handle:
        json.dump(report, handle, indent=2, sort_keys=False)
        handle.write("\n")
    write_tsv(os.path.join(args.results_dir, "results.tsv"), report)
    write_markdown(os.path.join(args.results_dir, "summary.md"), report)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
