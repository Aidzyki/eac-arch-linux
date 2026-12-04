#!/usr/bin/env bash
# ==============================================================================
# arch-eac-setup.sh — Universal Easy Anti-Cheat Linux v2 (Fortnite) setup for Arch Linux
# Supports: EFISTUB/UKI, systemd-boot, GRUB, Limine, rEFInd | ESP at /boot, /efi, /boot/efi
# License: MIT
# ==============================================================================
set -euo pipefail

VERSION="1.1.0"

# Constants
EAC_CA="/usr/share/cachyos-eac/cachyos-eac-ca.crt"
SDBOOT_SIGNED="/usr/lib/systemd/boot/efi/systemd-bootx64.efi.signed"
EAC_LABEL="CachyOS EAC"
EAC_ENTRY_ID="cachyos-eac.conf"
EAC_LOADER_REL='\EFI\cachyos-eac\systemd-bootx64.efi'
EAC_SYNC_HOOK="/etc/pacman.d/hooks/99-arch-eac-esp-sync.hook"
EAC_SYNC_BIN="/usr/local/bin/arch-eac-esp-sync"
EAC_SERVICE_URL="https://modules-cdn.eac-prod.on.epicgames.com/service/linux_x64/easyanticheat_eos_setup"
CACHYOS_KEY_ID="F3B607488DB35A47"

# Flags
ACTION="install"
AUTO_YES=0
SKIP_EAC_SERVICE=0

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[ OK ]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERR ]${NC} $*" >&2; }
die()   { err "$*"; exit 1; }

usage() {
  cat <<EOF
${BOLD}arch-eac-setup.sh v${VERSION}${NC} — Universal EAC Linux v2 setup for Arch Linux

Usage:
  ./arch-eac-setup.sh [OPTIONS]

Actions:
  --install           Full setup (default)
  --check             Run diagnostics only (makes no changes)
  --boot              Set UEFI BootNext + systemd-boot oneshot to CachyOS EAC and reboot
  --status            Run EAC verification checks
  --uninstall         Remove EAC EFI entry, loader entry, sync hooks (keeps your Arch intact)

Options:
  -y, --yes           Non-interactive mode (auto-confirm prompts)
  --skip-service      Skip installing standalone Easy Anti-Cheat systemd service
  -h, --help          Show this help
EOF
}

