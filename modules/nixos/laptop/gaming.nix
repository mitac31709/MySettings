# Gaming runtime stack for Intel iGPU laptops (VAIO / Chromebook):
# - GameMode: automatic nice/ioprio boost + custom hooks to engage extreme
#   performance mode (`power-save perf`) automatically on any Lutris/Steam/CLI game launch
# - Gamescope: AMD FSR 1.0 upscaling (720p/540p -> 1080p) + frame pacing for iGPU
# - MangoHud & Vulkan tools: live FPS / frametime / thermal diagnostics
# - PAM limits: raise memlock/nice/rtprio so Wine/Proton/DXVK/GameMode never hit 8 MiB cap
# - Steam: standalone Steam client (`programs.steam.enable`, FHS + gamepad udev rules)
# - USB SSD I/O tuning: cap read_ahead_kb to 256 KB and use `none` scheduler on `/mnt/games`
{ lib, pkgs, ... }:

let
  # NixOS restricts gamemoded.service's PATH to pkexec only, so provide full
  # binary paths and import Hyprland/Wayland session vars before invoking power-save.
  gamemodePerfHook = pkgs.writeShellScript "gamemode-perf-hook" ''
    export PATH="${
      lib.makeBinPath [
        pkgs.power-save
        pkgs.hyprland
        pkgs.systemd
        pkgs.libnotify
        pkgs.coreutils
      ]
    }:$PATH"

    if [ -z "''${HYPRLAND_INSTANCE_SIGNATURE:-}" ] || [ -z "''${WAYLAND_DISPLAY:-}" ]; then
      while IFS='=' read -r k v; do
        case "$k" in
          HYPRLAND_INSTANCE_SIGNATURE | WAYLAND_DISPLAY | XDG_RUNTIME_DIR | DBUS_SESSION_BUS_ADDRESS)
            [ -n "$v" ] && export "$k=$v"
            ;;
        esac
      done < <(${pkgs.systemd}/bin/systemctl --user show-environment 2>/dev/null || true)
    fi

    case "''${1:-}" in
      start)
        exec ${lib.getExe pkgs.power-save} perf on --reason gamemode
        ;;
      end)
        exec ${lib.getExe pkgs.power-save} perf off --reason gamemode
        ;;
    esac
  '';
in
{
  # Standalone Steam client (32-bit libs, FHS, `steam://` handler, and steam-hardware udev rules).
  programs.steam.enable = true;

  programs.gamemode = {
    enable = true;
    enableRenice = true;
    settings = {
      general = {
        # Disable GameMode's 5s iGPU reaper fallback to `powersave`; extreme
        # performance mode already balances shared TDP (`min_perf_pct=50` + iGPU RP0).
        igpu_power_threshold = -1;
        renice = 10;
        # Upstream Linux 6.18 does not support SCHED_ISO; disable to avoid error spam.
        softrealtime = "off";
        ioprio = 0;
        inhibit_screensaver = 1;
        disable_splitlock = 1;
      };
      custom = {
        start = "${gamemodePerfHook} start";
        end = "${gamemodePerfHook} end";
        script_timeout = 10;
      };
    };
  };

  programs.gamescope = {
    enable = true;
    # Disable the setcap wrapper under /run/wrappers/bin/gamescope: bubblewrap FHS
    # sandboxes (Lutris, Steam, umu) set PR_SET_NO_NEW_PRIVS, causing the wrapper to
    # abort immediately with `failed to inherit capabilities: Operation not permitted`.
    # `@wheel` PAM rtprio/nice limits below still allow low-latency scheduling.
    capSysNice = false;
  };

  # Ensure wheel/gamemode users can lock memory and raise thread priority for
  # Wine/Proton esync/fsync, DXVK, GameMode renice, and Gamescope.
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

  # Keep Wine's input/IPC server prioritized alongside games while deprioritizing
  # embedded Chromium game webviews/launchers so they cannot steal CPU/input latency.
  environment.etc."system76-scheduler/process-scheduler/10-gaming-wine.kdl".text = ''
    assignments {
      games {
        wineserver
        GenshinImpact.exe
      }
      background {
        ZFGameBrowser.exe
        HYPHelper
      }
    }
  '';

  # External USB SSDs (e.g. `/mnt/games`) can default to a huge 64 MiB read_ahead_kb
  # and mq-deadline, causing random-read amplification and open-world streaming stutters.
  services.udev.extraRules = ''
    ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none", ATTR{queue/read_ahead_kb}="256"
  '';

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
