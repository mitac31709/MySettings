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
#                                        (Serial: 2C3E_BFFF_F000_064F.)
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

  # Btrfs with zstd compression saves ~30-40% on `/nix/store` (essential on
  # the 128 GB SUNEAST SE800) and automatically enables `services.btrfs.autoScrub`
  # + `compsize` via `modules/nixos/core/default.nix`.
  fileSystems."/" = lib.mkDefault {
    device = "/dev/disk/by-label/nixos";
    fsType = "btrfs";
    options = [
      "compress=zstd"
      "noatime"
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

  # Windows NTFS data drives (add after `blkid` confirms the labels/UUIDs;
  # `nofail` keeps a missing/unplugged USB drive from blocking boot):
  #
  # fileSystems."/mnt/d-data" = {
  #   device = "/dev/disk/by-label/<D-volume>";
  #   fsType = "ntfs3";
  #   options = [ "nofail" "uid=1000" "gid=100" ];
  # };
  #
  # fileSystems."/mnt/e-data" = {
  #   device = "/dev/disk/by-label/<E-volume>";
  #   fsType = "ntfs3";
  #   options = [ "nofail" "uid=1000" "gid=100" ];
  # };
  #
  # fileSystems."/mnt/f-data" = {
  #   device = "/dev/disk/by-label/<F-volume>";
  #   fsType = "ntfs3";
  #   options = [ "nofail" "uid=1000" "gid=100" ];
  # };

  swapDevices = lib.mkDefault [ ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware.cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
}
