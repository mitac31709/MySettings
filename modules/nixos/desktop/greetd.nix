# greetd + tuigreet (direct TTY launch).
{
  config,
  pkgs,
  lib,
  ...
}:

{
  services.greetd = {
    enable = true;
    settings.default_session = {
      user = "greeter";
      # --time uses strftime under LANG=ja_JP.UTF-8 ("2026年 10月 …"), but the
      # greeter TTY has no CJK console glyphs → garbled. Keep digits/ASCII only.
      command = lib.concatStringsSep " " [
        "${lib.getExe pkgs.tuigreet}"
        "--time"
        "--time-format"
        "'%Y-%m-%d %H:%M:%S'"
        "--asterisks"
        "--remember"
        "--remember-session"
        "--user-menu"
        "--sessions"
        "${config.services.displayManager.sessionData.desktops}/share/wayland-sessions"
        "--cmd"
        "'${pkgs.uwsm}/bin/uwsm start -e -D Hyprland hyprland.desktop'"
      ];
    };
  };

  systemd.services.greetd.serviceConfig = {
    Type = "idle";
    StandardInput = "tty";
    StandardOutput = "tty";
    StandardError = "journal";
    TTYReset = true;
    TTYVHangup = true;
    TTYVTDisallocate = true;
  };

  # Persistent cache for tuigreet (--remember / --remember-session).
  systemd.tmpfiles.rules = [
    "d /var/cache/tuigreet 0750 greeter greeter -"
  ];

  # UniClipboard (and other libsecret apps) need an unlocked Secret Service.
  # KWallet's ksecretd rejects UniClipboard's binary probe; use gnome-keyring.
  services.gnome.gnome-keyring.enable = true;
  # Disable gcr-ssh-agent so OpenSSH ssh-agent + Rofi SSH_ASKPASS prompts for keys
  # instead of gcr4-ssh-askpass (GTK4).
  services.gnome.gcr-ssh-agent.enable = false;
  security.pam.services.greetd.enableGnomeKeyring = true;
  security.pam.services.login.enableGnomeKeyring = true;

  # NumLock on before greetd (and as the default for new VTs).
  # Compositors that reset LED state still need their own session option.
  systemd.services.numLockOnTty = {
    description = "Enable NumLock on TTYs";
    wantedBy = [ "multi-user.target" ];
    before = [ "greetd.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "numLockOnTty" ''
        for tty in /dev/tty{1..6}; do
          ${pkgs.kbd}/bin/setleds -D +num < "$tty" || true
        done
      '';
    };
  };
}
