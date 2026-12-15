#!/usr/bin/env bash
# Bare-metal NixOS installer for GALLERIA (host `.#galleria`) onto Disk 3:
#   SUNEAST SE800 NVME 128GB
#     NVMe Identify Serial : HG202308201615
#     NVMe EUI-64 / WWN    : eui.2c3ebffff000064f
#     Windows iaStorVD     : 2C3E_BFFF_F000_064F.
#
# Run from a NixOS Live USB (UEFI boot) as root:
#   sudo bash scripts/install-galleria-nixos.sh [--dry-run] [--no-install]
#
# Options:
#   --dry-run     Inspect and verify Disk 3 match without modifying any disk.
#   --no-install  WARNING: still partitions & formats Disk 3 and writes
#                 hosts/galleria/hardware-configuration.nix, skipping only
#                 `nixos-install`.
#
# What this script does:
#   1. Verifies bare-metal Linux + UEFI (refuses WSL / BIOS / mounted system disk).
#   2. Locates Disk 3 via jq-parsed lsblk JSON matching NVMe serial/WWN,
#      model (`SUNEAST`), and size (100-140 GiB), leaving Disk 0 (Windows 11)
#      and data drives (D:/E:/F:) untouched.
#   3. Creates GPT: 1 GiB FAT32 ESP (`NIXOS-ESP`) + remaining Btrfs (`nixos`)
#      with subvolumes `@`, `@home`, `@nix`, `@var-log` (`compress=zstd:1`).
#   4. Sets Btrfs NOCOW (`chattr +C`) on `/mnt/var/lib/docker` and
#      `/mnt/var/lib/libvirt/images`.
#   5. Merges `nixos-generate-config` detected initrd modules with `vmd` and
#      atomically updates `hosts/galleria/hardware-configuration.nix`.
#   6. Runs `nixos-install --root /mnt --flake <repo>#galleria`, which also
#      auto-generates Limine Secure Boot keys under `/mnt/var/lib/sbctl/keys`,
#      signs Limine `BOOTX64.EFI`, and enrolls `limine.conf` BLAKE2B checksums.
#   7. Prints the UEFI boot entry (`efibootmgr`), BitLocker check, and Secure
#      Boot enrollment steps that keep Windows 11 bootable on Disk 0.

set -euo pipefail

EXPECTED_SERIAL_NVME="HG202308201615"
EXPECTED_SERIAL_WIN="2C3E_BFFF_F000_064F"
EXPECTED_WWN="eui.2c3ebffff000064f"
EXPECTED_MODEL_SUBSTR="SUNEAST"
DRY_RUN=0
DO_INSTALL=1
MOUNTED_BY_SCRIPT=0
COMPLETED_OK=0
TARGET_DISK=""

usage() {
  sed -n '2,32p' "$0"
}

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --no-install) DO_INSTALL=0 ;;
    -h|--help)
      usage
      COMPLETED_OK=1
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

on_exit() {
  local rc=$?
  if [[ "$COMPLETED_OK" -eq 1 ]]; then
    return 0
  fi
  echo >&2
  printf 'ERROR: Installer did not complete (exit code %s).\n' "$rc" >&2
  if [[ "$MOUNTED_BY_SCRIPT" -eq 1 ]]; then
    echo "Cleaning up /mnt mounts..." >&2
    umount -R /mnt 2>/dev/null || true
  fi
  if [[ -n "$TARGET_DISK" ]]; then
    echo "Current partition state of $TARGET_DISK:" >&2
    lsblk -f "$TARGET_DISK" >&2 || true
  fi
}
trap on_exit EXIT

