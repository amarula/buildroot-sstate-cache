#!/usr/bin/env python3
# Relocate restored sstate artifacts from their original build directory to
# the current one. Python 3 standard library implementation used by
# sstate-relocate.sh when python3 is available.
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

import io
import mmap
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile


def error(message):
    sys.stderr.write(message + "\n")


def usage():
    error("Usage: sstate-relocate.sh --manifest <file> "
          "--new-base-dir <dir> --new-host-dir <dir> "
          "--new-staging-dir <dir> --new-target-dir <dir> "
          "--new-binaries-dir <dir> [--patchelf <file>]")


def read_origin(manifest, key):
    prefix = key + " "
    with io.open(manifest, "r", encoding="utf-8",
                 errors="surrogateescape") as handle:
        for line in handle:
            if line.startswith(prefix):
                return line[len(prefix):].rstrip("\n")
    return ""


def make_replacer(mappings):
    # Mappings are ordered longest-old-first by the caller. Python's
    # regex alternation is leftmost-first, and matches are substituted
    # against the original data so replacement paths are never rescanned.
    old_new = dict(mappings)
    pattern = re.compile(b"|".join(re.escape(old) for old, _ in mappings))
    return lambda data: pattern.sub(lambda match: old_new[match.group(0)], data)


def run_command(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL):
    proc = subprocess.Popen(args, stdout=stdout, stderr=stderr)
    out, _ = proc.communicate()
    return proc.returncode, out


def is_elf(path):
    try:
        with open(path, "rb") as handle:
            return handle.read(4) == b"\x7fELF"
    except OSError:
        return False


def file_contains_old_path(path, old_paths):
    try:
        size = os.path.getsize(path)
        if size == 0:
            return False
        with open(path, "rb") as handle:
            try:
                mapped = mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ)
            except (OSError, ValueError):
                data = handle.read()
                return any(old in data for old in old_paths)
            try:
                for old in old_paths:
                    if mapped.find(old) != -1:
                        return True
                return False
            finally:
                mapped.close()
    except OSError:
        return False


def process_text_file(path, old_paths, replace_bytes):
    try:
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError:
        return 0

    # Match grep -I behaviour for non-ELF binary files.
    if b"\0" in data:
        return 0
    if not any(old in data for old in old_paths):
        return 0

    new_data = replace_bytes(data)
    if new_data == data:
        return 0

    try:
        file_stat = os.stat(path)
        dirname = os.path.dirname(path) or "."
        fd, tmp_path = tempfile.mkstemp(prefix=".sstate-relocate.",
                                        dir=dirname)
        try:
            with os.fdopen(fd, "wb") as tmp:
                tmp.write(new_data)
            os.chmod(tmp_path, stat.S_IMODE(file_stat.st_mode))
            if hasattr(os, "geteuid") and os.geteuid() == 0:
                try:
                    os.chown(tmp_path, file_stat.st_uid, file_stat.st_gid)
                except OSError:
                    pass
            os.replace(tmp_path, path)
        except Exception:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            raise
    except OSError as exc:
        error("ERROR: sstate-relocate: failed to rewrite %s: %s" %
              (path, exc))
        return 1
    return 0


def process_symlink(path, replace_bytes):
    try:
        target = os.readlink(os.fsencode(path))
    except OSError:
        return 1
    if not target.startswith(b"/"):
        return 0
    new_target = replace_bytes(target)
    if new_target == target:
        return 0
    try:
        os.unlink(os.fsencode(path))
        os.symlink(new_target, os.fsencode(path))
    except OSError as exc:
        error("ERROR: sstate-relocate: failed to rewrite symlink %s: %s" %
              (path, exc))
        return 1
    return 0


