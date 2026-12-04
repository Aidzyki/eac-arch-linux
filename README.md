# arch-eac-setup

Universal setup script for **Easy Anti-Cheat Linux v2** (Fortnite and other EAC Linux v2 titles) on **Arch Linux** without reinstalling your OS or replacing your vanilla Arch packages.

## Why is this needed?

EAC Linux v2 requires a verified Secure Boot chain (**bootloader + kernel + kernel modules**) signed by a distribution key trusted by Epic Games, along with **TPM 2.0 (SHA-256)**, **IOMMU**, and **Kernel Lockdown**. Standard Arch Linux kernels are not signed by an Epic-trusted CA, and `eac-setup` from CachyOS does not support EFISTUB/UKI or removable GRUB setups.

`arch-eac-setup.sh` solves this by installing the CachyOS EAC-signed stack (`linux-cachyos-eac`, `systemd-boot-cachyos-signed`, `cachyos-eac-signing-key`) **side-by-side** with your existing Arch installation:
- Your regular Arch Linux remains your default boot entry.
- You boot into EAC mode on demand (`./arch-eac-setup.sh --boot`), and the next normal reboot automatically returns to your regular Arch.

## Features

- **Vanilla Arch friendly:** Appends `[cachyos]` at the **end** of `/etc/pacman.conf` so official Arch repositories keep priority (respects existing CachyOS repos if already configured).
- **Universal bootloader support:** Works with **GRUB** (both standard `grubx64.efi` and `--removable` `EFI/BOOT/BOOTX64.EFI`), **EFISTUB / UKI**, **systemd-boot**, **Limine**, and **rEFInd**.
- **Any ESP layout:** Automatically detects ESP at `/boot`, `/efi`, or `/boot/efi` (including root-only `0700` mounts). When ESP is separate from `/boot`, installs a pacman hook to automatically sync EAC kernel/initramfs updates.
- **Secure Boot & `sbctl` safety:**
  - Enrolls your keys + Microsoft + `CachyOS EAC CA` into UEFI DB.
  - Signs your normal kernels/UKIs/bootloaders while **strictly protecting** CachyOS signatures from being overwritten.
  - Automatically skips `--firmware-builtin` on **ASUS / Gigabyte** motherboards to avoid duplicate key bugs.
  - Automatically detects GRUB (including `--removable`) and offers to reinstall it with `--modules=tpm --disable-shim-lock`.
- **Hardware-aware:** Detects Intel (`intel_iommu=on`) vs AMD, installs prebuilt signed NVIDIA modules (`linux-cachyos-eac-nvidia-open` / `580xx`) instead of DKMS (which is blocked under Kernel Lockdown), and checks `nvidia-utils` ABI version compatibility.
- **Clean & reversible:** Idempotent re-runs, read-only `--check` mode, one-command `--boot`, and clean `--uninstall`.

## Requirements

- **Arch Linux** (x86_64) booted in **UEFI** mode
- **TPM 2.0** (Intel PTT / AMD fTPM) with **SHA-256 PCR bank** enabled
- **IOMMU** enabled in BIOS (Intel VT-d / AMD-Vi)
- **Secure Boot** capable motherboard

> **Warning:** Before modifying Secure Boot keys, back up your **Windows BitLocker** recovery key (if dual-booting) and your **LUKS** passphrase (if using TPM-backed disk encryption). Changing Secure Boot keys alters TPM PCR measurements.

## Quick Start

1. **Download and inspect the script:**
   ```bash
   git clone https://github.com/Aidzyki/eac-arch-linux.git
   cd <eac-arch-linux>
   chmod +x arch-eac-setup.sh
   ```

2. **Run diagnostics first (makes no changes):**
   ```bash
   ./arch-eac-setup.sh --check
   ```

3. **Enter BIOS/UEFI once to prepare Secure Boot:**
   - Enable **TPM 2.0** (SHA-256 PCR bank) and **IOMMU** (VT-d / AMD-Vi).
   - Clear Secure Boot keys / **Reset to Setup Mode**.
   - Leave **Secure Boot = Disabled** for now, save, and boot into Arch.

4. **Run the installer:**
   ```bash
   ./arch-eac-setup.sh
   ```

5. **Enable Secure Boot in BIOS/UEFI:**
   - Reboot into UEFI settings (`systemctl reboot --firmware-setup`).
   - Set **Secure Boot → Enabled** *(do NOT restore factory keys or reset to Setup Mode)*.
   - Save and exit.

6. **Boot into EAC mode & verify:**
   ```bash
   ./arch-eac-setup.sh --boot
   ```
   Once booted into the EAC kernel:
   ```bash
   ./arch-eac-setup.sh --status
   ```
   When all checks show `[ OK ]`, launch Fortnite via Epic Games Launcher or Heroic Games Launcher.

## CLI Options

| Flag | Description |
| :--- | :--- |
| `--install` | Full installation and configuration (default) |
| `--check` | Run system diagnostics without making changes |
| `--boot` | Set UEFI `BootNext` + `systemd-boot` oneshot to `CachyOS EAC` and reboot |
| `--status` | Run `eac-status` verification checks |
| `--uninstall` | Remove EAC UEFI boot entry, loader entry, and sync hooks (leaves Arch untouched) |
| `-y`, `--yes` | Non-interactive mode (auto-confirm prompts) |
| `--skip-service` | Skip installing the standalone EAC Linux systemd service |
| `-h`, `--help` | Show help message |

## Troubleshooting

### `grub rescue> error: shim_lock_verifier_init: prohibited by secure boot policy`
Your GRUB EFI binary was installed without disabling `shim_lock`.
1. Reboot and use your motherboard's **Boot Menu** (`F8`/`F11`/`F12`) to boot into **`CachyOS EAC`** (which bypasses GRUB).
2. Reinstall GRUB for Secure Boot and re-sign it:
   ```bash
   # If using removable GRUB (/boot/EFI/BOOT/BOOTX64.EFI):
   sudo grub-install --target=x86_64-efi --efi-directory=/boot --removable --modules="tpm" --disable-shim-lock
   sudo sbctl sign -s /boot/EFI/BOOT/BOOTX64.EFI

   # If using standard GRUB (replace /boot and GRUB with your ESP and bootloader-id):
   sudo grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --modules="tpm" --disable-shim-lock
   sudo sbctl sign -s /boot/EFI/GRUB/grubx64.efi
   ```

### NVIDIA black screen on EAC kernel
Because Kernel Lockdown blocks DKMS modules, `linux-cachyos-eac-nvidia-open` must match your installed `nvidia-utils` version. Run `sudo pacman -Syu` once repositories sync, or align the package versions.

### `Boot was not verified by CachyOS EAC CA`
Make sure you boot into EAC mode via `./arch-eac-setup.sh --boot` (or the `CachyOS EAC` UEFI firmware entry) rather than chainloading it through GRUB/Limine/rEFInd, and verify that Secure Boot is enabled in BIOS.

## Credits & Disclaimer

- Powered by the signed EAC kernel, bootloader, and tooling maintained by the **CachyOS** team.
- Uses **sbctl** for Secure Boot key management.
- This project is not affiliated with Arch Linux, CachyOS, or Epic Games. Use at your own risk.

## License

MIT