confirm() {
  local prompt="$1"
  if [[ "$AUTO_YES" -eq 1 ]]; then
    return 0
  fi
  local ans
  read -rp "$prompt [y/N]: " ans
  [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

require_non_root() {
  if [[ "$EUID" -eq 0 ]]; then
    die "Run this script as a regular user (without sudo). It will invoke sudo when needed."
  fi
  command -v sudo >/dev/null || die "sudo is required."
  sudo -v
}

# ------------------------------------------------------------------------------
# Detection helpers (always use sudo when reading ESP / /boot due to 0700 fmask)
# ------------------------------------------------------------------------------
detect_esp() {
  local esp=""
  esp=$(sudo bootctl --print-esp-path 2>/dev/null || true)
  if [[ -n "$esp" ]] && sudo test -d "$esp"; then
    echo "$esp"
    return 0
  fi
  local candidate
  for candidate in /efi /boot/efi /boot; do
    if mountpoint -q "$candidate" 2>/dev/null; then
      local fstype
      fstype=$(findmnt -no FSTYPE --target "$candidate" 2>/dev/null || true)
      if [[ "$fstype" == "vfat" ]]; then
        echo "$candidate"
        return 0
      fi
    fi
  done
  return 1
}

detect_boot_setup() {
  local esp="$1"
  local found=()
  if sudo test -f /etc/default/limine && sudo test -f "$esp/limine.conf"; then
    found+=("limine")
  fi
  if sudo test -f "$esp/EFI/refind/refind_x64.efi"; then
    found+=("refind")
  fi
  if sudo test -d /boot/grub && [[ -n "$(sudo find "$esp/EFI" -maxdepth 2 -type f -iname 'grubx64.efi' 2>/dev/null || true)" ]]; then
    found+=("grub")
  fi
  if sudo test -f "$esp/EFI/systemd/systemd-bootx64.efi"; then
    found+=("systemd-boot")
  fi
  if [[ -n "$(sudo find "$esp/EFI/Linux" /boot/EFI/Linux -maxdepth 2 -type f -name '*.efi' 2>/dev/null || true)" ]]; then
    found+=("uki-efistub")
  fi
  if [[ "${#found[@]}" -eq 0 ]]; then
    echo "efistub-or-custom"
  else
    echo "${found[*]}"
  fi
}

has_sbctl_db_key() {
  sudo test -f /var/lib/sbctl/keys/db/db.key || sudo test -f /usr/share/secureboot/keys/db/db.key
}

is_signed_by_cachyos() {
  local file="$1"
  sudo test -f "$EAC_CA" && sudo test -f "$file" || return 1
  sudo sbverify --cert "$EAC_CA" "$file" >/dev/null 2>&1
}

find_eac_bootnum() {
  sudo efibootmgr -v 2>/dev/null \
    | grep -iF '\EFI\cachyos-eac\systemd-bootx64.efi' \
    | sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\).*/\1/p' \
    | head -n1 || true
}

get_machine_id() {
  if [[ -s /etc/machine-id ]]; then
    cat /etc/machine-id
  else
    echo "arch-eac"
  fi
}

# ------------------------------------------------------------------------------
# Diagnostics
# ------------------------------------------------------------------------------
run_diagnostics() {
  local esp
  echo "================================================================"
  echo "  arch-eac-setup v${VERSION} — System Diagnostics"
  echo "================================================================"

  if [[ -d /sys/firmware/efi ]]; then
    ok "UEFI mode active"
  else
    err "Legacy BIOS detected — EAC Linux v2 requires UEFI + Secure Boot"
    return 1
  fi

  if esp=$(detect_esp); then
    ok "EFI System Partition (ESP): $esp"
  else
    err "Could not detect EFI System Partition (vfat)."
    return 1
  fi

  info "Detected boot setup: $(detect_boot_setup "$esp")"

  if [[ "$(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null || true)" == "2" ]]; then
    ok "TPM 2.0 detected"
    if [[ -d /sys/class/tpm/tpm0/pcr-sha256 ]]; then
      ok "TPM SHA-256 PCR bank active"
    else
      warn "TPM SHA-256 PCR bank NOT active (enable SHA-256 in BIOS TPM settings)"
    fi
  else
    warn "TPM 2.0 NOT detected (enable Intel PTT / AMD fTPM in BIOS)"
  fi

  if [[ -e /sys/firmware/acpi/tables/DMAR || -e /sys/firmware/acpi/tables/IVRS ]]; then
    ok "IOMMU firmware table detected (DMAR/IVRS)"
  elif [[ -d /sys/kernel/iommu_groups ]] && [[ -n "$(ls -A /sys/kernel/iommu_groups 2>/dev/null)" ]]; then
    ok "IOMMU groups active"
  else
    warn "IOMMU NOT detected (enable Intel VT-d / AMD-Vi / IOMMU in BIOS)"
  fi

  if lspci 2>/dev/null | grep -qiE '(VGA|3D).*NVIDIA'; then
    info "NVIDIA GPU detected (will use prebuilt signed module, not DKMS)"
  fi

  local boot_src
  boot_src=$(findmnt -no SOURCE --target /boot 2>/dev/null || true)
  if [[ -n "$boot_src" ]] && lsblk -sno TYPE "${boot_src%%\[*}" 2>/dev/null | grep -qx crypt; then
    warn "/boot is on an encrypted device! Ensure no disk unlock keyfile is embedded in initramfs before copying to unencrypted ESP."
  fi

  if command -v sbctl >/dev/null 2>&1; then
    echo ""
    info "sbctl status:"
    sudo sbctl status || true
  fi

  echo ""
}

# ------------------------------------------------------------------------------
# Step 1: CachyOS repo (safe append for vanilla Arch)
# ------------------------------------------------------------------------------
ensure_cachyos_repo() {
  if grep -qE '^\[cachyos\]' /etc/pacman.conf; then
    ok "CachyOS repository already configured in /etc/pacman.conf"
    return 0
  fi

  info "Adding [cachyos] repository at the END of /etc/pacman.conf (keeps Arch packages priority)..."
  sudo pacman-key --recv-keys "$CACHYOS_KEY_ID" --keyserver keyserver.ubuntu.com
  sudo pacman-key --lsign-key "$CACHYOS_KEY_ID"

  local tmpdir
  tmpdir=$(mktemp -d)
  curl -fL https://mirror.cachyos.org/cachyos-repo.tar.xz -o "$tmpdir/cachyos-repo.tar.xz"
  tar -xf "$tmpdir/cachyos-repo.tar.xz" -C "$tmpdir"

  local kr ml
  kr=$(find "$tmpdir" -name 'cachyos-keyring*.pkg.tar.zst' | head -n1 || true)
  ml=$(find "$tmpdir" -name 'cachyos-mirrorlist*.pkg.tar.zst' | head -n1 || true)
  if [[ -n "$kr" && -n "$ml" ]]; then
    sudo pacman -U --noconfirm "$kr" "$ml"
  else
    sudo mkdir -p /etc/pacman.d
    cat <<'MIRROR' | sudo tee /etc/pacman.d/cachyos-mirrorlist >/dev/null
Server = https://cdn77.cachyos.org/repo/$arch/$repo
Server = https://mirror.cachyos.org/repo/$arch/$repo
MIRROR
  fi
  rm -rf "$tmpdir"

  if ! grep -qE '^\[cachyos\]' /etc/pacman.conf; then
    cat <<'REPO' | sudo tee -a /etc/pacman.conf >/dev/null

# Added by arch-eac-setup.sh (placed at end so vanilla Arch keeps priority)
[cachyos]
Include = /etc/pacman.d/cachyos-mirrorlist
REPO
  fi
  ok "Added [cachyos] repository."
}

# ------------------------------------------------------------------------------
# Step 2: Update system & install EAC kernel, signed systemd-boot, drivers, tools
# ------------------------------------------------------------------------------
install_packages() {
  local pkgs=(
    linux-cachyos-eac
    systemd-boot-cachyos-signed
    cachyos-eac-signing-key
    cachyos-settings
    sbctl
    sbsigntools
    tpm2-tools
    efibootmgr
  )

  local installed
  installed=$(pacman -Qq)

  if lspci 2>/dev/null | grep -qiE '(VGA|3D).*NVIDIA'; then
    if grep -qx 'nvidia-580xx-utils' <<< "$installed" || grep -q '^nvidia-580xx' <<< "$installed"; then
      pkgs+=(linux-cachyos-eac-nvidia-580xx)
    else
      pkgs+=(linux-cachyos-eac-nvidia-open)
    fi
  fi
  if grep -qx 'zfs-utils' <<< "$installed"; then
    pkgs+=(linux-cachyos-eac-zfs)
  fi
  if grep -q '^r8125' <<< "$installed"; then
    pkgs+=(linux-cachyos-eac-r8125)
  fi

  info "Updating system and installing packages: ${pkgs[*]}"
  local p_args=(--needed)
  if [[ "$AUTO_YES" -eq 1 ]]; then
    p_args+=(--noconfirm)
  fi
  sudo pacman -Syu "${p_args[@]}" "${pkgs[@]}"

  # Check NVIDIA ABI version match
  if pacman -Qq linux-cachyos-eac-nvidia-open >/dev/null 2>&1 && pacman -Qq nvidia-utils >/dev/null 2>&1; then
    local mod_ver utils_ver
    mod_ver=$(pacman -Qi linux-cachyos-eac-nvidia-open | grep -oE 'nvidia-utils=[0-9.]+' | head -n1 | cut -d= -f2 || true)
    utils_ver=$(pacman -Q nvidia-utils | awk '{print $2}' | cut -d- -f1)
    if [[ -n "$mod_ver" && "$mod_ver" != "$utils_ver" ]]; then
      warn "NVIDIA version mismatch detected!"
      warn "  linux-cachyos-eac-nvidia-open expects nvidia-utils=$mod_ver"
      warn "  Installed nvidia-utils is $utils_ver"
      warn "  If Wayland/X11 fails to start on the EAC kernel, wait for repo sync or match nvidia-utils version."
    else
      ok "NVIDIA kernel module and nvidia-utils versions match ($utils_ver)."
    fi
  fi
}

# ------------------------------------------------------------------------------
# Step 3: Protect CachyOS signatures & enroll Secure Boot keys
# ------------------------------------------------------------------------------
protect_cachyos_signatures() {
  info "Ensuring sbctl will never re-sign CachyOS-signed EAC files..."
  local tracked
  tracked=$(sudo sbctl list-files 2>/dev/null | grep -E 'cachyos-eac|EFI/cachyos-eac/systemd-bootx64\.efi' | awk '{print $1}' || true)
  local need_reinstall=0
  if [[ -n "$tracked" ]]; then
    while IFS= read -r f; do
      [[ -z "$f" ]] && continue
      warn "Removing CachyOS-signed file from sbctl DB: $f"
      sudo sbctl remove-file "$f" || true
      need_reinstall=1
    done <<< "$tracked"
  fi

  if [[ "$need_reinstall" -eq 1 ]] || ! is_signed_by_cachyos /boot/vmlinuz-linux-cachyos-eac || ! is_signed_by_cachyos "$SDBOOT_SIGNED"; then
    warn "Restoring original CachyOS signatures..."
    sudo pacman -S --noconfirm linux-cachyos-eac systemd-boot-cachyos-signed
  fi

  if ! is_signed_by_cachyos /boot/vmlinuz-linux-cachyos-eac; then
    sudo sbverify --cert "$EAC_CA" /boot/vmlinuz-linux-cachyos-eac || true
    die "/boot/vmlinuz-linux-cachyos-eac failed CachyOS signature verification!"
  fi
  if ! is_signed_by_cachyos "$SDBOOT_SIGNED"; then
    sudo sbverify --cert "$EAC_CA" "$SDBOOT_SIGNED" || true
    die "$SDBOOT_SIGNED failed CachyOS signature verification!"
  fi
  ok "CachyOS signatures verified on kernel and systemd-boot."
}

setup_secure_boot_keys() {
  local sb_out board_vendor
  sb_out=$(sudo sbctl status 2>&1 || true)
  board_vendor=$(cat /sys/class/dmi/id/board_vendor 2>/dev/null || true)

  if has_sbctl_db_key && sudo sbctl list-enrolled-keys 2>/dev/null | grep -q "CachyOS EAC CA"; then
    ok "sbctl keys and CachyOS EAC CA are already enrolled in UEFI DB."
    return 0
  fi

  if echo "$sb_out" | grep -qi "Setup Mode.*Enabled"; then
    info "Firmware is in Setup Mode — creating/enrolling Secure Boot keys + CachyOS EAC CA..."
    if ! has_sbctl_db_key; then
      sudo sbctl create-keys
    fi

    if [[ "${board_vendor,,}" == *asus* || "${board_vendor,,}" == *gigabyte* ]]; then
      info "Detected $board_vendor motherboard — enrolling keys without --firmware-builtin to avoid duplicate key bug..."
      sudo sbctl enroll-keys --microsoft --custom
    else
      if ! sudo sbctl enroll-keys --microsoft --firmware-builtin --custom; then
        warn "--firmware-builtin failed (normal on some motherboards). Retrying without --firmware-builtin..."
        sudo sbctl enroll-keys --microsoft --custom
      fi
    fi
  elif echo "$sb_out" | grep -qi "Secure Boot.*Enabled" && has_sbctl_db_key; then
    info "Appending CachyOS EAC CA to existing sbctl Secure Boot DB..."
    sudo sbctl enroll-keys --append --partial db --custom --ignore-immutable
  else
    warn "Secure Boot is NOT in Setup Mode and keys are not managed by sbctl."
    echo ""
    echo "Please enter UEFI/BIOS and do the following:"
    echo "  1. Enable TPM 2.0 (Intel PTT / AMD fTPM) with SHA-256 PCR bank."
    echo "  2. Enable IOMMU (Intel VT-d / AMD-Vi)."
    echo "  3. Clear Secure Boot Keys / Reset to Setup Mode."
    echo "  4. Leave Secure Boot = Disabled for now, Save & Boot into Arch."
    echo "  5. Re-run: ./arch-eac-setup.sh"
    echo ""
    if confirm "Reboot into UEFI/BIOS settings now?"; then
      systemctl reboot --firmware-setup
    fi
    exit 0
  fi

  if sudo sbctl list-enrolled-keys 2>/dev/null | grep -q "CachyOS EAC CA"; then
    ok "Verified: CachyOS EAC CA is enrolled in UEFI DB."
  else
    die "CachyOS EAC CA was NOT found in 'sbctl list-enrolled-keys'!"
  fi
}
if sudo sbctl list-enrolled-keys 2>/dev/null | grep -q "CachyOS EAC CA"; then
    ok "Verified: CachyOS EAC CA is enrolled in UEFI DB."
  else
    die "CachyOS EAC CA was NOT found in 'sbctl list-enrolled-keys'!"
  fi
}

