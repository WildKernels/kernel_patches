#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
#
# wild-boot-tweaks: write the Wild governor / I/O scheduler choices from
# init.rc, once, after boot has settled. Idempotent: safe to re-run, and
# the schedutil and adios halves may be applied separately.
#
#   apply.sh <KernelSU|KernelSU-Next root, or ksud_integration.c> <mode>...
#
# Each mode is added separately: the Wild workflow calls this once with
# "schedutil" from the Optimisation step and once with "adios" from the
# ADIOS step, at different points in the build. Passing both modes (as
# separate arguments, or comma-separated in one) also works and is just
# convenience for manual use.
#
# What it does
# ------------
# KernelSU/KSUN append KERNEL_SU_RC (kernel/runtime/ksud_integration.c)
# to init.rc through a read() proxy, so init parses this block as its
# own. Each mode adds one service and starts it at boot_completed,
# mirroring the usbadb-gate KERNEL_SU_RC service (seclabel
# u:r:ksu:s0, user root, oneshot + disabled):
#
#     service qti_perf_tune /system/bin/sh -c "<script>"
#         seclabel u:r:ksu:s0
#         user root
#         oneshot
#         disabled
#         stdio_to_kmsg
#
#     on property:sys.boot_completed=1
#         start qti_perf_tune
#
# The script waits for sys.boot_completed=1, then writes its choice
# to every matching sysfs file, re-asserting at +15/+30/+60/+120s:
#
#     for f in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor; do
#         [ -w $$f ] && echo schedutil > $$f
#     done
#
# (Adios: /sys/block/sd*/queue/scheduler and
# /sys/block/mmcblk*/queue/scheduler, same shape.)
#
# Why the delay: a plain "write" at boot_completed was not enough.
# On-device (OP16, build @d3811b6) the one-shot writes lost to a
# post-boot_completed writer - governor stayed "uag", scheduler
# stayed "[bfq]" - while manual writes minutes later stuck, so the
# overwriter is a boot-time one-shot, not a continuous enforcer.
# Both QTI boot scripts (init.qti.kernel.sh,
# init.kernel.post_boot.sh) were cleared; the writer's identity no
# longer matters if we write after it. A single +15s write was past
# every writer on OP11/OP16 but NOT on OP13 (SM8750): there the
# service ran (init.svc.qti_perf_tune=stopped), schedutil is
# available, no SELinux denial, and a manual write minutes after
# boot sticks - i.e. that tree's writer fires after +15s. Hence
# re-asserts at +15/+30/+60/+120s: still bounded (changes after
# ~2 min are not fought), but past late boot-time writers.
#
# Script encoding: init expands $... in rc lines, so shell dollars
# are written $$ above; the script contains no double quote and no
# backslash, which init's tokenizer and the C literal would need
# escaped twice (same rule as usbadb-gate's reader).
#
# Tradeoff vs the old write-once action: the service name and script
# are strings in the kernel image, i.e. detectable. Accepted:
# correctness on device wins, and the mechanism matches the
# usbadb-gate service already shipped the same way. The service
# names are stock-style qti_* strings (see SERVICES) chosen to not
# collide with vendor service definitions. No setprop marker is
# set (usbadb-gate sets one; nothing here needs it).
#
# Policies/devices are matched by glob with a -w guard, so policies
# or block devices that do not exist on a given SoC are skipped
# silently by the shell - no init "Unable to write" noise.
#
# Semantics vs the old kernel patch: cpufreq_force_schedutil redirected
# EVERY governor store to schedutil forever (except performance/
# powersave). This writes schedutil at +15/+30/+60/+120s after
# boot_completed (bounded re-assert window, see above),
# undoing vendor boot-time governor picks (uag/walt/...). Governor
# changes made after that - PowerHAL power modes, apps, the user -
# are no longer fought.
#
# Exit codes: 0 ok (already-applied counts as ok), 1 usage error,
#             2 KSU tree / target file not found, 3 rc anchor not found.

set -u

KSU_ARG=${1:-}
[ -n "$KSU_ARG" ] && [ "$#" -ge 2 ] || {
    echo "usage: $0 <KernelSU|KernelSU-Next root or ksud_integration.c> <schedutil|adios> [schedutil|adios ...]" >&2
    exit 1
}
shift  # remaining args are the mode(s): "schedutil" / "adios", one per call

command -v python3 >/dev/null 2>&1 || {
    echo "apply.sh: python3 not found" >&2
    exit 1
}

