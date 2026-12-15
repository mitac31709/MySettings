#!/usr/bin/env bash
# Bare-metal NixOS installer for GALLERIA (host `.#galleria`) onto Disk 3:
#   SUNEAST SE800 NVME 128GB (Serial: 2C3E_BFFF_F000_064F.)
#
# Run from a NixOS Live USB (UEFI boot) as root:
#   sudo bash scripts/install-galleria-nixos.sh [--dry-run] [--no-install]
#
# What this script does:
#   1. Verifies bare-metal Linux + UEFI (refuses WSL / BIOS / mounted root disk).
#   2. Locates Disk 3 exclusively by NVMe serial (`2C3E_BFFF_F000_064F`) and size,
#      leaving Disk 0 (Windows 11) and data drives (D:/E:/F:) untouched.
#   3. Creates GPT: 1 GiB FAT32 ESP (`NIXOS-ESP`) + remaining Btrfs (`nixos`)
#      with subvolumes `@`, `@home`, `@nix`, `@var-log` (`compress=zstd:1`).
#   4. Sets Btrfs NOCOW (`chattr +C`) on `/mnt/var/lib/docker` and
#      `/mnt/var/lib/libvirt/images`.
#   5. Generates real UUIDs into `hosts/galleria/hardware-configuration.nix`
#      (guaranteeing `vmd` in initrd and Btrfs subvolume options).
#   6. Runs `nixos-install --root /mnt --flake <repo>#galleria`, which also
#      auto-generates Limine Secure Boot keys under `/mnt/var/lib/sbctl/keys`,
#      signs Limine `BOOTX64.EFI`, and enrolls `limine.conf` BLAKE2B checksums.
#   7. Prints the 3-step UEFI Secure Boot key enrollment procedure (`sbctl`)
#      that keeps Windows 11 + Riot Vanguard working on Disk 0.

set -euo pipefail

EXPECTED_SERIAL="2C3E_BFFF_F000_064F"
DRY_RUN=0
DO_INSTALL=1

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --no-install) DO_INSTALL=0 ;;
    -h|--help)
      sed -n '2,25p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '==> %s\n' "$*"
}

# 1) Bare-metal Linux + UEFI safety checks.
if grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
  die "WSL environment detected. Boot a bare-metal NixOS Live USB to install onto Disk 3."
fi

if [[ "$DRY_RUN" -eq 0 && "$(id -u)" -ne 0 ]]; then
  die "Run as root (sudo bash $0)."
fi

if [[ ! -d /sys/firmware/efi ]]; then
  die "/sys/firmware/efi not found. Boot the NixOS Live USB in UEFI mode (not Legacy/CSM)."
fi

for cmd in lsblk parted mkfs.fat mkfs.btrfs btrfs mount umount chattr nixos-generate-config nixos-install git; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    if [[ "$DRY_RUN" -eq 1 && "$cmd" == nixos-* ]]; then
      continue
    fi
    die "Required command not found: $cmd"
  fi
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
[[ -f "$REPO_DIR/flake.nix" ]] || die "flake.nix not found in $REPO_DIR"

# 2) Locate Disk 3 strictly by serial + model + size (~128GB).
info "Scanning block devices..."
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,FSTYPE,MOUNTPOINTS
echo

# Reliable key=value parsing with lsblk -P (handles spaces in MODEL).
TARGET_DISK=""
while IFS= read -r line; do
  NAME="" SIZE="" MODEL="" SERIAL="" TYPE=""
  eval "$line"
  [[ "${TYPE:-}" == "disk" ]] || continue
  serial_norm="${SERIAL%.}"
  if [[ "$serial_norm" == "$EXPECTED_SERIAL" ]]; then
    TARGET_DISK="$NAME"
    TARGET_SIZE_BYTES="$SIZE"
    TARGET_MODEL="$MODEL"
    TARGET_SERIAL="$SERIAL"
    break
  fi
done < <(lsblk -dpbP -o NAME,SIZE,MODEL,SERIAL,TYPE)

