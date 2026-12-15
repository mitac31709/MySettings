# GALLERIA desktop (i5-14400F 10C/16T + RTX 4070 SUPER, 32 GiB RAM) host
# configuration; reproduces the Windows 11 desktop `GALLERIA_MITAC`.
# Installed on Disk 3 (`SUNEAST SE800 NVME 128GB`, Btrfs `compress=zstd:1`).
{ lib, pkgs, ... }:

{
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/desktop-nvidia.nix
    ../../modules/nixos/hardware/galleria
  ];

  # Matches the Tailscale node name and the lan-mouse authorizedFingerprints
  # identity, so existing peer configs keep resolving this host unchanged.
  networking.hostName = "galleria-mitac";

  # Limine Secure Boot (native nixpkgs integration via sbctl) + 128 GB SSD cap:
  # - `autoGenerateKeys` creates `/var/lib/sbctl` on first install so `nixos-install`
  #   never fails before BIOS Setup Mode; after first boot in Setup Mode, run
  #   `sudo sbctl enroll-keys --microsoft --firmware-builtin` to keep Disk 0
  #   Windows 11 + Riot Vanguard bootable alongside signed NixOS.
  # - `enrollConfig` + `panicOnChecksumMismatch` locks limine.conf + kernel/initrd
  #   hashes inside the signed BOOTX64.EFI.
  # - Cap at 8 generations so kernel+NVIDIA initrds fit comfortably in a 1 GiB ESP.
  boot.loader.limine = {
    maxGenerations = lib.mkForce 8;
    secureBoot = {
      enable = true;
      autoGenerateKeys = true;
    };
    enrollConfig = true;
    panicOnChecksumMismatch = true;
    validateChecksums = true;
  };

  environment.systemPackages = [ pkgs.sbctl ];

  # Keep /tmp on RAM (8 GiB cap out of 32 GiB) to reduce 128 GB SSD writes and
  # prevent runaway temp files from filling root; /var/tmp stays on disk for
  # NVIDIA S3 VRAM preservation (`NVreg_TemporaryFilePath=/var/tmp`).
  boot.tmp = {
    cleanOnBoot = lib.mkForce false;
    useTmpfs = true;
    tmpfsSize = "8G";
  };

  # 128 GB NVMe SSD GC guardrails: keep >=16 GiB free headroom (covers NVIDIA
  # 12 GiB VRAM suspend dump + active rebuild closure).
  nix.gc.options = lib.mkForce "--delete-older-than 3d";

  # 10C/16T + 32 GiB RAM: 4 jobs x 4 cores keeps every thread busy without
  # stacking 16 linkers (the WSL remote builder keeps maxJobs = 8).
  nix.settings = {
    max-jobs = 4;
    cores = 4;
    min-free = lib.mkForce (16 * 1024 * 1024 * 1024);
    max-free = lib.mkForce (24 * 1024 * 1024 * 1024);
  };

  # Desktop without a battery: skip the laptop battery/power-save watcher & UI.
  mitac.features.powerSave = false;

  # Match the NixOS release from the first install on this machine.
  system.stateVersion = "26.05";
}
