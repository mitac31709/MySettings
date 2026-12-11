# COSMIC: Rust-based Wayland desktop environment (optional session alongside Hyprland).
# Selectable from tuigreet's session menu (F3) while keeping Hyprland (UWSM) default.
{
  config,
  lib,
  ...
}:

lib.mkIf config.mitac.features.cosmic {
  services.desktopManager.cosmic.enable = true;

  # Explicit COSMIC portal config under /etc/xdg/xdg-desktop-portal/cosmic-portals.conf.
  # modules/nixos/desktop/default.nix defines xdg.portal.config.common (which writes
  # /etc/xdg/xdg-desktop-portal/portals.conf); per portals.conf(5) that takes precedence
  # over cosmic-portals.conf in XDG_DATA_DIRS unless cosmic-portals.conf also lives in /etc/xdg.
  xdg.portal.config.cosmic = {
    default = [
      "cosmic"
      "gtk"
    ];
    "org.freedesktop.impl.portal.Secret" = [
      "oo7-portal"
      "gnome-keyring"
    ];
  };
}
