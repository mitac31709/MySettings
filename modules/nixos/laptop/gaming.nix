# Gaming runtime stack for Intel iGPU laptops (VAIO / Chromebook):
# - GameMode: automatic nice/ioprio/softrealtime boost for games (Heroic/Steam/CLI)
# - Gamescope: AMD FSR 1.0 upscaling (720p/540p -> 1080p) + frame pacing for iGPU
# - MangoHud & Vulkan tools: live FPS / frametime / thermal diagnostics
# - PAM limits: raise memlock/nice/rtprio so Wine/Proton/DXVK/GameMode never hit 8 MiB cap
{ pkgs, ... }:

{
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
}
