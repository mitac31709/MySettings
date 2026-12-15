# PLACEHOLDER — replaced by `nixos-generate-config` on bare metal.
# Do not trust the device paths below beyond the first install; regenerate
# this file on the target machine (keeping `vmd` in initrd and Btrfs
# `compress=zstd,noatime` mount options for the 128 GB SSD).
#
# Audited disks (Windows 11 `GALLERIA_MITAC`):
#   Disk 0  SOLIDIGM 1TB NVMe            Windows 11 `C:` (untouched; dual-boot)
#   Disk 1  TOSHIBA DT02ABA400 4TB HDD   Windows `D:` (NTFS, data)
#   Disk 2  WD_BLACK SN770 2TB NVMe      Windows `E:` (NTFS, games & AI models)
#   Disk 3  SUNEAST SE800 NVME 128GB     NixOS install target
#                                        (NVMe Serial: HG202308201615,
#                                         EUI/WWN: eui.2c3ebffff000064f,
#                                         Windows iaStorVD: 2C3E_BFFF_F000_064F.)
#                                        Recommended layout: 1 GiB FAT32 ESP
#                                        (`NIXOS-ESP`) + ~118 GiB Btrfs (`nixos`)
#   Disk 4  BUFFALO HD-LCU3 3TB USB HDD  Windows `F:` (NTFS, USB-attached)
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:

{
  imports = [ (modulesPath + "/installer/scan/not-detected.nix") ];

  # `vmd` is essential: Intel RST VMD (8086:A77F / 09AB) hides the NVMe
  # drives (SUNEAST SE800, SN770, SOLIDIGM) behind the VMD controller until
  # it is loaded.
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

  # Btrfs subvolumes with fast zstd:1 compression (~30-40% savings on `/nix/store`,
  # matching chromebook & README.md) and async discard for the 128 GB SUNEAST SE800.
  # Using btrfs also auto-enables `services.btrfs.autoScrub` + `compsize` in core.
  fileSystems."/" = lib.mkDefault {
    device = "/dev/disk/by-label/nixos";
    fsType = "btrfs";
    options = [
      "subvol=@"
      "compress=zstd:1"
      "noatime"
      "discard=async"
      "space_cache=v2"
    ];
  };

  fileSystems."/home" = lib.mkDefault {
    device = "/dev/disk/by-label/nixos";
    fsType = "btrfs";
    options = [
      "subvol=@home"
      "compress=zstd:1"
      "noatime"
      "discard=async"
      "space_cache=v2"
    ];
  };

  fileSystems."/nix" = lib.mkDefault {
    device = "/dev/disk/by-label/nixos";
    fsType = "btrfs";
    options = [
      "subvol=@nix"
      "compress=zstd:1"
      "noatime"
      "discard=async"
      "space_cache=v2"
    ];
  };

  fileSystems."/var/log" = lib.mkDefault {
    device = "/dev/disk/by-label/nixos";
    fsType = "btrfs";
    options = [
      "subvol=@var-log"
      "compress=zstd:1"
      "noatime"
      "discard=async"
      "space_cache=v2"
    ];
  };

  fileSystems."/boot" = lib.mkDefault {
    device = "/dev/disk/by-label/NIXOS-ESP";
    fsType = "vfat";
    options = [
      "fmask=0077"
      "dmask=0077"
    ];
  };

  # Windows NTFS data drives (uncomment after `blkid` confirms NTFS UUIDs,
  # which are 16-hex-digit strings without hyphens; disable Windows Fast Startup
  # / hibernation first and always keep `nofail` + `windows_names` + `iocharset=utf8`
  # so a dirty/unplugged drive never blocks boot or creates Windows-invalid names):
  #
  # fileSystems."/mnt/data-d" = {
  #   device = "/dev/disk/by-uuid/<D-NTFS-UUID>"; # D: TOSHIBA DT02ABA400 4TB HDD
  #   fsType = "ntfs3";
  #   options = [ "nofail" "windows_names" "iocharset=utf8" "uid=1000" "gid=100" "umask=022" "noatime" "prealloc" ];
  # };
  #
  # fileSystems."/mnt/games-ai" = {
  #   device = "/dev/disk/by-uuid/<E-NTFS-UUID>"; # E: WD_BLACK SN770 2TB NVMe
  #   fsType = "ntfs3";
  #   options = [ "nofail" "windows_names" "iocharset=utf8" "uid=1000" "gid=100" "umask=022" "noatime" ];
  # };
  #
  # fileSystems."/mnt/backup-f" = {
  #   device = "/dev/disk/by-uuid/<F-NTFS-UUID>"; # F: BUFFALO HD-LCU3 3TB USB HDD
  #   fsType = "ntfs3";
  #   options = [
  #     "nofail" "windows_names" "iocharset=utf8" "uid=1000" "gid=100" "umask=022" "noatime"
  #     "x-systemd.automount" "x-systemd.idle-timeout=5min" "x-systemd.device-timeout=10s"
  #   ];
  # };

  swapDevices = lib.mkDefault [ ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
}