# ------------------------------------------------------------------------------
# Step 4: Sign user's normal boot chain (GRUB std/removable, UKIs, kernels, etc.)
# ------------------------------------------------------------------------------
sign_user_boot_files() {
  local esp="$1"
  info "Signing your normal Arch kernels, UKIs, and bootloaders so regular Arch works with Secure Boot..."

  # 1. Detect standard GRUB (EFI/<id>/grubx64.efi)
  local grub_efi=""
  if sudo test -d /boot/grub; then
    grub_efi=$(sudo find "$esp/EFI" -maxdepth 2 -type f -iname 'grubx64.efi' 2>/dev/null | head -n1 || true)
  fi
  if [[ -n "$grub_efi" ]]; then
    warn "GRUB detected ($grub_efi). Secure Boot requires '--modules=tpm --disable-shim-lock'."
    if confirm "Reinstall GRUB EFI binary with '--modules=tpm --disable-shim-lock' to $esp now?"; then
      local grub_id
      grub_id=$(basename "$(dirname "$grub_efi")")
      sudo grub-install --target=x86_64-efi --efi-directory="$esp" --bootloader-id="$grub_id" --modules=tpm --disable-shim-lock
    fi
  fi

  # 2. Detect removable GRUB (EFI/BOOT/BOOTX64.EFI) — prevents shim_lock grub rescue>
  if sudo test -d /boot/grub && is_grub_binary "$esp/EFI/BOOT/BOOTX64.EFI"; then
    warn "Removable GRUB detected at $esp/EFI/BOOT/BOOTX64.EFI!"
    warn "Without '--modules=tpm --disable-shim-lock', Secure Boot will drop into 'grub rescue>'."
    if confirm "Reinstall removable GRUB with '--removable --modules=tpm --disable-shim-lock' to $esp now?"; then
      sudo grub-install --target=x86_64-efi --efi-directory="$esp" --removable --modules=tpm --disable-shim-lock
    fi
  fi

  local candidates=()
  local f

  while IFS= read -r f; do
    [[ -n "$f" ]] && candidates+=("$f")
  done < <(sudo find /boot -maxdepth 1 -type f -name 'vmlinuz-*' ! -name '*cachyos-eac*' 2>/dev/null | sort -u || true)

  while IFS= read -r f; do
    [[ -n "$f" ]] && candidates+=("$f")
  done < <(sudo find "$esp/EFI/Linux" /boot/EFI/Linux -maxdepth 2 -type f -name '*.efi' 2>/dev/null | sort -u || true)

  while IFS= read -r f; do
    [[ -n "$f" ]] && candidates+=("$f")
  done < <(sudo find "$esp/EFI" -maxdepth 3 -type f \( -iname 'grubx64.efi' -o -iname 'limine*.efi' -o -iname 'refind_x64.efi' -o -iname 'systemd-bootx64.efi' -o -iname 'BOOTX64.EFI' \) 2>/dev/null | sort -u || true)

  local signed_count=0
  for f in "${candidates[@]}"; do
    sudo test -f "$f" || continue
    if [[ "$f" == *cachyos-eac* ]] || is_signed_by_cachyos "$f"; then
      info "Skipping CachyOS-signed file: $f"
      continue
    fi
    info "Signing: $f"
    sudo sbctl sign -s "$f"
    signed_count=$((signed_count + 1))
  done

  if [[ "$signed_count" -eq 0 ]]; then
    warn "No user kernels/UKIs/bootloaders found to sign automatically. Check 'sudo sbctl verify'."
  else
    ok "Signed $signed_count user boot file(s) with your sbctl key."
  fi
}