if [[ -z "$TARGET_DISK" ]]; then
  die "Could not find SUNEAST SE800 NVMe with serial '$EXPECTED_SERIAL'.
Check Intel VMD / BIOS settings (is 'vmd' module loaded? Try: sudo modprobe vmd)."
fi

# Verify size is within 100 GiB .. 140 GiB (guards against wrong disk).
MIN_BYTES=$((100 * 1024 * 1024 * 1024))
MAX_BYTES=$((140 * 1024 * 1024 * 1024))
if (( TARGET_SIZE_BYTES < MIN_BYTES || TARGET_SIZE_BYTES > MAX_BYTES )); then
  die "Matched disk $TARGET_DISK has unexpected size ${TARGET_SIZE_BYTES} bytes (expected ~128 GB)."
fi

# Verify nothing on TARGET_DISK is currently mounted as / or /nix.
if lsblk -n -o MOUNTPOINTS "$TARGET_DISK" | grep -qE '^/(nix|boot)?$'; then
  die "Refusing to wipe $TARGET_DISK because one of its partitions is currently mounted as /, /boot, or /nix."
fi

case "$TARGET_DISK" in
  /dev/nvme*|/dev/mmcblk*)
    PART_ESP="${TARGET_DISK}p1"
    PART_ROOT="${TARGET_DISK}p2"
    ;;
  *)
    PART_ESP="${TARGET_DISK}1"
    PART_ROOT="${TARGET_DISK}2"
    ;;
esac

echo "=================================================================="
echo "  TARGET DISK : $TARGET_DISK"
echo "  MODEL       : $TARGET_MODEL"
echo "  SERIAL      : $TARGET_SERIAL"
echo "  SIZE        : $((TARGET_SIZE_BYTES / 1024 / 1024 / 1024)) GiB"
echo "  PARTITIONS  : $PART_ESP (1 GiB FAT32 ESP 'NIXOS-ESP')"
echo "                $PART_ROOT (Btrfs 'nixos': @, @home, @nix, @var-log)"
echo "  FLAKE       : ${REPO_DIR}#galleria"
echo "=================================================================="
echo

if [[ "$DRY_RUN" -eq 1 ]]; then
  info "--dry-run complete. No disk changes were made."
  exit 0
fi

read -r -p "ALL DATA on $TARGET_DISK ($TARGET_MODEL) will be ERASED. Type 'INSTALL-SUNEAST-SE800' to continue: " confirm
[[ "$confirm" == "INSTALL-SUNEAST-SE800" ]] || die "Aborted by user."

# Unmount any existing mounts on /mnt or target disk partitions.
umount -R /mnt 2>/dev/null || true
while IFS= read -r mp; do
  [[ -n "$mp" ]] && umount "$mp" 2>/dev/null || true
done < <(lsblk -nr -o MOUNTPOINT "$TARGET_DISK")

# 3) Partition & format Disk 3.
info "Partitioning $TARGET_DISK (GPT: 1 GiB ESP + Btrfs root)..."
wipefs -af "$TARGET_DISK"
parted -s "$TARGET_DISK" -- mklabel gpt
parted -s "$TARGET_DISK" -- mkpart ESP fat32 1MiB 1025MiB
parted -s "$TARGET_DISK" -- set 1 esp on
parted -s "$TARGET_DISK" -- mkpart nixos btrfs 1025MiB 100%
partprobe "$TARGET_DISK"
udevadm settle

info "Formatting $PART_ESP (FAT32) and $PART_ROOT (Btrfs)..."
mkfs.fat -F 32 -n NIXOS-ESP "$PART_ESP"
mkfs.btrfs -f -L nixos "$PART_ROOT"

# 4) Create Btrfs subvolumes & mount hierarchy.
BTRFS_OPTS="compress=zstd:1,noatime,discard=async,space_cache=v2"
info "Creating Btrfs subvolumes (@, @home, @nix, @var-log)..."
mount "$PART_ROOT" /mnt
btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
btrfs subvolume create /mnt/@nix
btrfs subvolume create /mnt/@var-log
umount /mnt

