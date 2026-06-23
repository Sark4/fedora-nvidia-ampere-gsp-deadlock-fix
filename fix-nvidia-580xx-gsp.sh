#!/usr/bin/env bash
# =============================================================================
# fix-nvidia-580xx-gsp.sh
# Root-cause fix (not a workaround) for the NVIDIA "GSP init deadlock" on
# Ampere laptop GPUs (GA10x) under Fedora / RPM Fusion.
#
# Symptom : the OPEN nvidia kernel module deadlocks at
#           "[drm] [nvidia-drm] Loading driver" -> desktop/apps stuck in D-state.
#           Identical across kernels (e.g. 6.x AND 7.x) => not a kernel regression.
# Cause   : the OPEN module forces the GSP firmware path, which fails on some
#           Ampere laptops ("GSP complete failure on some Ampere laptops").
# Fix     : switch to the LAST PROPRIETARY branch (580xx -- 590+ is open-only for
#           Turing+) and disable the GSP (NVreg_EnableGpuFirmware=0, proprietary
#           only) -> stable legacy RM path. Then un-blacklist nvidia cleanly.
#
# Idempotent. Usage:  sudo bash fix-nvidia-580xx-gsp.sh   then reboot.
# Recovery if a boot wedges: TTY (Ctrl+Alt+F3) -> sudo bash recover-integrated.sh
#
# Prereqs: RPM Fusion nonfree enabled; Secure Boot OFF (unsigned module).
# =============================================================================
set -euo pipefail
log(){ printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
die(){ printf '\n\033[1;31mERROR: %s\033[0m\n' "$*"; exit 1; }
[[ $EUID -eq 0 ]] || die "run as root: sudo bash $0"

RUNK="$(uname -r)"
log "0. Current state"
command -v supergfxctl >/dev/null 2>&1 && supergfxctl -g || true
modinfo -F version nvidia 2>/dev/null || echo "(nvidia module not present yet -- normal if dGPU was off)"

log "1. Swap open driver set -> 580xx proprietary (idempotent: skipped if already 580xx)"
if rpm -q akmod-nvidia-580xx >/dev/null 2>&1; then
  echo "  -> akmod-nvidia-580xx already installed, swap skipped"
else
  dnf -y remove 'xorg-x11-drv-nvidia*' akmod-nvidia 'kmod-nvidia-*' nvidia-settings || true
  dnf -y install \
    akmod-nvidia-580xx xorg-x11-drv-nvidia-580xx xorg-x11-drv-nvidia-580xx-cuda \
    xorg-x11-drv-nvidia-580xx-power nvidia-settings-580xx
fi

log "1b. FORCE the PROPRIETARY (closed) variant for every future rebuild"
# Without this, RPM Fusion auto-detection picks the OPEN module for Ampere, which
# would re-introduce the GSP deadlock on the next kernel update.
cat > /etc/rpm/macros.nvidia-kmod <<'EOF'
# Force the PROPRIETARY (closed) nvidia akmod variant (not the open one).
# Required so the GSP can be disabled (NVreg_EnableGpuFirmware=0) on Ampere laptops.
%_without_kmod_nvidia_detect 1
EOF
test "$(rpm -E '%{?_without_kmod_nvidia_detect}')" = "1" || die "rpm did not pick up _without_kmod_nvidia_detect macro"
echo "  -> proprietary build forced for all future akmod rebuilds"

log "2. Disable the GSP (root cause) -- only effective on the proprietary module"
cat > /etc/modprobe.d/nvidia-gsp.conf <<'EOF'
# Ampere laptop GPU (GA10x): the GSP firmware deadlocks nvidia-drm init.
# Proprietary 580 branch + legacy RM (GSP off) = stable, supported path.
# NVreg_EnableGpuFirmware=0 works ONLY on the proprietary module (not the open one).
options nvidia NVreg_EnableGpuFirmware=0
EOF

log "3. (Re)build the PROPRIETARY module for all kernels (purge cache + force; minutes)"
rm -f /var/cache/akmods/nvidia-580xx/*.rpm 2>/dev/null || true
dnf -y remove 'kmod-nvidia-580xx-*' 2>/dev/null || true
akmods --force
modinfo -F filename nvidia >/dev/null 2>&1 || die "nvidia module not built for $RUNK"
VER="$(modinfo -F version nvidia)"; LIC="$(modinfo -F license nvidia)"
echo "  -> version=$VER  license=$LIC"
case "$VER" in 580.*) : ;; *) die "unexpected version ($VER), expected 580.x" ;; esac
case "$LIC" in NVIDIA) echo "  -> PROPRIETARY module confirmed (GSP can be disabled)" ;;
  *) die "unexpected license=$LIC (expected 'NVIDIA' = proprietary)" ;; esac

log "4. Un-blacklist nvidia (keep nouveau blacklisted) + drop the '3' (text boot)"
# 4a. persistent templates for FUTURE kernels
cp -a /etc/default/grub "/etc/default/grub.bak.$(date +%s 2>/dev/null || echo bak)" 2>/dev/null || true
sed -i -E 's/(rd\.driver\.blacklist=)[^ "]*/\1nouveau/; s/(modprobe\.blacklist=)[^ "]*/\1nouveau/' /etc/default/grub
grep -q 'nvidia-drm.modeset=1' /etc/default/grub || \
  sed -i -E 's/(GRUB_CMDLINE_LINUX="[^"]*)"/\1 nvidia-drm.modeset=1"/' /etc/default/grub
if [[ -f /etc/kernel/cmdline ]]; then
  sed -i -E 's/(rd\.driver\.blacklist=)[^ ]*/\1nouveau/; s/(modprobe\.blacklist=)[^ ]*/\1nouveau/' /etc/kernel/cmdline
  grep -q 'nvidia-drm.modeset=1' /etc/kernel/cmdline || sed -i -E 's/[[:space:]]*$/ nvidia-drm.modeset=1/' /etc/kernel/cmdline
fi
# 4b. existing boot (BLS) entries
grubby --update-kernel=ALL --remove-args="rd.driver.blacklist modprobe.blacklist 3" || true
grubby --update-kernel=ALL --args="rd.driver.blacklist=nouveau modprobe.blacklist=nouveau nvidia-drm.modeset=1" || true

log "5. supergfxd -> Hybrid (optional; only if you use supergfxctl)"
if command -v supergfxctl >/dev/null 2>&1; then
  supergfxctl -m Hybrid || echo "  (if this errors, re-run 'supergfxctl -m Hybrid' from a TTY)"
else
  echo "  -> supergfxctl not installed, skipped"
fi

log "6. Regenerate initramfs (consistent module options)"
dracut -f --regenerate-all 2>/dev/null || dracut -f

log "7. Final checks"
echo "  /etc/default/grub cmdline:"; grep GRUB_CMDLINE_LINUX /etc/default/grub
command -v supergfxctl >/dev/null 2>&1 && { echo "  supergfxd mode:"; grep -i '"mode"' /etc/supergfxd.conf 2>/dev/null || true; }
echo "  GSP off:"; cat /etc/modprobe.d/nvidia-gsp.conf
printf '\n\033[1;32m=== DONE. Reboot now (sudo reboot). ===\033[0m\n'
echo "After reboot: nvidia-smi must respond; /proc/driver/nvidia/params should show EnableGpuFirmware: 0."
echo "If the desktop wedges: Ctrl+Alt+F3 -> sudo bash recover-integrated.sh -> reboot."