# ------------------------------------------------------------------------------
# Step 5: Deploy CachyOS-signed systemd-boot + EAC loader entry + UEFI BootEntry
# ------------------------------------------------------------------------------
build_eac_cmdline() {
  local raw token
  local out=()
  raw=$(cat /proc/cmdline)

  for token in $raw; do
    case "$token" in
      BOOT_IMAGE=*|initrd=*|lockdown=*|lsm=*|iommu.passthrough=*|intel_iommu=*|module.sig_enforce=*|sysctl.kernel.kexec_load_disabled=*)
        continue
        ;;
      *)
        out+=("$token")
        ;;
    esac
  done

  out+=(
    "lockdown=integrity"
    "lsm=landlock,lockdown,yama,integrity,bpf"
    "iommu.passthrough=0"
    "module.sig_enforce=1"
    "sysctl.kernel.kexec_load_disabled=1"
  )

  if grep -qi 'GenuineIntel' /proc/cpuinfo || [[ -e /sys/firmware/acpi/tables/DMAR ]]; then
    out+=("intel_iommu=on")
  fi

  echo "${out[*]}"
}

setup_eac_esp_and_boot_entry() {
  local esp="$1"
  local target_loader="$esp/EFI/cachyos-eac/systemd-bootx64.efi"

  info "Installing CachyOS-signed systemd-boot to $target_loader..."
  sudo install -Dm644 "$SDBOOT_SIGNED" "$target_loader"
  is_signed_by_cachyos "$target_loader" || die "Signature verification failed on $target_loader!"

  local linux_rel initrd_rel
  if [[ "$esp" == "/boot" ]]; then
    linux_rel="/vmlinuz-linux-cachyos-eac"
    initrd_rel="/initramfs-linux-cachyos-eac.img"
  else
    local mid
    mid=$(get_machine_id)
    local dest_dir="$esp/$mid/linux-cachyos-eac"
    info "ESP is at $esp (separate from /boot). Copying EAC kernel & initramfs to $dest_dir..."
    sudo install -Dm644 /boot/vmlinuz-linux-cachyos-eac "$dest_dir/vmlinuz"
    sudo install -Dm644 /boot/initramfs-linux-cachyos-eac.img "$dest_dir/initramfs.img"
    linux_rel="/$mid/linux-cachyos-eac/vmlinuz"
    initrd_rel="/$mid/linux-cachyos-eac/initramfs.img"

    info "Installing pacman hook to keep $dest_dir synced on updates..."
    cat <<EOF | sudo tee "$EAC_SYNC_BIN" >/dev/null
#!/usr/bin/env bash
set -euo pipefail
if [[ -f /boot/vmlinuz-linux-cachyos-eac ]]; then
  install -Dm644 /boot/vmlinuz-linux-cachyos-eac "$dest_dir/vmlinuz"
fi
if [[ -f /boot/initramfs-linux-cachyos-eac.img ]]; then
  install -Dm644 /boot/initramfs-linux-cachyos-eac.img "$dest_dir/initramfs.img"
fi
if [[ -f "$SDBOOT_SIGNED" ]]; then
  install -Dm644 "$SDBOOT_SIGNED" "$target_loader"
fi
EOF
    sudo chmod +x "$EAC_SYNC_BIN"

    sudo mkdir -p /etc/pacman.d/hooks
    cat <<EOF | sudo tee "$EAC_SYNC_HOOK" >/dev/null
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = linux-cachyos-eac
Target = linux-cachyos-eac-nvidia-open
Target = linux-cachyos-eac-nvidia-580xx
Target = systemd-boot-cachyos-signed

[Action]
Description = Syncing CachyOS EAC kernel, initramfs, and signed systemd-boot to $esp...
When = PostTransaction
Exec = $EAC_SYNC_BIN
EOF
  fi

  sudo mkdir -p "$esp/loader/entries"
  if ! sudo test -f "$esp/loader/loader.conf"; then
    info "Creating minimal $esp/loader/loader.conf..."
    cat <<EOF | sudo tee "$esp/loader/loader.conf" >/dev/null
default $EAC_ENTRY_ID
timeout 3
console-mode keep
editor no
EOF
  fi

  local ucode_line=""
  if ! grep -qE '^HOOKS=.*microcode' /etc/mkinitcpio.conf 2>/dev/null; then
    if sudo test -f "$esp/intel-ucode.img"; then
      ucode_line="initrd  /intel-ucode.img"
    elif sudo test -f "$esp/amd-ucode.img"; then
      ucode_line="initrd  /amd-ucode.img"
    fi
  fi

  local cmdline
  cmdline=$(build_eac_cmdline)
  info "Writing $esp/loader/entries/$EAC_ENTRY_ID..."
  {
    echo "title   CachyOS (EAC)"
    echo "linux   $linux_rel"
    if [[ -n "$ucode_line" ]]; then
      echo "$ucode_line"
    fi
    echo "initrd  $initrd_rel"
    echo "options $cmdline"
  } | sudo tee "$esp/loader/entries/$EAC_ENTRY_ID" >/dev/null

  local existing_num
  existing_num=$(find_eac_bootnum)
  if [[ -n "$existing_num" ]]; then
    ok "UEFI boot entry already exists: Boot${existing_num} ($EAC_LABEL)"
  else
    local dev disk part old_order new_num
    dev=$(findmnt -no SOURCE --target "$esp")
    dev="${dev%%\[*}"
    disk="/dev/$(lsblk -no PKNAME "$dev")"
    part=$(cat "/sys/class/block/$(basename "$dev")/partition")
    old_order=$(sudo efibootmgr | sed -n 's/^BootOrder: //p' || true)

    info "Creating UEFI boot entry '$EAC_LABEL' on ${disk} part ${part}..."
    sudo efibootmgr --create \
      --disk "$disk" \
      --part "$part" \
      --label "$EAC_LABEL" \
      --loader "$EAC_LOADER_REL" >/dev/null

    new_num=$(find_eac_bootnum)
    if [[ -n "$old_order" && -n "$new_num" ]]; then
      sudo efibootmgr --bootorder "${old_order},${new_num}" >/dev/null
      ok "Created Boot${new_num} ($EAC_LABEL) and preserved your default BootOrder."
    else
      ok "Created UEFI boot entry ($EAC_LABEL)."
    fi
  fi
}

