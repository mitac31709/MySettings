# UniClipboard: sync clipboard with Windows (and other devices).
# Pair once in the GUI (`uniclipboard`); unicd keeps syncing in the background.
#
# Keep the systemd user unit name `uniclipd.service` so Hyprland/Colorshell/power-save
# hooks stay stable while executing v2's `unicd` daemon binary.
#
# Needs an unlocked org.freedesktop.secrets (gnome-keyring). KWallet's ksecretd
# rejects UniClipboard's binary integrity probe.
{
  lib,
  pkgs,
  flakeTarget ? "chromebook",
  ...
}:

let
  ensureDeviceNameScript = pkgs.writeShellApplication {
    name = "uniclipboard-ensure-device-name";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      cfg="''${XDG_DATA_HOME:-$HOME/.local/share}/app.uniclipboard.desktop/settings.json"
      target_name=${lib.escapeShellArg flakeTarget}
      if [[ ! -f "$cfg" || -L "$cfg" ]]; then
        exit 0
      fi

      # Replace generic/cloned host defaults while preserving custom user names.
      if ! updated="$(
        jq --indent 2 --arg target "$target_name" '
          if (type != "object") or ((.general | type) != "object") then
            empty
          elif ((.general.device_name // "") | IN("", "NixOS", "chromebook", "vaio", "galleria")) and (.general.device_name != $target) then
            .general.device_name = $target
          else
            empty
          end
        ' "$cfg" 2>/dev/null
      )" || [[ -z "$updated" ]]; then
        exit 0
      fi

      mode="$(stat -c '%a' "$cfg")"
      dir="$(dirname "$cfg")"
      tmp="$(mktemp "$dir/.settings.json.XXXXXX")"
      if ! printf '%s\n' "$updated" >"$tmp"; then
        rm -f "$tmp"
        exit 1
      fi
      chmod "$mode" "$tmp"
      mv "$tmp" "$cfg"
    '';
  };
in
{
  home.packages = [
    pkgs.uniclipboard
    pkgs.seahorse # unlock Default Keyring when PAM did not (engine 1223)
  ];

  home.activation.ensureUniClipboardDeviceName = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    ${ensureDeviceNameScript}/bin/uniclipboard-ensure-device-name || true
  '';

  # Start secrets component for this user session (PAM also unlocks at login).
  services.gnome-keyring = {
    enable = true;
    components = [ "secrets" ];
  };

  systemd.user.services.uniclipd = {
    Unit = {
      Description = "UniClipboard sync daemon";
      After = [ "graphical-session.target" ];
      BindsTo = [ "graphical-session.target" ];
      StartLimitIntervalSec = 30;
      StartLimitBurst = 3;
    };
    Service = {
      ExecStart = "${pkgs.uniclipboard}/bin/unicd";
      Restart = "on-failure";
      RestartSec = 3;
    };
    Install = {
      WantedBy = [ "graphical-session.target" ];
    };
  };
}