info "Mounting subvolumes and ESP onto /mnt..."
mount -o "subvol=@,${BTRFS_OPTS}" "$PART_ROOT" /mnt
mkdir -p /mnt/home /mnt/nix /mnt/var/log /mnt/boot
mount -o "subvol=@home,${BTRFS_OPTS}" "$PART_ROOT" /mnt/home
mount -o "subvol=@nix,${BTRFS_OPTS}" "$PART_ROOT" /mnt/nix
mount -o "subvol=@var-log,${BTRFS_OPTS}" "$PART_ROOT" /mnt/var/log
mount -o "umask=0077" "$PART_ESP" /mnt/boot

# Disable Btrfs CoW on heavy mutable VM / container directories before first writes.
info "Setting Btrfs NOCOW (+C) on /mnt/var/lib/docker and /mnt/var/lib/libvirt/images..."
mkdir -p /mnt/var/lib/docker /mnt/var/lib/libvirt/images
chattr +C /mnt/var/lib/docker /mnt/var/lib/libvirt/images

# 5) Generate real hardware-configuration.nix with UUIDs + VMD + Btrfs options.
ESP_UUID="$(blkid -s UUID -o value "$PART_ESP")"
ROOT_UUID="$(blkid -s UUID -o value "$PART_ROOT")"
[[ -n "$ESP_UUID" && -n "$ROOT_UUID" ]] || die "Failed to read filesystem UUIDs."

HW_FILE="$REPO_DIR/hosts/galleria/hardware-configuration.nix"
info "Updating $HW_FILE with real UUIDs (ROOT=$ROOT_UUID, ESP=$ESP_UUID)..."

# Capture detected kernel modules from nixos-generate-config to ensure nothing is missed.
DETECTED_HW="$(nixos-generate-config --root /mnt --show-hardware-config)"
echo "$DETECTED_HW" > /tmp/galleria-detected-hardware.nix
info "Saved raw nixos-generate-config output to /tmp/galleria-detected-hardware.nix for reference."

cat > "$HW_FILE" <<EOF
# Hardware configuration for GALLERIA (Disk 3: SUNEAST SE800 NVME 128GB).
# Generated by scripts/install-galleria-nixos.sh from real partition UUIDs.
{
  config,
  lib,
  modulesPath,
  ...
}:

let
  btrfsOptions = [
    "compress=zstd:1"
    "noatime"
    "discard=async"
    "space_cache=v2"
  ];
in
{
  imports = [
    (modulesPath + "/installer/scan/not-detected.nix")
  ];

  # Intel RST VMD (vmd) is required in initrd on ASUS PRIME B760M-AJ D4 when VMD is enabled.
  boot.initrd.availableKernelModules = [
    "vmd"
    "xhci_pci"
    "ahci"
    "nvme"
    "usbhid"
    "usb_storage"
    "sd_mod"
  ];
  boot.initrd.kernelModules = [ ];
  boot.kernelModules = [ "kvm-intel" ];
  boot.extraModulePackages = [ ];

  fileSystems."/" = {
    device = "/dev/disk/by-uuid/${ROOT_UUID}";
    fsType = "btrfs";
    options = [ "subvol=@" ] ++ btrfsOptions;
  };

  fileSystems."/home" = {
    device = "/dev/disk/by-uuid/${ROOT_UUID}";
    fsType = "btrfs";
    options = [ "subvol=@home" ] ++ btrfsOptions;
  };

  fileSystems."/nix" = {
    device = "/dev/disk/by-uuid/${ROOT_UUID}";
    fsType = "btrfs";
    options = [ "subvol=@nix" ] ++ btrfsOptions;
  };

  fileSystems."/var/log" = {
    device = "/dev/disk/by-uuid/${ROOT_UUID}";
    fsType = "btrfs";
    options = [ "subvol=@var-log" ] ++ btrfsOptions;
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-uuid/${ESP_UUID}";
    fsType = "vfat";
    options = [
      "fmask=0077"
      "dmask=0077"
    ];
  };

  # Optional NTFS data mounts (D: / E: / F:) — fill UUIDs from \`lsblk -f\`
  # after disabling Windows Fast Startup (\`powercfg /hibernate off\`).
  # fileSystems."/mnt/data-d" = {
  #   device = "/dev/disk/by-uuid/<D-UUID>";
  #   fsType = "ntfs3";
  #   options = [ "uid=1000" "gid=100" "umask=022" "noatime" "nofail" "windows_names" "iocharset=utf8" "prealloc" ];
  # };
  # fileSystems."/mnt/games-ai" = {
  #   device = "/dev/disk/by-uuid/<E-UUID>";
  #   fsType = "ntfs3";
  #   options = [ "uid=1000" "gid=100" "umask=022" "noatime" "nofail" "windows_names" "iocharset=utf8" ];
  # };
  # fileSystems."/mnt/backup-f" = {
  #   device = "/dev/disk/by-uuid/<F-UUID>";
  #   fsType = "ntfs3";
  #   options = [ "uid=1000" "gid=100" "umask=022" "noatime" "nofail" "windows_names" "iocharset=utf8" "x-systemd.automount" "x-systemd.idle-timeout=5min" ];
  # };

  swapDevices = [ ];

  networking.useDHCP = lib.mkDefault true;

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
}
EOF