# ------------------------------------------------------------------------------
# Step 6: Install standalone Easy Anti-Cheat Linux systemd service
# ------------------------------------------------------------------------------
install_eac_service() {
  if [[ "$SKIP_EAC_SERVICE" -eq 1 ]]; then
    return 0
  fi

  if systemctl list-unit-files 2>/dev/null | grep -qiE 'easyanticheat|eac_service'; then
    ok "Easy Anti-Cheat systemd service is already installed."
    return 0
  fi

  local bin=""
  local candidate
  for candidate in "$HOME/Downloads/easyanticheat_eos_setup" "$HOME/Загрузки/easyanticheat_eos_setup"; do
    if [[ -f "$candidate" ]]; then
      bin="$candidate"
      break
    fi
  done

  local tmpbin=""
  if [[ -z "$bin" ]]; then
    if confirm "Download and install official Easy Anti-Cheat Linux service (standalone)?"; then
      tmpbin=$(mktemp)
      curl -fL -o "$tmpbin" "$EAC_SERVICE_URL"
      chmod +x "$tmpbin"
      bin="$tmpbin"
    else
      info "Skipping EAC standalone service install."
      return 0
    fi
  else
    chmod +x "$bin"
  fi

  info "Running: sudo $bin install standalone"
  sudo "$bin" install standalone || warn "EAC service installer exited with non-zero status (check ~/.cache/com.epicgames.easyanticheat/service.log)."
  if [[ -n "$tmpbin" ]]; then
    rm -f "$tmpbin"
  fi
}

