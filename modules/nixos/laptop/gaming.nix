# Gaming runtime stack for Intel iGPU laptops (VAIO / Chromebook):
# - GameMode: automatic nice/ioprio/softrealtime boost for games (Lutris/CLI)
# - Gamescope: AMD FSR 1.0 upscaling (720p/540p -> 1080p) + frame pacing for iGPU
# - MangoHud & Vulkan tools: live FPS / frametime / thermal diagnostics
# - PAM limits: raise memlock/nice/rtprio so Wine/Proton/DXVK/GameMode never hit 8 MiB cap
# - Gamepad udev rules: hardware.steam-hardware for DualSense/Switch Pro/Xbox/etc.
{ pkgs, ... }:

{
  # Keep gamepad udev rules without installing the standalone Steam client.
  hardware.steam-hardware.enable = true;

  programs.gamemode = {
    enable = true;
    enableRenice = true;
    settings = {
      general = {
        renice = 10;
        softrealtime = "auto";
        ioprio = 0;
        inhibit_screensaver = 1;
      };
    };
  };

  programs.gamescope = {
    enable = true;
    capSysNice = true;
  };

  # Ensure wheel/gamemode users can lock memory and raise thread priority for
  # Wine/Proton esync/fsync, DXVK, GameMode softrealtime, and Gamescope.
  security.pam.loginLimits = [
    {
      domain = "@wheel";
      type = "-";
      item = "memlock";
      value = "unlimited";
    }
    {
      domain = "@wheel";
      type = "-";
      item = "nice";
      value = "-20";
    }
    {
      domain = "@wheel";
      type = "-";
      item = "rtprio";
      value = "98";
    }
  ];

  environment.systemPackages = with pkgs; [
    mangohud
    vulkan-tools
  ];

  # Ensure /mnt is traversable by non-root users even if created under a strict umask.
  systemd.tmpfiles.rules = [
    "d /mnt 0755 root root -"
  ];

  # Optional external USB-C/3.2 SSD ("GAMES") for large game installs (e.g. Genshin Impact).
  # `nofail` + `x-systemd.automount` ensures boot never blocks when unplugged.
  fileSystems."/mnt/games" = {
    device = "/dev/disk/by-uuid/b5424370-cf98-4f5d-981c-7162a17010b7";
    fsType = "ext4";
    options = [
      "nofail"
      "noatime"
      "x-systemd.automount"
      "x-systemd.device-timeout=3s"
    ];
  };
}
