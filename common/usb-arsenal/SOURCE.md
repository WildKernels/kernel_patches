# USB Arsenal kernel patches - provenance

Vendored from https://github.com/ravindu644/USB-Arsenal @ 8bbfc5f3c161258ecda8d3607c462acb1d01158d
(the set the sister GKI repo uses; NOT the subhu2008 fork whose patch
contents diverge). kernel-patches/ top level per version only; variant
subdirectories (5.15/sm8550, 6.1/samsung) are intentionally excluded,
per upstream guidance to take the top level only.

Version mapping used by the Wild build step:
- 5.10 -> 5.10/  (5 patches)
- 5.15 -> 5.15/  (5 patches)
- 6.1  -> 6.1/   (5 patches; some may already be present on newer 6.1
  trees, hence usb_arsenal_already_present.py skip detection)
- 6.6  -> 6.6/   (4 patches)
- 6.12 -> 6.12/  (1 patch: pikvm msd dvd support)
- 6.18 -> 6.12/  (upstream ships no 6.18 set)

fixups/android13-5.15-legacy/0006-*.patch and usb_arsenal_already_present.py
come from WildKernels/GKI_KernelSU_SUSFS (.github/actions/usb-arsenal and
.github/scripts/usb_arsenal_already_present.py). The legacy compat patch
replaces upstream 0006 on 5.15 trees whose f_hid.c predates the
cdev_device_add refactor (detected by grep in the build step).

usb-arsenal.fragment is the canonical gadget/NAT config list; the build
step applies it via scripts/config (RNDIS entries only on 5.10).

Update procedure: re-copy kernel-patches/<ver>/*.patch from a newer
ravindu644 commit, re-check whether the legacy fixup is still needed,
bump the commit hash above.