# ------------------------------------------------------------------------------
# Actions: --boot / --status / --uninstall
# ------------------------------------------------------------------------------
action_boot() {
  local bootnum
  bootnum=$(find_eac_bootnum)
  [[ -n "$bootnum" ]] || die "UEFI boot entry '$EAC_LABEL' not found. Run './arch-eac-setup.sh --install' first."

  info "Setting systemd-boot oneshot to $EAC_ENTRY_ID (if supported)..."
  sudo bootctl set-oneshot "$EAC_ENTRY_ID" 2>/dev/null || true

  info "Setting UEFI BootNext to Boot${bootnum} ($EAC_LABEL)..."
  sudo efibootmgr --bootnext "$bootnum" >/dev/null
  ok "Next reboot will boot into CachyOS EAC (Fortnite). The reboot after that returns to normal Arch."

  if confirm "Reboot into CachyOS EAC now?"; then
    systemctl reboot
  fi
}

action_status() {
  if command -v eac-status >/dev/null 2>&1; then
    sudo eac-status || true
  else
    run_diagnostics
  fi
}

action_uninstall() {
  local esp
  esp=$(detect_esp) || die "Could not detect ESP."

  warn "This will remove the CachyOS EAC UEFI boot entry, loader entry, and sync hooks."
  confirm "Proceed with uninstall?" || exit 0

  local bootnum
  while true; do
    bootnum=$(find_eac_bootnum)
    [[ -z "$bootnum" ]] && break
    info "Removing UEFI Boot${bootnum}..."
    sudo efibootmgr --bootnum "$bootnum" --delete-bootnum >/dev/null
  done

  sudo rm -rf "$esp/EFI/cachyos-eac"
  sudo rm -f "$esp/loader/entries/$EAC_ENTRY_ID"
  sudo rm -f "$EAC_SYNC_HOOK" "$EAC_SYNC_BIN"

  if [[ "$esp" != "/boot" ]]; then
    local mid
    mid=$(get_machine_id)
    sudo rm -rf "$esp/$mid/linux-cachyos-eac"
  fi

  ok "Cleaned up EAC boot entry and files."
  info "If you also want to remove the packages, run:"
  echo "  sudo pacman -Rns linux-cachyos-eac systemd-boot-cachyos-signed cachyos-eac-signing-key"
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --install)      ACTION="install" ;;
    --check)        ACTION="check" ;;
    --boot)         ACTION="boot" ;;
    --status)       ACTION="status" ;;
    --uninstall)    ACTION="uninstall" ;;
    -y|--yes)       AUTO_YES=1 ;;
    --skip-service) SKIP_EAC_SERVICE=1 ;;
    -h|--help)      usage; exit 0 ;;
    *)              die "Unknown argument: $1 (use --help)" ;;
  esac
  shift
