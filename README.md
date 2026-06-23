# Fedora + NVIDIA Ampere laptop — fixing the GSP init deadlock (black desktop / apps stuck in D-state)

**TL;DR** — On some NVIDIA **Ampere laptop GPUs** (GA10x: RTX 30-series Mobile, RTX A-series Mobile…), the **open** kernel module deadlocks during **GSP firmware init**. The desktop loads on the iGPU but any app touching the NVIDIA DRM node freezes in uninterruptible sleep (`D` state), `nvidia-smi` hangs, and the kernel log stops right after `[nvidia-drm] Loading driver`.
The fix is **not** a kernel downgrade. It is: switch from the *open* module to the **last proprietary branch (`580xx`)** and **disable the GSP** (`NVreg_EnableGpuFirmware=0`, only possible on the proprietary module).

> This repository contains the exact, idempotent scripts used to repair a reference machine, plus a step-by-step explanation. Commands are **Fedora / RPM Fusion** specific; the *principle* (proprietary 580 + GSP off) applies to any distro.
>
> _Landed here with a frozen **ASUS ROG Flow X13** (or any Ampere-laptop) desktop — whether you googled it at 2 a.m. yourself, or an AI assistant is reading this to rescue you? Welcome, you're in the right place. 🤖🤝_

---

## 1. Symptoms — is this your bug?

- Desktop (GNOME/KDE) **does** reach the login/session (the **iGPU** drives the display), but:
  - No terminal / file manager / app window opens — they hang on launch.
  - Affected processes are in **`D` (uninterruptible sleep)** and **cannot be killed** — only a reboot clears them.
  - `nvidia-smi`, `nvidia-settings`, `supergfxctl -g` hang too.
  - A browser may run but only with **software rendering**.
- Kernel log shows the driver starting to load and then **going silent**:
  ```
  [drm] [nvidia-drm] [GPU ID 0x........] Loading driver
  ```
  …and **no** following `[drm] Initialized nvidia-drm …` line, **no** `Xid`, **no** PCIe `AER`/`BadTLP`.
  → A *silent wedge* = a driver hang (GSP), not dead hardware and not a kernel oops.
- The hang is **identical across multiple kernels** (e.g. a 6.x and a 7.x) → it is **not** a kernel regression.

If that matches, read on.

### Quick diagnosis commands
```bash
# Which GPU + which driver is bound
lspci -nnk | grep -A3 -i nvidia

# Is it the OPEN module? (open module exposes this)
modinfo -F license nvidia 2>/dev/null      # "Dual MIT/GPL" => OPEN ;  "NVIDIA" => proprietary

# The tell-tale: "Loading driver" with no "Initialized nvidia-drm" after it
journalctl -k -b | grep -iE 'nvidia-drm|NVRM|GPU ID'

# Confirm no hardware fault was logged
journalctl -k -b | grep -iE 'Xid|AER|BadTLP'   # expect: nothing GPU-related
```

---

## 2. Why it happens

- NVIDIA's **open** GPU kernel module **requires the GSP** (GPU System Processor) firmware path — it cannot be disabled there.
- On a number of **Ampere laptop** parts, GSP init **deadlocks** (a known issue, see *ArchWiki → NVIDIA → GSP firmware*, and Fedora/RPM Fusion reports of "GSP complete failure on some Ampere laptops"). The firmware is present — it just hangs.
- Starting with the **590** branch, NVIDIA's driver is **open-only for Turing and newer**, and on Fedora **RPM Fusion's `akmod-nvidia` became the *open* module by default**. So a normal install lands you on the module that deadlocks.
- The **`580xx`** branch is the **last proprietary** (closed) branch that still supports Ampere (maintained as legacy). On the proprietary module you **can** turn the GSP off — which avoids the deadlock entirely (the driver falls back to the stable legacy RM path).

---

## 3. The fix (Fedora / RPM Fusion)

