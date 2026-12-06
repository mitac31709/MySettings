# WhatPulse client autostart (minimized to tray; also spawns whatpulse-collector).
# Keystroke/mouse stats use the `input` group (external pcap network daemon disabled).
{
  pkgs,
  lib,
  osConfig,
  ...
}:

lib.mkIf osConfig.mitac.features.whatpulse {
  home.packages = [ pkgs.whatpulse ];

  # WhatPulse writes an XDG autostart file pointing at the unwrapped AppImage
  # store binary (missing libGL.so.1), causing app-whatpulse@autostart.service
  # to fail with exit 127 on every login. Mask it declaratively because the
  # systemd user service below already manages WhatPulse.
  xdg.configFile."autostart/whatpulse.desktop" = {
    force = true;
    text = ''
      [Desktop Entry]
      Type=Application
      Name=WhatPulse
      Hidden=true
      X-GNOME-Autostart-enabled=false
    '';
  };

  systemd.user.services.whatpulse = {
    Unit = {
      Description = "WhatPulse activity tracker (tray client + collector)";
      PartOf = [ "graphical-session.target" ];
      BindsTo = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ];
      StartLimitIntervalSec = 30;
      StartLimitBurst = 3;
    };
    Service = {
      ExecStart = "${pkgs.whatpulse}/bin/whatpulse --minimized";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install = {
      WantedBy = [ "graphical-session.target" ];
    };
  };
}
