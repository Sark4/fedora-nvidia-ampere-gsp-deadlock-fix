#!/usr/bin/env bash
# =============================================================================
# recover-integrated.sh
# RECOVERY: return to a known-good state = dGPU off / iGPU only, nvidia
# re-blacklisted at boot. Run from a TTY (Ctrl+Alt+F3) if the desktop wedges
# after re-enabling the dGPU. Requires a hybrid setup with supergfxctl.
# =============================================================================
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root: sudo bash $0"; exit 1; }

echo "== supergfxd -> Integrated (dGPU off)"
command -v supergfxctl >/dev/null 2>&1 && (supergfxctl -m Integrated || true) \
  || echo "  (supergfxctl not present -- skipping; the blacklist below still applies)"

echo "== re-blacklist nvidia at boot (safety net)"
grubby --update-kernel=ALL --remove-args="rd.driver.blacklist modprobe.blacklist" || true
grubby --update-kernel=ALL --args="rd.driver.blacklist=nouveau,nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm modprobe.blacklist=nouveau,nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm" || true

echo
echo "Back to Integrated + nvidia blacklisted. Reboot: sudo reboot"
echo "(the iGPU desktop works again; re-apply the dGPU fix afterwards, cold.)"