done

require_non_root

case "$ACTION" in
  check)     run_diagnostics ;;
  boot)      action_boot ;;
  status)    action_status ;;
  uninstall) action_uninstall ;;
  install)
    run_diagnostics
    warn "IMPORTANT: Back up your Windows BitLocker recovery key (if dual-booting) or LUKS passphrase before enrolling Secure Boot keys!"
    confirm "Continue with EAC Linux v2 setup?" || exit 0

    ESP=$(detect_esp) || die "Could not find EFI System Partition."

    ensure_cachyos_repo
    install_packages
    protect_cachyos_signatures
    setup_secure_boot_keys
    sign_user_boot_files "$ESP"
    setup_eac_esp_and_boot_entry "$ESP"
    install_eac_service

    echo ""
    echo "================================================================"
    ok "Setup complete!"
    echo "================================================================"
    if sudo sbctl status 2>/dev/null | grep -qi "Secure Boot.*Disabled"; then
      warn "NEXT STEP: Reboot into UEFI/BIOS and ENABLE Secure Boot!"
      echo "  After enabling Secure Boot, boot into Arch and run:"
      echo "    ./arch-eac-setup.sh --boot     # one-time reboot into EAC kernel"
      echo "    ./arch-eac-setup.sh --status   # verify all checks pass"
      echo ""
      if confirm "Reboot into UEFI/BIOS now to enable Secure Boot?"; then
        systemctl reboot --firmware-setup
      fi
    else
      info "Secure Boot is already enabled! Run './arch-eac-setup.sh --boot' to boot into EAC mode."
    fi
    ;;
esac
