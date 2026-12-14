# Graphical desktop stack: Hyprland (UWSM) + COSMIC + greetd/tuigreet + console-gui + portals.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  pipewireUser = config.services.pipewire.enable && !config.services.pipewire.systemWide;
  pulseaudioUser = config.services.pulseaudio.enable && !config.services.pulseaudio.systemWide;
  audioUserUnits = [
    (lib.mkIf pipewireUser (
      {
        pipewire.unitConfig.ConditionUser = "!@system";
      }
      // lib.optionalAttrs config.services.pipewire.pulse.enable {
        pipewire-pulse.unitConfig.ConditionUser = "!@system";
      }
    ))
    (lib.mkIf pulseaudioUser {
      pulseaudio.unitConfig.ConditionUser = "!@system";
    })
  ];
in
{
  imports = [
    ./hyprland.nix
    ./cosmic.nix
    ./greetd.nix
    ./console-gui.nix
  ];

  # XKB default layout (used by XWayland / console / greeter) and CUPS printing.
  # No standalone Xorg server is needed for the pure Wayland Hyprland stack.
  services.xserver.xkb = {
    layout = "jp";
    variant = "";
  };
  services.printing = {
    enable = true;
    browsing = false;
    startWhenNeeded = true;
  };
  # Disable cups-browsed background mDNS printer discovery daemon.
  systemd.services.cups-browsed.enable = lib.mkForce false;
  # mDNS / Bonjour for Wi-Fi / IPP Everywhere printer discovery (.local).
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    openFirewall = true;
  };

  # Nemo (GTK GUI file manager), video thumbnails, D-Bus FileManager1
  # (browser / Electron "Show in folder"), and GVfs (Trash, USB/SD mounts, SMB/SFTP).
  environment.systemPackages = with pkgs; [
    nemo-with-extensions
    ffmpegthumbnailer
  ];
  services.dbus.packages = [ pkgs.nemo-with-extensions ];
  services.gvfs.enable = true;

  # Desktop portals: Hyprland native portal with GTK fallback for file dialogs & settings.
  # programs.hyprland already adds xdg-desktop-portal-hyprland and xdg-desktop-portal-gtk
  # to extraPortals; omit them here to avoid duplicate dbus-1 servicedir entries.
  xdg.portal = {
    enable = true;
    config = {
      common.default = [ "gtk" ];
      hyprland.default = [
        "hyprland"
        "gtk"
      ];
    };
  };

  # Accessibility bus (AT-SPI2 over D-Bus) for computer-use agents (agent-desktop)
  # and assistive tech; also stops NixOS from exporting NO_AT_BRIDGE=1 / GTK_A11Y=none.
  services.gnome.at-spi2-core.enable = true;

  # Audio user daemons default to ConditionUser=!root, so the greetd greeter
  # user (UID 994, HOME=/var/empty) starts them and fails creating state.
  systemd.user.sockets = lib.mkMerge audioUserUnits;
  systemd.user.services = lib.mkMerge (
    audioUserUnits
    ++ [
      (lib.mkIf (pipewireUser && config.services.pipewire.wireplumber.enable) {
        wireplumber.unitConfig.ConditionUser = "!@system";
      })
    ]
  );
}
