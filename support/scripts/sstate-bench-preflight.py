#!/usr/bin/env python3
# Preflight analysis for sstate benchmark variants.
#
# Materializes each selected Buildroot defconfig in a scratch output
# directory (without building packages), extracts its package graph via
# `make show-info`, and predicts cache sharing between variants using the
# same targeted Buildroot configuration rules as compute-hash.sh.
#
# Uses only the Python standard library.

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys


CONFIG_KEY_PREFIXES = [
    "BR2_ARCH=",
    "BR2_ENDIAN=",
    "BR2_BINFMT_",
    "BR2_GCC_",
    "BR2_BINUTILS_",
    "BR2_EXTRA_GCC_CONFIG_OPTIONS=",
    "BR2_EXTRA_BINUTILS_CONFIG_OPTIONS=",
    "BR2_TOOLCHAIN_BUILDROOT_",
    "BR2_TOOLCHAIN_EXTERNAL_",
    "BR2_TOOLCHAIN_USES_",
    "BR2_TOOLCHAIN_HEADERS_",
    "BR2_KERNEL_HEADERS_",
    "BR2_OPTIMIZE_",
    "BR2_PIC_PIE",
    "BR2_SSP_",
    "BR2_FORTIFY_",
    "BR2_RELRO_",
    "BR2_SHARED_LIBS",
    "BR2_SHARED_STATIC_LIBS",
    "BR2_STATIC_LIBS",
    "BR2_ENABLE_DEBUG",
    "BR2_DEBUG_",
    "BR2_STRIP_",
    "BR2_INIT_",
    "BR2_REPRODUCIBLE",
    "BR2_PER_PACKAGE_DIRECTORIES",
    "BR2_TARGET_OPTIMIZATION=",
    "BR2_EXTERNAL_",
]
EXTERNAL_PATH_RE = re.compile(r'^BR2_EXTERNAL_[A-Za-z0-9_]+_(PATH|DESC)=')


def die(message):
    sys.stderr.write("ERROR: {}\n".format(message))
    sys.exit(1)


def abspath(path):
    return os.path.abspath(path)


def is_tmp_path(path):
    norm = os.path.normpath(path)
    return (norm == "/tmp" or norm.startswith("/tmp/") or
            norm == "/dev/shm" or norm.startswith("/dev/shm/"))


def resolve_defconfig(topdir, defconfig):
    if os.path.isabs(defconfig):
        path = defconfig
    else:
        path = os.path.join(topdir, defconfig)
        if not os.path.isfile(path):
            path = os.path.join(topdir, "configs", defconfig)
    if not os.path.isfile(path):
        die("defconfig not found: {}".format(defconfig))
    return abspath(path)


def run_command(cmd, env, log_path):
    with open(log_path, "w") as log:
        proc = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT,
                                env=env)
        rc = proc.wait()
    if rc != 0:
        tail = ""
        try:
            with open(log_path, "r") as log:
                lines = log.readlines()
            tail = "".join(lines[-40:])
        except OSError:
            pass
        sys.stderr.write("Command failed (rc={}): {}\n{}\n".format(
            rc, " ".join(cmd), tail))
        sys.exit(1)


def read_assignments(path):
    lines = []
    with open(path, "r") as handle:
        for raw in handle:
            line = raw.rstrip("\n")
            if not line or line.startswith("#") or "=" not in line:
                continue
            lines.append(line)
    return lines


def matches_global(line):
    return any(line.startswith(prefix) for prefix in CONFIG_KEY_PREFIXES)


def package_token(pkg):
    raw = pkg[5:] if pkg.startswith("host-") else pkg
    return re.sub(r'[^A-Z0-9]', '_', raw.upper())


def package_config_lines(pkg, assignment_lines):
    token = package_token(pkg)
    global_lines = set()
    pkg_lines = set()
    pkg_re = re.compile(
        r'^(BR2_[A-Z0-9_]*_{token}(_|=)|BR2_{token}(_|=))'.format(
            token=re.escape(token)))
    for line in assignment_lines:
        if EXTERNAL_PATH_RE.match(line):
            continue
        in_global = matches_global(line)
        if in_global:
            global_lines.add(line)
        if pkg_re.match(line):
            pkg_lines.add(line)
    return sorted(global_lines), sorted(pkg_lines - global_lines)