# Locate ksud_integration.c. An explicit file path is a promise: if it is
# wrong, say so instead of guessing (same contract as usbadb-gate apply.sh).
TARGET=
case $KSU_ARG in
    */ksud_integration.c)
        [ -f "$KSU_ARG" ] && TARGET=$KSU_ARG
        ;;
    *)
        for c in "$KSU_ARG/kernel/runtime/ksud_integration.c" \
                 "$KSU_ARG/runtime/ksud_integration.c" \
                 "$KSU_ARG/kernel/ksud_integration.c"; do
            [ -f "$c" ] && { TARGET=$c; break; }
        done
        ;;
esac
[ -n "$TARGET" ] || {
    echo "apply.sh: no ksud_integration.c under $KSU_ARG" >&2
    exit 2
}

python3 - "$TARGET" "$@" <<'PYEOF'
import re
import sys

path = sys.argv[1]
mode_arg = ",".join(sys.argv[2:])  # separate args and/or comma form

# The shell scripts, in rc encoding: init expands $... when parsing
# rc lines, so every shell dollar is $$ here. No double quotes and
# no backslashes inside either script (see header). Each script
# waits for boot completion, then writes to every matching sysfs
# file that is writable, re-asserting at +15/+30/+60/+120s so
# boot-time writers (whenever they fire in that window) lose.
def _script(globs, value):
    loop = "for f in %s; do [ -w $$f ] && echo %s > $$f; done" % (globs, value)
    waits = "while [ $$(getprop sys.boot_completed) != 1 ]; do sleep 2; done; "
    # Re-assert at +15/+30/+60/+120s after boot_completed (bounded):
    # a single +15s write loses to late boot writers on some trees
    # (OP13 governor writer fires after +15s; see header).
    return (waits + "sleep 15; " + loop + "; sleep 15; " + loop
            + "; sleep 30; " + loop + "; sleep 60; " + loop)


SCRIPTS = {
    "schedutil": _script(
        "/sys/devices/system/cpu/cpufreq/policy*/scaling_governor",
        "schedutil"),
    "adios": _script(
        "/sys/block/sd*/queue/scheduler "
        "/sys/block/mmcblk*/queue/scheduler",
        "adios"),
}

# Service names: stock-ROM-style (qti_*) but exact strings chosen to
# not collide with vendor services - init ignores a later duplicate
# service definition, so a clash would silently drop ours.
SERVICES = {
    "schedutil": "qti_perf_tune",
    "adios": "qti_io_tune",
}

# Idempotency signature: the service definition line of each block.
SIGNATURES = {name: "service %s " % svc for name, svc in SERVICES.items()}

modes = [m.strip() for m in mode_arg.split(",") if m.strip()]
unknown = [m for m in modes if m not in SCRIPTS]
if not modes or unknown:
    print(f"apply.sh: mode must be schedutil and/or adios (got {mode_arg!r})",
          file=sys.stderr)
    sys.exit(1)


def c_literal(rc_line):
    """One rc line -> one C string literal (with trailing \\n)."""
    esc = rc_line.replace("\\", "\\\\").replace('"', '\\"')
    return '    "%s\\n"' % esc


def rc_block(name):
    lines = [
        "",
        'service %s /system/bin/sh -c "%s"' % (SERVICES[name], SCRIPTS[name]),
        "    seclabel u:r:ksu:s0",
        "    user root",
        "    oneshot",
        "    disabled",
        "    stdio_to_kmsg",
        "",
        "on property:sys.boot_completed=1",
        "    start %s" % SERVICES[name],
        "",
    ]
    return [c_literal(line) for line in lines]


def closing_index(lines):
    """Index of the line that closes KERNEL_SU_RC[] (last string + ';').

    The array's last element looks like '    "\\n";' - the first line after
    the definition that ends in '";'. Works whether or not usbadb-gate's
    block (or a previous wild-boot-tweaks block) is already injected,
    since those blocks sit before the closing line too.
    """
    start = None
    for i, line in enumerate(lines):
        if "KERNEL_SU_RC[]" in line:
            start = i
            break
    if start is None:
        return None
    for j in range(start + 1, len(lines)):
        if re.search(r'"\s*;\s*$', lines[j]):
            return j
    return None


src = open(path).read()
lines = src.split("\n")

for name in ("schedutil", "adios"):
    if name not in modes:
        continue
    if SIGNATURES[name] in src:
        print(f"apply.sh: service {SERVICES[name]} already injected into {path} (skipping)")
        continue
    close = closing_index(lines)
    if close is None:
        print(f"apply.sh: KERNEL_SU_RC closing anchor not found in {path}",
              file=sys.stderr)
        sys.exit(3)
    lines[close:close] = rc_block(name)
    src = "\n".join(lines)
    print(f"apply.sh: injected service {SERVICES[name]} into {path}")

open(path, "w").write("\n".join(lines))
PYEOF