def process_elf_file(path, phase, new_dirs, patchelf, old_paths,
                     replace_bytes):
    if phase not in ("host", "staging", "target"):
        return 0
    if not file_contains_old_path(path, old_paths):
        return 0

    patchelf_bin = patchelf
    tmp_patchelf = ""
    if patchelf:
        try:
            same_file = os.path.samefile(path, patchelf)
        except OSError:
            same_file = False
        if same_file:
            try:
                fd, tmp_patchelf = tempfile.mkstemp(prefix="sstate-patchelf.")
                os.close(fd)
                shutil.copyfile(patchelf, tmp_patchelf)
                os.chmod(tmp_patchelf,
                         stat.S_IMODE(os.stat(patchelf).st_mode) | stat.S_IXUSR)
                patchelf_bin = tmp_patchelf
            except OSError as exc:
                if tmp_patchelf:
                    try:
                        os.unlink(tmp_patchelf)
                    except OSError:
                        pass
                error("ERROR: sstate-relocate: failed to copy patchelf: %s" %
                      exc)
                return 1

    rc = 0
    try:
        if not os.access(patchelf_bin, os.X_OK):
            error("ERROR: sstate-relocate: patchelf not executable: %s" %
                  patchelf_bin)
            return 1
        patchelf_arg = os.fsencode(patchelf_bin)
        path_arg = os.fsencode(path)
        status, output = run_command(
            [patchelf_arg, b"--print-rpath", path_arg])
        if status == 0:
            rpath = output.rstrip(b"\n")
            if rpath:
                new_rpath = replace_bytes(rpath)
                if new_rpath != rpath:
                    try:
                        file_stat = os.stat(path)
                        mode = stat.S_IMODE(file_stat.st_mode)
                        os.chmod(path, mode | stat.S_IWUSR)
                    except OSError:
                        mode = None
                    try:
                        status, _ = run_command(
                            [patchelf_arg, b"--set-rpath", new_rpath,
                             path_arg], stdout=None, stderr=None)
                        if status == 0:
                            if phase == "host":
                                status, _ = run_command(
                                    [patchelf_arg, b"--make-rpath-relative",
                                     os.fsencode(new_dirs["host"]),
                                     b"--relative-to-file", path_arg],
                                    stdout=None, stderr=None)
                            elif phase == "staging":
                                status, _ = run_command(
                                    [patchelf_arg, b"--make-rpath-relative",
                                     os.fsencode(new_dirs["staging"]),
                                     b"--no-standard-lib-dirs", path_arg],
                                    stdout=None, stderr=None)
                            elif phase == "target":
                                status, _ = run_command(
                                    [patchelf_arg, b"--make-rpath-relative",
                                     os.fsencode(new_dirs["target"]),
                                     b"--no-standard-lib-dirs", path_arg],
                                    stdout=None, stderr=None)
                        if status != 0:
                            rc = 1
                    finally:
                        if mode is not None:
                            try:
                                os.chmod(path, mode)
                            except OSError:
                                pass
    finally:
        if tmp_patchelf:
            try:
                os.unlink(tmp_patchelf)
            except OSError:
                pass
    return rc


def process_file(path, phase, new_dirs, patchelf, old_paths, replace_bytes):
    try:
        file_stat = os.lstat(path)
    except OSError:
        return 0
    if stat.S_ISLNK(file_stat.st_mode):
        return process_symlink(path, replace_bytes)
    if not stat.S_ISREG(file_stat.st_mode):
        return 0
    if is_elf(path):
        return process_elf_file(path, phase, new_dirs, patchelf, old_paths,
                                replace_bytes)
    return process_text_file(path, old_paths, replace_bytes)