def sha256_json(value):
    payload = json.dumps(value, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def summarize_value(value, limit=70):
    text = str(value)
    if len(text) > limit:
        return text[:limit - 3] + "..."
    return text


def config_diff(a_lines, b_lines):
    a = {}
    b = {}
    for line in a_lines:
        key, value = line.split("=", 1)
        a[key] = value
    for line in b_lines:
        key, value = line.split("=", 1)
        b[key] = value
    keys = sorted(set(a) | set(b))
    diffs = []
    for key in keys:
        if a.get(key) != b.get(key):
            diffs.append({
                "key": key,
                "a": a.get(key),
                "b": b.get(key),
            })
    return diffs


def build_variant(topdir, work_dir, name, defconfig, env):
    out = os.path.join(work_dir, "out-" + name)
    logs = os.path.join(work_dir, "logs")
    os.makedirs(logs, exist_ok=True)
    if os.path.isdir(out):
        shutil.rmtree(out)
    os.makedirs(out, exist_ok=True)
    defconfig_log = os.path.join(logs, name + ".defconfig.log")
    show_info_log = os.path.join(logs, name + ".show-info.log")
    config_path = os.path.join(out, ".config")
    show_info_path = os.path.join(work_dir, name + ".show-info.json")

    run_command(["make", "-s", "-C", topdir, "O=" + out,
                 "BR2_DEFCONFIG=" + defconfig, "defconfig"],
                env, defconfig_log)
    if not os.path.isfile(config_path):
        die("defconfig did not produce {}".format(config_path))

    assignment_lines = read_assignments(config_path)
    global_lines = []
    for line in assignment_lines:
        if EXTERNAL_PATH_RE.match(line):
            continue
        if matches_global(line):
            global_lines.append(line)
    global_lines = sorted(set(global_lines))

    with open(show_info_log, "w") as log:
        proc = subprocess.Popen(
            ["make", "-s", "-C", topdir, "O=" + out, "show-info"],
            stdout=subprocess.PIPE, stderr=log, env=env)
        stdout, _ = proc.communicate()
        rc = proc.returncode
    if rc != 0:
        try:
            with open(show_info_log, "r") as log:
                tail = log.read()[-4000:]
        except OSError:
            tail = ""
        sys.stderr.write("show-info failed for {} (rc={}):\n{}\n".format(
            name, rc, tail))
        sys.exit(1)
    try:
        show_info = json.loads(stdout.decode("utf-8"))
    except ValueError as exc:
        die("invalid show-info JSON for {}: {}".format(name, exc))
    with open(show_info_path, "w") as handle:
        json.dump(show_info, handle, indent=2, sort_keys=True)
        handle.write("\n")

    packages = {}
    for pkg, info in sorted(show_info.items()):
        if not isinstance(info, dict):
            continue
        global_for_pkg, specific_for_pkg = package_config_lines(
            pkg, assignment_lines)
        # global_for_pkg is the same for every package; keep the global
        # fingerprint at variant level and package-specific lines here.
        downloads = info.get("downloads")
        patches = info.get("patches")
        own_payload = {
            "package": pkg,
            "config": specific_for_pkg,
            "version": info.get("version"),
            "downloads": downloads,
            "patches": patches,
        }
        packages[pkg] = {
            "type": info.get("type"),
            "version": info.get("version"),
            "downloads": downloads,
            "patches": patches,
            "dependencies": sorted(info.get("dependencies") or []),
            "config": specific_for_pkg,
            "own_sig": sha256_json(own_payload),
        }

    return {
        "name": name,
        "defconfig": defconfig,
        "output_dir": out,
        "global_config": global_lines,
        "global_fingerprint": sha256_json(global_lines),
        "packages": packages,
    }


def compute_full_signatures(variant):
    packages = variant["packages"]
    memo = {}
    visiting = set()

    def full_sig(pkg):
        if pkg in memo:
            return memo[pkg]
        if pkg in visiting:
            return "cycle:" + pkg
        visiting.add(pkg)
        info = packages.get(pkg)
        if info is None:
            sig = "external:" + pkg
        else:
            deps = []
            for dep in info["dependencies"]:
                deps.append([dep, full_sig(dep)])
            payload = {
                "own_sig": info["own_sig"],
                "global": variant["global_fingerprint"],
                "deps": sorted(deps),
            }
            sig = sha256_json(payload)
        visiting.discard(pkg)
        memo[pkg] = sig
        return sig

    for pkg in packages:
        full_sig(pkg)
        variant["packages"][pkg]["full_sig"] = memo[pkg]
    variant["full_sig_memo"] = memo


def diff_keys(a_lines, b_lines):
    a = {}
    b = {}
    for line in a_lines:
        key, value = line.split("=", 1)
        a[key] = value
    for line in b_lines:
        key, value = line.split("=", 1)
        b[key] = value
    changed = []
    for key in sorted(set(a) | set(b)):
        if a.get(key) != b.get(key):
            changed.append(key)
    return changed


def classify_miss(target, source, pkg):
    target_info = target["packages"][pkg]
    source_info = source["packages"].get(pkg)
    if source_info is None:
        return "new-package", []
    reasons = []
    details = []
    if target["global_fingerprint"] != source["global_fingerprint"]:
        reasons.append("global-config")
        details.extend(diff_keys(target["global_config"],
                                 source["global_config"]))
    if target_info["config"] != source_info["config"]:
        reasons.append("package-config")
        details.extend(diff_keys(target_info["config"],
                                 source_info["config"]))
    if (target_info["version"] != source_info["version"] or
            target_info["downloads"] != source_info["downloads"] or
            target_info["patches"] != source_info["patches"]):
        reasons.append("source-version")
    if target_info["dependencies"] != source_info["dependencies"]:
        reasons.append("dependency")
    elif (target_info["own_sig"] == source_info["own_sig"] and
          target_info["full_sig"] != source_info["full_sig"]):
        reasons.append("dependency")
    if not reasons:
        reasons.append("other")
    return "+".join(reasons), sorted(set(details))


def predict_variants(variants):
    predictions = []
    accumulated_sigs = {}
    for idx, variant in enumerate(variants):
        previous_names = [v["name"] for v in variants[:idx]]
        misses = []
        hits = 0
        new_packages = 0
        for pkg, info in sorted(variant["packages"].items()):
            prior = accumulated_sigs.get(pkg)
            if prior and info["full_sig"] in prior["sigs"]:
                hits += 1
                continue
            if not prior:
                new_packages += 1
                misses.append({
                    "package": pkg,
                    "reason": "new-package" if idx == 0 else "new-package",
                    "details": [],
                })
                continue
            # Classify against the most relevant previous variant that
            # contained this package.
            source = None
            for prev in reversed(variants[:idx]):
                if pkg in prev["packages"]:
                    source = prev
                    break
            if source is None:
                new_packages += 1
                misses.append({
                    "package": pkg,
                    "reason": "new-package",
                    "details": [],
                })
            else:
                reason, details = classify_miss(variant, source, pkg)
                misses.append({
                    "package": pkg,
                    "reason": reason,
                    "details": details,
                })
        total = len(variant["packages"])
        predicted_misses = total - hits
        hit_pct = (hits * 100.0 / total) if total else 0.0
        predictions.append({
            "variant": variant["name"],
            "previous_variants": previous_names,
            "packages": total,
            "predicted_hits": hits,
            "predicted_misses": predicted_misses,
            "new_packages": new_packages,
            "predicted_hit_pct": round(hit_pct, 2),
            "misses": misses,
        })
        for pkg, info in variant["packages"].items():
            entry = accumulated_sigs.setdefault(pkg, {"sigs": set(),
                                                      "variants": []})
            entry["sigs"].add(info["full_sig"])
            entry["variants"].append(variant["name"])
    return predictions


def pairwise_predictions(variants):
    result = []
    for source in variants:
        for target in variants:
            if source["name"] == target["name"]:
                continue
            common = sorted(set(source["packages"]) & set(target["packages"]))
            hits = 0
            misses = 0
            for pkg in common:
                if (source["packages"][pkg]["full_sig"] ==
                        target["packages"][pkg]["full_sig"]):
                    hits += 1
                else:
                    misses += 1
            target_total = len(target["packages"])
            result.append({
                "source": source["name"],
                "target": target["name"],
                "common_packages": len(common),
                "shared_packages": hits,
                "target_misses": misses,
                "new_packages": target_total - len(common),
                "hit_pct": round((hits * 100.0 / target_total)
                                 if target_total else 0.0, 2),
            })
    return result


def write_text(report, out):
    variants = report["variants"]
    out.write("sstate benchmark preflight\n")
    out.write("variants: {}\n".format(len(variants)))
    out.write("\n== Variant summary\n")
    out.write("name\tpackages\tglobal-fingerprint\tdefconfig\n")
    for v in variants:
        out.write("{}\t{}\t{}\t{}\n".format(
            v["name"], len(v["packages"]),
            v["global_fingerprint"][:12], v["defconfig"]))
    for v in variants:
        if v["name"] == variants[0]["name"]:
            continue
        diffs = config_diff(variants[0]["global_config"],
                            v["global_config"])
        out.write("\n== Global config differences: {} vs {}\n".format(
            variants[0]["name"], v["name"]))
        if not diffs:
            out.write("(none)\n")
        else:
            for item in diffs:
                out.write("  {}: {} -> {}\n".format(
                    item["key"], summarize_value(item["a"]),
                    summarize_value(item["b"])))
    out.write("\n== Ordered predicted sharing\n")
    for pred in report["predictions"]:
        out.write("{}: packages={} predicted_hits={} ({:.2f}%) "
                  "predicted_misses={} new_packages={}\n".format(
                      pred["variant"], pred["packages"],
                      pred["predicted_hits"], pred["predicted_hit_pct"],
                      pred["predicted_misses"], pred["new_packages"]))
        for miss in pred["misses"]:
            detail = ""
            if miss["details"]:
                detail = " [" + ", ".join(miss["details"][:6]) + "]"
            out.write("  miss {}: {}{}\n".format(
                miss["package"], miss["reason"], detail))
    out.write("\n== Pairwise predicted sharing\n")
    out.write("source\ttarget\tcommon\tshared\ttarget_misses\tnew\thit_pct\n")
    for item in report["pairwise"]:
        out.write("{}\t{}\t{}\t{}\t{}\t{}\t{:.2f}\n".format(
            item["source"], item["target"], item["common_packages"],
            item["shared_packages"], item["target_misses"],
            item["new_packages"], item["hit_pct"]))


def write_tsv(report, out):
    out.write("record\tname=variant/source\ttarget\tpackages\tpredicted_hits\t"
              "predicted_misses\tnew_packages\thit_pct\treason\n")
    for pred in report["predictions"]:
        out.write("prediction\t{}\t-\t{}\t{}\t{}\t{}\t{:.2f}\t-\n".format(
            pred["variant"], pred["packages"], pred["predicted_hits"],
            pred["predicted_misses"], pred["new_packages"],
            pred["predicted_hit_pct"]))
        for miss in pred["misses"]:
            out.write("miss\t{}\t{}\t\t\t\t\t\t{}\n".format(
                miss["package"], pred["variant"], miss["reason"]))
    for item in report["pairwise"]:
        out.write("pair\t{}\t{}\t{}\t{}\t{}\t{}\t{:.2f}\t-\n".format(
            item["source"], item["target"], item["common_packages"],
            item["shared_packages"], item["target_misses"],
            item["new_packages"], item["hit_pct"]))


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--variant", action="append", required=True,
                        help="NAME=DEFCONFIG (repeatable)")
    parser.add_argument("--work-dir", default=os.path.join(
        os.getcwd(), "sstate-preflight-work"))
    parser.add_argument("--format", choices=["text", "json", "tsv"],
                        default="text")
    parser.add_argument("--output", default="")
    parser.add_argument("--allow-tmp", action="store_true")
    args = parser.parse_args(argv)

    topdir = os.path.abspath(os.path.join(os.path.dirname(__file__),
                                          "..", ".."))
    work_dir = abspath(args.work_dir)
    if not args.allow_tmp and is_tmp_path(work_dir):
        die("refusing tmpfs work dir {}; pass --allow-tmp to override".format(
            work_dir))
    if os.path.exists(work_dir) and not os.path.isdir(work_dir):
        die("work dir is not a directory: {}".format(work_dir))
    os.makedirs(work_dir, exist_ok=True)
    tmpdir = os.path.join(work_dir, "tmp")
    os.makedirs(tmpdir, exist_ok=True)
    env = os.environ.copy()
    env["TMPDIR"] = tmpdir
    env["TMP"] = tmpdir
    env["TEMP"] = tmpdir

    variants = []
    seen = set()
    for spec in args.variant:
        if "=" not in spec:
            die("invalid --variant '{}' (expected NAME=DEFCONFIG)".format(spec))
        name, defconfig = spec.split("=", 1)
        if not re.match(r'^[A-Za-z0-9_.-]+$', name):
            die("invalid variant name: {}".format(name))
        if name in seen:
            die("duplicate variant name: {}".format(name))
        seen.add(name)
        defconfig_path = resolve_defconfig(topdir, defconfig)
        variant = build_variant(topdir, work_dir, name, defconfig_path, env)
        compute_full_signatures(variant)
        variants.append(variant)

    predictions = predict_variants(variants)
    pairwise = pairwise_predictions(variants)
    report = {
        "schema": "sstate-bench-preflight-v1",
        "variants": [
            {
                "name": v["name"],
                "defconfig": v["defconfig"],
                "output_dir": v["output_dir"],
                "global_fingerprint": v["global_fingerprint"],
                "global_config": v["global_config"],
                "packages": {
                    pkg: {
                        "type": info["type"],
                        "version": info["version"],
                        "dependencies": info["dependencies"],
                        "config": info["config"],
                        "own_sig": info["own_sig"],
                        "full_sig": info["full_sig"],
                    }
                    for pkg, info in sorted(v["packages"].items())
                },
            }
            for v in variants
        ],
        "predictions": predictions,
        "pairwise": pairwise,
    }

    output = sys.stdout
    handle = None
    if args.output:
        handle = open(args.output, "w")
        output = handle
    try:
        if args.format == "json":
            json.dump(report, output, indent=2, sort_keys=False)
            output.write("\n")
        elif args.format == "tsv":
            write_tsv(report, output)
        else:
            write_text(report, output)
    finally:
        if handle is not None:
            handle.close()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
