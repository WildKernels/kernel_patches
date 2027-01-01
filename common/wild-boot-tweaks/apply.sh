#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
#
# wild-boot-tweaks: write the Wild governor / I/O scheduler choices from
# init.rc, once, the same way vendor rc does it. Idempotent: safe to
# re-run, and the schedutil and adios halves may be applied separately.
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
# own. The block is a plain write-once action, mirroring QCOM's
# init.qti.kernel.rc ("write /sys/block/sda/queue/scheduler bfq"):
#
#     on property:sys.boot_completed=1
#         write /sys/block/sda/queue/scheduler adios
#         ... (sdb-sdh, mmcblk0, mmcblk1)
#         write /sys/devices/system/cpu/cpufreq/policy0/scaling_governor schedutil
#         ... (policy1-policy7)
#
# boot_completed, not "on boot": the vendor BFQ writes happen in the
# vendor "on boot" action, which init runs long before boot_completed,
# so our adios writes are the last ones regardless of action parse
# order. (This is also why MQ_IOSCHED_DEFAULT_ADIOS alone never
# survived boot on QCOM; the scheduler patch itself stays.)
#
# Deliberately nothing else: no service, no retry loop, no setprop, no
# injected comments or marker strings. Properties are globally
# readable (getprop) and any marker text would end up as a string in
# the kernel image - both are trivially detectable, and neither is
# needed for a one-time write.
#
# Policies are enumerated policy0-policy7 (every cluster's first CPU on
# an 8-core SoC lies in that range). Policies that do not exist on a
# given SoC make that write fail; init logs it and carries on, which is
# harmless. Same for sda-sdh/mmcblk1 on devices without those devices.
#
# Semantics vs the old kernel patch: cpufreq_force_schedutil redirected
# EVERY governor store to schedutil forever (except performance/
# powersave). This writes schedutil once at boot_completed, undoing
# vendor boot scripts that picked a vendor governor (uag/walt/...).
# Governor changes made after boot - PowerHAL power modes, apps, the
# user - are no longer fought.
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

# The write lines, mirroring init.qti.kernel.rc. No quotes, no
# backslashes, no shell - init executes these itself in its own domain.
WRITE_LINES = {
    "schedutil": [
        "    write /sys/devices/system/cpu/cpufreq/policy%d/scaling_governor schedutil" % i
        for i in range(8)
    ],
    "adios": (
        ["    write /sys/block/sd%s/queue/scheduler adios" % c for c in "abcdefgh"]
        + [
            "    write /sys/class/block/mmcblk0/queue/scheduler adios",
            "    write /sys/class/block/mmcblk1/queue/scheduler adios",
        ]
    ),
}

# Idempotency signature: the first write line of each block. No extra
# marker comment/string is injected into the tree (see header).
SIGNATURES = {
    "schedutil": "write /sys/devices/system/cpu/cpufreq/policy0/scaling_governor schedutil",
    "adios": "write /sys/block/sda/queue/scheduler adios",
}

modes = [m.strip() for m in mode_arg.split(",") if m.strip()]
unknown = [m for m in modes if m not in WRITE_LINES]
if not modes or unknown:
    print(f"apply.sh: mode must be schedutil and/or adios (got {mode_arg!r})",
          file=sys.stderr)
    sys.exit(1)


def c_literal(rc_line):
    """One rc line -> one C string literal (with trailing \\n)."""
    esc = rc_line.replace("\\", "\\\\").replace('"', '\\"')
    return '    "%s\\n"' % esc


def rc_block(name):
    lines = ["", "on property:sys.boot_completed=1"] + WRITE_LINES[name] + [""]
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
        print(f"apply.sh: wild_{name} writes already injected into {path} (skipping)")
        continue
    close = closing_index(lines)
    if close is None:
        print(f"apply.sh: KERNEL_SU_RC closing anchor not found in {path}",
              file=sys.stderr)
        sys.exit(3)
    lines[close:close] = rc_block(name)
    src = "\n".join(lines)
    print(f"apply.sh: injected wild_{name} writes into {path}")

open(path, "w").write("\n".join(lines))
PYEOF
