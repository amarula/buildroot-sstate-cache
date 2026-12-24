#!/usr/bin/env bash
# Print a canonical fingerprint of the host build environment.
#
# Host packages are compiled for and run on the build machine. Their
# artifacts must not be restored across incompatible host environments
# (for example, a Docker container and the host system). This fingerprint
# is hashed into host-package signatures by compute-hash.sh.

set -uo pipefail

tool_first_line() {
    local tool="$1"
    shift
    local out=""
    if [ -z "$tool" ]; then
        printf 'unknown'
        return
    fi
    # shellcheck disable=SC2086
    out=$(LC_ALL=C $tool "$@" 2>/dev/null | sed -n '1p' | tr -d '\r')
    printf '%s' "${out:-unknown}"
}

host_arch="${HOSTARCH:-$(uname -m 2>/dev/null || true)}"
host_system="$(uname -s 2>/dev/null || true)"
os_id=unknown
os_version=unknown
if [ -r /etc/os-release ]; then
    os_id="$(sed -n 's/^ID=//p' /etc/os-release | sed -n '1p' | tr -d '"' || true)"
    os_version="$(sed -n 's/^VERSION_ID=//p' /etc/os-release | sed -n '1p' | tr -d '"' || true)"
    [ -n "$os_id" ] || os_id=unknown
    [ -n "$os_version" ] || os_version=unknown
fi

libc=""
if command -v getconf >/dev/null 2>&1; then
    libc="$(getconf GNU_LIBC_VERSION 2>/dev/null | sed -n '1p' | tr -d '\r' || true)"
fi
if [ -z "$libc" ] && command -v ldd >/dev/null 2>&1; then
    libc="$(ldd --version 2>/dev/null | sed -n '1p' | tr -d '\r' || true)"
fi
[ -n "$libc" ] || libc=unknown

hostcc="${HOSTCC_NOCCACHE:-${HOSTCC:-gcc}}"
hostcxx="${HOSTCXX_NOCCACHE:-${HOSTCXX:-g++}}"
hostld="${HOSTLD:-ld}"

printf 'host-arch %s\n' "${host_arch:-unknown}"
printf 'host-system %s\n' "${host_system:-unknown}"
printf 'os-id %s\n' "$os_id"
printf 'os-version %s\n' "$os_version"
printf 'libc %s\n' "$libc"
printf 'hostcc-version %s\n' "$(tool_first_line "$hostcc" --version)"
printf 'hostcc-target %s\n' "$(tool_first_line "$hostcc" -dumpmachine)"
printf 'hostcxx-version %s\n' "$(tool_first_line "$hostcxx" --version)"
printf 'hostld-version %s\n' "$(tool_first_line "$hostld" --version)"
