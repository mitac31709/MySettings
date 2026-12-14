# GALLERIA desktop (i5-14400F 10C/16T + RTX 4070 SUPER, 32 GiB RAM) host
# configuration; reproduces the Windows 11 desktop `GALLERIA_MITAC`.
# Installed on Disk 3 (`SUNEAST SE800 NVME 128GB`, Btrfs `compress=zstd`).
{ lib, ... }:

{
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/desktop-nvidia.nix
    ../../modules/nixos/hardware/galleria
  ];

  # Matches the Tailscale node name and the lan-mouse authorizedFingerprints
  # identity, so existing peer configs keep resolving this host unchanged.
  networking.hostName = "galleria-mitac";

  # 128 GB NVMe SSD (`SUNEAST SE800`) capacity guardrails:
  # - Cap Limine boot entries so kernel+NVIDIA initrds stay comfortably inside
  #   a 1 GiB ESP (core/default.nix defaults to 20).
  # - Keep 3 days of GC history and trigger automatic GC earlier during heavy
  #   desktop builds (CUDA / DaVinci / Blender / Android Studio).
  boot.loader.limine.maxGenerations = lib.mkForce 8;
  nix.gc.options = lib.mkForce "--delete-older-than 3d";

  # 10C/16T + 32 GiB RAM: 4 jobs x 4 cores keeps every thread busy without
  # stacking 16 linkers (the WSL remote builder keeps maxJobs = 8).
  nix.settings = {
    max-jobs = 4;
    cores = 4;
    min-free = lib.mkForce (5 * 1024 * 1024 * 1024);
    max-free = lib.mkForce (15 * 1024 * 1024 * 1024);
  };

  # Desktop without a battery: skip the laptop battery/power-save watcher.
  mitac.features.powerSave = false;

  # Match the NixOS release from the first install on this machine.
  system.stateVersion = "26.05";
}
