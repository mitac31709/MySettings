# GALLERIA desktop (i5-14400F 10C/16T + RTX 4070 SUPER, 32 GiB RAM) host
# configuration; reproduces the Windows 11 desktop `GALLERIA_MITAC`.
{ ... }:

{
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/desktop-nvidia.nix
    ../../modules/nixos/hardware/galleria
  ];

  # Matches the Tailscale node name and the lan-mouse authorizedFingerprints
  # identity, so existing peer configs keep resolving this host unchanged.
  networking.hostName = "galleria-mitac";

  # 10C/16T + 32 GiB RAM: 4 jobs x 4 cores keeps every thread busy without
  # stacking 16 linkers (the WSL remote builder keeps maxJobs = 8).
  nix.settings = {
    max-jobs = 4;
    cores = 4;
  };

  # Desktop without a battery: skip the laptop battery/power-save watcher.
  mitac.features.powerSave = false;

  # Match the NixOS release from the first install on this machine.
  system.stateVersion = "26.05";
}