def main(argv):
    manifest = ""
    new_dirs = {
        "base": "",
        "host": "",
        "staging": "",
        "target": "",
        "binaries": "",
    }
    patchelf = ""

    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("--manifest", "--new-base-dir", "--new-host-dir",
                   "--new-staging-dir", "--new-target-dir",
                   "--new-binaries-dir", "--patchelf"):
            if i + 1 >= len(argv):
                error("ERROR: sstate-relocate: missing required argument")
                return 1
            value = argv[i + 1]
            if arg == "--manifest":
                manifest = value
            elif arg == "--new-base-dir":
                new_dirs["base"] = value
            elif arg == "--new-host-dir":
                new_dirs["host"] = value
            elif arg == "--new-staging-dir":
                new_dirs["staging"] = value
            elif arg == "--new-target-dir":
                new_dirs["target"] = value
            elif arg == "--new-binaries-dir":
                new_dirs["binaries"] = value
            elif arg == "--patchelf":
                patchelf = value
            i += 2
        elif arg in ("-h", "--help"):
            usage()
            return 0
        else:
            error("ERROR: unknown sstate-relocate argument: %s" % arg)
            return 1

    if not manifest or not all(new_dirs.values()):
        error("ERROR: sstate-relocate: missing required argument")
        return 1
    if not os.path.isfile(manifest):
        error("ERROR: sstate-relocate: manifest not found: %s" % manifest)
        return 1

    if not patchelf:
        patchelf = os.path.join(new_dirs["host"], "bin", "patchelf")

    old_dirs = {
        "base": read_origin(manifest, "origin-base-dir"),
        "host": read_origin(manifest, "origin-host-dir"),
        "staging": read_origin(manifest, "origin-staging-dir"),
        "target": read_origin(manifest, "origin-target-dir"),
        "binaries": read_origin(manifest, "origin-binaries-dir"),
    }
    if not all(old_dirs.values()):
        error("ERROR: sstate-relocate: manifest lacks origin paths: %s" %
              manifest)
        return 1

    if all(old_dirs[key] == new_dirs[key] for key in old_dirs):
        return 0

    mappings = []
    for key in ("staging", "host", "target", "binaries", "base"):
        old = old_dirs[key]
        new = new_dirs[key]
        if old and new and old != new:
            mappings.append((os.fsencode(old), os.fsencode(new)))
    if not mappings:
        return 0
    mappings.sort(key=lambda item: len(item[0]), reverse=True)
    old_paths = [old for old, _ in mappings]
    replace_bytes = make_replacer(mappings)

    cache_dir = os.path.abspath(os.path.dirname(manifest))
    phase_dirs = {
        "host": new_dirs["host"],
        "staging": new_dirs["staging"],
        "target": new_dirs["target"],
        "images": new_dirs["binaries"],
    }

    try:
        manifest_handle = io.open(manifest, "r", encoding="utf-8",
                                  errors="surrogateescape")
    except OSError as exc:
        error("ERROR: sstate-relocate: cannot read manifest %s: %s" %
              (manifest, exc))
        return 1

    with manifest_handle:
        for line in manifest_handle:
            if not line.startswith("phase "):
                continue
            parts = line.rstrip("\n").split()
            if len(parts) < 5:
                continue
            phase = parts[1]
            filename = parts[4]
            if phase not in phase_dirs:
                continue
            tarball = os.path.join(cache_dir, filename)
            if not os.path.isfile(tarball):
                error("ERROR: sstate-relocate: missing artifact: %s" %
                      tarball)
                return 1
            try:
                archive = tarfile.open(tarball, "r:gz")
            except (OSError, EOFError, tarfile.TarError):
                error("ERROR: sstate-relocate: cannot list artifact: %s" %
                      tarball)
                return 1
            try:
                for member in archive:
                    name = member.name
                    if not name:
                        continue
                    rel = name[2:] if name.startswith("./") else name
                    if not rel or rel.startswith("/") or ".." in rel:
                        continue
                    path = os.path.join(phase_dirs[phase], rel)
                    rc = process_file(path, phase, new_dirs, patchelf,
                                      old_paths, replace_bytes)
                    if rc:
                        return rc
            except (OSError, EOFError, tarfile.TarError):
                error("ERROR: sstate-relocate: cannot list artifact: %s" %
                      tarball)
                return 1
            finally:
                archive.close()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, IOError) as exc:
        error("ERROR: sstate-relocate: %s" % exc)
        sys.exit(1)