# 6) Install NixOS (also generates Limine Secure Boot keys under /mnt/var/lib/sbctl/keys).
if [[ "$DO_INSTALL" -eq 1 ]]; then
  info "Installing NixOS flake ${REPO_DIR}#galleria to /mnt..."
  NIX_CONFIG="experimental-features = nix-command flakes" \
    nixos-install --root /mnt --flake "${REPO_DIR}#galleria"

  # Copy the repository into /mnt/home/mitac/MySettings so `rebuild` works immediately.
  if [[ ! -d /mnt/home/mitac/MySettings ]]; then
    info "Copying MySettings repository to /mnt/home/mitac/MySettings..."
    mkdir -p /mnt/home/mitac
    cp -a "$REPO_DIR" /mnt/home/mitac/MySettings
    chown -R 1000:100 /mnt/home/mitac/MySettings
  fi
fi

cat <<'NEXT'

======================================================================
  NixOS installation complete!
  Next steps (Password + UEFI Secure Boot enrollment):
======================================================================

1. Set user password before rebooting (if not already set):
     sudo nixos-enter --root /mnt -c 'passwd mitac'

2. Reboot into NixOS first (with Secure Boot OFF) and verify boot works:
     sudo reboot
   On first boot, check that Limine Secure Boot keys were auto-generated:
     sudo sbctl status
     sudo sbctl verify

3. Enable UEFI Secure Boot while preserving Windows 11 + Riot Vanguard:
   a) Reboot into ASUS PRIME B760M-AJ D4 UEFI BIOS (Del / F2):
        Boot -> Secure Boot -> OS Type: "Windows UEFI mode"
        Boot -> Secure Boot -> Key Management -> "Clear Secure Boot Keys"
        (This puts UEFI into Setup Mode without breaking anything yet.)
      Save & Exit -> Boot into NixOS.
   b) Inside NixOS, enroll your custom keys + Microsoft + ASUS firmware keys:
        sudo sbctl enroll-keys --microsoft --firmware-builtin
        sudo rebuild galleria
        sudo sbctl verify
      (The `--microsoft --firmware-builtin` flags are ESSENTIAL so Windows 11,
       Riot Vanguard, and PCIe/RTX 4070 SUPER Option ROMs continue to boot!)
   c) Reboot into UEFI BIOS -> verify Secure Boot State is Enabled/User Mode,
      then boot both NixOS and Windows 11 to confirm dual-boot works.
      In NixOS, verify:
        sudo sbctl status   # Secure Boot: Enabled, Setup Mode: Disabled
======================================================================
NEXT