# Match Disk 3 safely from `lsblk --json -dpb -o NAME,SIZE,MODEL,SERIAL,WWN,TYPE`.
find_target_disk_json() {
  jq -r \
    --arg s_nvme "$EXPECTED_SERIAL_NVME" \
    --arg s_win "$EXPECTED_SERIAL_WIN" \
    --arg wwn "$EXPECTED_WWN" \
    --arg model_sub "$EXPECTED_MODEL_SUBSTR" \
    '
    .blockdevices[]?
    | select(.type == "disk")
    | (.serial // "" | gsub("^\\s+|\\s+$"; "") | sub("\\.$"; "") | ascii_upcase) as $sn
    | (.wwn // "" | gsub("^\\s+|\\s+$"; "") | ascii_downcase) as $w
    | (.model // "" | gsub("^\\s+|\\s+$"; "")) as $m
    | select(($sn == $s_nvme) or ($sn == $s_win) or ($w == $wwn))
    | select(($m | ascii_upcase) | contains($model_sub))
    | [.name, (.size | tostring), $m, (.serial // ""), (.wwn // "")]
    | @tsv
    '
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

for cmd in lsblk jq awk parted wipefs partprobe udevadm blkid mkfs.fat mkfs.btrfs btrfs mount umount mountpoint chattr nixos-generate-config nixos-install git; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    if [[ "$DRY_RUN" -eq 1 && "$cmd" != lsblk && "$cmd" != jq && "$cmd" != awk ]]; then
      continue
    fi
    die "Required command not found: $cmd"
  fi
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
[[ -f "$REPO_DIR/flake.nix" ]] || die "flake.nix not found in $REPO_DIR"

# 2) Locate Disk 3 strictly by serial/WWN + model + size (~128 GB).
info "Scanning block devices..."
lsblk -o NAME,SIZE,MODEL,SERIAL,WWN,TRAN,FSTYPE,MOUNTPOINTS
echo

mapfile -t MATCHED_ROWS < <(
  lsblk --json -dpb -o NAME,SIZE,MODEL,SERIAL,WWN,TYPE | find_target_disk_json
)

if ((${#MATCHED_ROWS[@]} == 0)); then
  die "Could not find SUNEAST SE800 NVMe (serial '$EXPECTED_SERIAL_NVME' / WWN '$EXPECTED_WWN').
Check Intel VMD / BIOS settings (is 'vmd' module loaded? Try: sudo modprobe vmd)."
fi

if ((${#MATCHED_ROWS[@]} > 1)); then
  printf 'Matched multiple candidate disks:\n' >&2
  printf '  %s\n' "${MATCHED_ROWS[@]}" >&2
  die "Refusing to proceed when more than one disk matches."
fi

IFS=$'\t' read -r TARGET_DISK TARGET_SIZE_BYTES TARGET_MODEL TARGET_SERIAL TARGET_WWN <<<"${MATCHED_ROWS[0]}"

# Verify size is within 100 GiB .. 140 GiB (guards against wrong disk).
MIN_BYTES=$((100 * 1024 * 1024 * 1024))
MAX_BYTES=$((140 * 1024 * 1024 * 1024))
if (( TARGET_SIZE_BYTES < MIN_BYTES || TARGET_SIZE_BYTES > MAX_BYTES )); then
  die "Matched disk $TARGET_DISK has unexpected size ${TARGET_SIZE_BYTES} bytes (expected ~128 GB)."
fi

# Verify nothing on TARGET_DISK is currently mounted as a live system mount.
mapfile -t ACTIVE_MOUNTS < <(lsblk -nr -o MOUNTPOINTS "$TARGET_DISK" | grep -v '^$' || true)
for mp in "${ACTIVE_MOUNTS[@]}"; do
  case "$mp" in
    /|/boot|/nix|/nix/store|/home|"[SWAP]")
      die "Refusing to wipe $TARGET_DISK because one of its partitions is active at '$mp'."
      ;;
  esac
done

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
echo "  SERIAL      : ${TARGET_SERIAL:-<none>}"
echo "  WWN         : ${TARGET_WWN:-<none>}"
echo "  SIZE        : $((TARGET_SIZE_BYTES / 1024 / 1024 / 1024)) GiB"
echo "  PARTITIONS  : $PART_ESP (1 GiB FAT32 ESP 'NIXOS-ESP')"
echo "                $PART_ROOT (Btrfs 'nixos': @, @home, @nix, @var-log)"
echo "  FLAKE       : ${REPO_DIR}#galleria"
if [[ "$DO_INSTALL" -eq 0 ]]; then
  echo "  MODE        : --no-install (WILL ERASE & FORMAT DISK 3; skips nixos-install)"
fi
echo "=================================================================="
echo

if [[ "$DRY_RUN" -eq 1 ]]; then
  info "--dry-run complete. No disk changes were made."
  COMPLETED_OK=1
  exit 0
fi

confirm=""
if ! read -r -p "ALL DATA on $TARGET_DISK ($TARGET_MODEL) will be ERASED. Type 'INSTALL-SUNEAST-SE800' to continue: " confirm; then
  die "Confirmation prompt aborted (stdin closed)."
fi
[[ "$confirm" == "INSTALL-SUNEAST-SE800" ]] || die "Aborted by user."

# Unmount any existing mounts on target disk partitions (deepest first).
if ((${#ACTIVE_MOUNTS[@]} > 0)); then
  while IFS= read -r mp; do
    [[ -n "$mp" ]] && umount "$mp"
  done < <(printf '%s\n' "${ACTIVE_MOUNTS[@]}" | sort -r)
fi
if mountpoint -q /mnt 2>/dev/null; then
  umount -R /mnt
fi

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
MOUNTED_BY_SCRIPT=1
mount "$PART_ROOT" /mnt
btrfs subvolume create /mnt/@
btrfs subvolume create /mnt/@home
btrfs subvolume create /mnt/@nix
btrfs subvolume create /mnt/@var-log
umount /mnt

info "Mounting subvolumes and ESP onto /mnt..."
mount -o "subvol=@,${BTRFS_OPTS}" "$PART_ROOT" /mnt
mkdir -p /mnt/home /mnt/nix /mnt/var/log /mnt/boot /mnt/root
mount -o "subvol=@home,${BTRFS_OPTS}" "$PART_ROOT" /mnt/home
mount -o "subvol=@nix,${BTRFS_OPTS}" "$PART_ROOT" /mnt/nix
mount -o "subvol=@var-log,${BTRFS_OPTS}" "$PART_ROOT" /mnt/var/log
mount -o "umask=0077" "$PART_ESP" /mnt/boot

# Disable Btrfs CoW on heavy mutable VM / container directories before first writes.
info "Setting Btrfs NOCOW (+C) on /mnt/var/lib/docker and /mnt/var/lib/libvirt/images..."
mkdir -p /mnt/var/lib/docker /mnt/var/lib/libvirt/images
chattr +C /mnt/var/lib/docker /mnt/var/lib/libvirt/images

# 5) Generate real hardware-configuration.nix with UUIDs + merged initrd modules + Btrfs options.
ESP_UUID="$(blkid -s UUID -o value "$PART_ESP")"
ROOT_UUID="$(blkid -s UUID -o value "$PART_ROOT")"
[[ -n "$ESP_UUID" && -n "$ROOT_UUID" ]] || die "Failed to read filesystem UUIDs."

HW_FILE="$REPO_DIR/hosts/galleria/hardware-configuration.nix"
info "Detecting hardware modules via nixos-generate-config..."
DETECTED_HW="$(nixos-generate-config --root /mnt --show-hardware-config)"
printf '%s\n' "$DETECTED_HW" >/mnt/root/galleria-detected-hardware.nix
info "Saved raw nixos-generate-config output to /mnt/root/galleria-detected-hardware.nix."

# Merge detected boot.initrd.availableKernelModules with guaranteed baseline modules.
mapfile -t MERGED_INITRD_MODS < <(
  {
    printf '%s\n' vmd xhci_pci ahci nvme usbhid usb_storage sd_mod
    printf '%s\n' "$DETECTED_HW" \
      | awk '/boot\.initrd\.availableKernelModules[[:space:]]*=/{in_blk=1} in_blk{print} in_blk && /\];/{in_blk=0}' \
      | grep -oE '"[A-Za-z0-9_-]+"' \
      | tr -d '"' || true
  } | awk '!seen[$0]++'
)

INITRD_MODS_NIX=""
for mod in "${MERGED_INITRD_MODS[@]}"; do
  INITRD_MODS_NIX+="    \"${mod}\""$'\n'
done

info "Atomically updating $HW_FILE with real UUIDs (ROOT=$ROOT_UUID, ESP=$ESP_UUID)..."
HW_TMP="$(mktemp "${HW_FILE}.tmp.XXXXXX")"
cat >"$HW_TMP" <<EOF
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
${INITRD_MODS_NIX}  ];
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

  # Optional NTFS data mounts (D: / E: / F:) — fill 16-hex-digit NTFS UUIDs from \`blkid\`
  # after confirming Windows Fast Startup / hibernation is off (\`powercfg /hibernate off\`).
  # fileSystems."/mnt/data-d" = {
  #   device = "/dev/disk/by-uuid/<D-NTFS-UUID>"; # D: TOSHIBA DT02ABA400 4TB HDD
  #   fsType = "ntfs3";
  #   options = [ "uid=1000" "gid=100" "umask=022" "noatime" "nofail" "windows_names" "iocharset=utf8" "prealloc" ];
  # };
  # fileSystems."/mnt/games-ai" = {
  #   device = "/dev/disk/by-uuid/<E-NTFS-UUID>"; # E: WD_BLACK SN770 2TB NVMe
  #   fsType = "ntfs3";
  #   options = [ "uid=1000" "gid=100" "umask=022" "noatime" "nofail" "windows_names" "iocharset=utf8" ];
  # };
  # fileSystems."/mnt/backup-f" = {
  #   device = "/dev/disk/by-uuid/<F-NTFS-UUID>"; # F: BUFFALO HD-LCU3 3TB USB HDD
  #   fsType = "ntfs3";
  #   options = [
  #     "uid=1000" "gid=100" "umask=022" "noatime" "nofail" "windows_names" "iocharset=utf8"
  #     "x-systemd.automount" "x-systemd.idle-timeout=5min" "x-systemd.device-timeout=10s"
  #   ];
  # };

  swapDevices = [ ];

  networking.useDHCP = lib.mkDefault true;

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
}
EOF
chmod 0644 "$HW_TMP"
mv -f "$HW_TMP" "$HW_FILE"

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

if [[ "$DO_INSTALL" -eq 0 ]]; then
  cat <<EOF

======================================================================
  Disk 3 preparation complete (--no-install; nixos-install skipped)
======================================================================
  Mounted at : /mnt (Btrfs @, @home, @nix, @var-log) + /mnt/boot ($PART_ESP)
  Updated    : $HW_FILE
  Next step  : Run nixos-install --root /mnt --flake "${REPO_DIR}#galleria"
======================================================================
EOF
  COMPLETED_OK=1
  exit 0
fi

cat <<EOF

======================================================================
  NixOS installation complete!
  Next steps (Password, UEFI Boot Entry, and Secure Boot):
======================================================================

1. Set user password before rebooting (if not already set):
     sudo nixos-enter --root /mnt -c 'passwd mitac'

2. Create a persistent UEFI NVRAM boot entry for Disk 3 (recommended because
   efiInstallAsRemovable = true does not register NVRAM automatically):
     sudo efibootmgr -c -d ${TARGET_DISK} -p 1 -L "NixOS (Limine)" -l '\EFI\BOOT\BOOTX64.EFI'

3. Commit the generated hosts/galleria/hardware-configuration.nix after first
   boot so real Disk 3 UUIDs are preserved in Git (~/MySettings).

4. First boot into NixOS (requires Secure Boot = Disabled OR Setup Mode):
   NOTE: Factory "Enabled + User Mode" (Microsoft PK) will reject the
   self-signed Limine BOOTX64.EFI until Step 5 enrolls your sbctl keys.
     sudo reboot
   On first boot, verify Limine Secure Boot keys were generated:
     sudo sbctl status
     sudo sbctl verify

5. Enable UEFI Secure Boot while preserving Windows 11 on Disk 0:
   a) Before changing UEFI keys, check BitLocker in Windows (\`manage-bde -status\`).
      If BitLocker is ever enabled on C:, back up the recovery key and run
      \`manage-bde -protectors -disable C:\` before modifying Secure Boot keys.
   b) Reboot into ASUS PRIME B760M-AJ D4 UEFI BIOS (Del / F2):
        Boot -> Secure Boot -> OS Type: "Windows UEFI mode"
        Boot -> Secure Boot -> Key Management -> "Clear Secure Boot Keys"
        (This puts UEFI into Setup Mode without touching Disk 0.)
      Save & Exit -> Boot into NixOS.
   c) Inside NixOS (as user mitac — do NOT prefix rebuild with sudo):
        sudo sbctl enroll-keys --microsoft --firmware-builtin
        rebuild galleria
        sudo sbctl verify
      (\`--microsoft --firmware-builtin\` keeps Windows 11 and PCIe/GPU
       Option ROMs bootable alongside signed NixOS.)
   d) Reboot into UEFI BIOS -> verify Secure Boot State is Enabled / User Mode,
      then test booting both NixOS and Windows 11 (via F8 / Boot Order).
      In NixOS, verify:
        sudo sbctl status   # Secure Boot: Enabled, Setup Mode: Disabled
======================================================================
EOF
COMPLETED_OK=1
