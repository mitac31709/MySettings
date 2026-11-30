# Shared power-button chords across separate input devices (Power Button + keyd).
{
  pkgs,
  config,
  ...
}:

{
  # Power button is owned by power-chords.service (grab + chords).
  # Keep logind from also suspending/powering-off on KEY_POWER.
  services.logind.settings.Login = {
    HandlePowerKey = "ignore";
    HandlePowerKeyLongPress = "ignore";
  };

  systemd.services.power-chords = {
    description = "Power-button chords (logout / reboot / suspend / poweroff)";
    wantedBy = [ "multi-user.target" ];
    after = [
      "keyd.service"
      "systemd-logind.service"
    ];
    wants = [ "keyd.service" ];
    serviceConfig = {
      Type = "simple";
      ExecStart = "${pkgs.power-chords}/bin/power-chords";
      Restart = "on-failure";
      RestartSec = "1s";
      # Root: grab Power Button nodes, call loginctl/systemctl.
      Environment = [ "POWER_CHORDS_USER=${config.users.users.mitac.name}" ];
    };
  };
}