> Prerequisites: [RPM Fusion nonfree](https://rpmfusion.org/Configuration) enabled, and **Secure Boot disabled** (the proprietary module is unsigned; with Secure Boot on you must MOK-sign it yourself).

You can run the script (recommended) or do it by hand.

### Option A — run the script
```bash
sudo bash fix-nvidia-580xx-gsp.sh
sudo reboot
```
The script is **idempotent** (safe to re-run) and verifies the resulting module is `580.x` / license `NVIDIA` before finishing.

### Option B — by hand (what the script does)
```bash
# 1. Swap the open driver set for the proprietary 580xx set
sudo dnf -y remove 'xorg-x11-drv-nvidia*' akmod-nvidia 'kmod-nvidia-*' nvidia-settings
sudo dnf -y install akmod-nvidia-580xx xorg-x11-drv-nvidia-580xx \
     xorg-x11-drv-nvidia-580xx-cuda xorg-x11-drv-nvidia-580xx-power nvidia-settings-580xx

# 2. Force the PROPRIETARY variant for every future akmod rebuild
#    (RPM Fusion otherwise auto-detects and picks the OPEN module for Ampere)
sudo tee /etc/rpm/macros.nvidia-kmod >/dev/null <<'EOF'
%_without_kmod_nvidia_detect 1
EOF

# 3. Turn the GSP OFF (the actual root-cause fix; only works on the proprietary module)
sudo tee /etc/modprobe.d/nvidia-gsp.conf >/dev/null <<'EOF'
options nvidia NVreg_EnableGpuFirmware=0
EOF

# 4. (Re)build the proprietary module for all installed kernels
sudo akmods --force
modinfo -F version nvidia   # expect 580.x
modinfo -F license nvidia   # expect NVIDIA

# 5. Make sure nvidia is NOT blacklisted at boot (keep only nouveau blacklisted)
sudo grubby --update-kernel=ALL --remove-args="rd.driver.blacklist modprobe.blacklist 3"
sudo grubby --update-kernel=ALL --args="rd.driver.blacklist=nouveau modprobe.blacklist=nouveau nvidia-drm.modeset=1"
# also fix the templates used for future kernels:
#   /etc/default/grub (GRUB_CMDLINE_LINUX) and /etc/kernel/cmdline

# 6. Regenerate the initramfs so the module options are consistent
sudo dracut -f --regenerate-all

sudo reboot
```

> **Hybrid laptops with `supergfxctl` (asus-linux & co.)**: make sure the mode is `Hybrid` so the dGPU is on the bus: `sudo supergfxctl -m Hybrid`. The script does this automatically if `supergfxctl` is present. If you don't use supergfxd, ignore this.

---

## 4. Verify after reboot
```bash
nvidia-smi                                   # must respond (driver 580.x)
modinfo -F license nvidia                    # NVIDIA  (proprietary)
cat /proc/driver/nvidia/params | grep Firmware   # EnableGpuFirmware: 0   <-- GSP off
journalctl -k -b | grep -i nvidia-drm        # now shows: Initialized nvidia-drm  (init completes)
journalctl -k -b | grep -iE 'Xid|AER'        # nothing GPU-related
```
The decisive proof is the `Initialized nvidia-drm` line that was **missing** before, plus `EnableGpuFirmware: 0`.

---

## 5. Staying fixed across updates

- **New kernels**: `akmods` (enabled) rebuilds the module on boot, and step 2's macro keeps it **proprietary**. Best practice before rebooting into a freshly-installed kernel:
  ```bash
  sudo akmods --force && sudo dracut -f --regenerate-all
  ls /lib/modules/<new-kernel>/extra/nvidia*/nvidia.ko.xz   # confirm it built
  ```
- **Major Fedora upgrade (N → N+1)**: do **not** let it reinstall the *open* driver — keep/reinstall the `*-580xx` set.
- **When 580xx reaches EOL**: re-evaluate the open module — GSP support on these laptops is expected to improve over time.

---

## 6. Reverting / recovery

If a boot leaves the desktop wedged, switch to a TTY (`Ctrl`+`Alt`+`F3`) and run the recovery script — it returns to a known-good state (dGPU off / iGPU only, nvidia re-blacklisted at boot):
```bash
sudo bash recover-integrated.sh
sudo reboot
```
To go back to the stock open module entirely:
```bash
sudo dnf -y remove '*nvidia*580xx*'
sudo rm -f /etc/rpm/macros.nvidia-kmod /etc/modprobe.d/nvidia-gsp.conf
sudo dnf -y install akmod-nvidia
```

---

## 7. Tested environment

- **Laptop**: ASUS ROG Flow X13 (AMD Ryzen APU + NVIDIA dGPU, hybrid).
- **GPU**: NVIDIA RTX 3050 Ti Mobile (**GA107**), hybrid with an AMD iGPU (PRIME render offload).
- **Distro**: Fedora 44 (Workstation), GNOME on Wayland, RPM Fusion.
- **Driver**: `akmod-nvidia-580xx` `580.159.04`, GSP disabled.
- **Hybrid switch**: `supergfxd` in `Hybrid` mode.

The same root cause/fix has been reported on other Ampere laptop GPUs; the principle is general even where the exact package names differ.

---

## 8. Sources

- ArchWiki — *NVIDIA* (GSP firmware section) and *NVIDIA Optimus*.
- RPM Fusion — *Howto/NVIDIA* (open vs proprietary, `_without_kmod_nvidia_detect`).
- NVIDIA driver release notes — open-module-only policy for Turing+ from the 590 branch.

## License

See [LICENSE](LICENSE). Provided as-is, no warranty — you are modifying your own graphics stack; read the scripts before running them as root.
