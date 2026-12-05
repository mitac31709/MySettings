# Raspberry Pi 5 (8GB, aarch64) headless server configuration.
# Built with nvmd/nixos-raspberrypi for the current 28.8GB SD card (mmcblk0).
{
  config,
  inputs,
  nixos-raspberrypi,
  ...
}:

{
  imports = [
    nixos-raspberrypi.nixosModules.raspberry-pi-5.base
    ./hardware-configuration.nix
    ../../modules/common.nix
    ../../modules/raspberrypi
  ];

  # Link generations to git commits (`nixos-version --json`).
  system.configurationRevision = inputs.self.rev or inputs.self.dirtyRev or "dirty";

  # Generation label: RPi5 variant, bootloader, vendor kernel, and the latest milestone.
  # servers/modules/ubuntu/release.nix is the ubuntu host's tag and is not imported here.
  system.nixos.tags =
    let
      cfg = config.boot.loader.raspberry-pi;
    in
    [
      "raspberry-pi-${cfg.variant}"
      cfg.bootloader
      config.boot.kernelPackages.kernel.version
      "rearch-zram"
    ];

  # Reload the FreeWiFi USB adapter when rtw88_8822bu firmware hangs.
  services.freeap.firmwareWatchdog.enable = true;

  # Stop the shimesaba dev stack (code-server, PostgreSQL 17, Drogon tools).
  # The shimesaba user and /home/shimesaba stay so the data is kept.
  mitac.server.features.shimesaba = false;

  # Match nixos-raspberrypi's NixOS 26.05 base release.
  system.stateVersion = "26.05";
}
