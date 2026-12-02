# Telit LN940 WWAN. The factory USB config 2 is ECM (cdc_ether), which
# ModemManager cannot drive; config 1 exposes QMI plus the AT ports.
{ pkgs, ... }:

let
  lteReset = pkgs.writeShellApplication {
    name = "lte-reset";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = ''
      if [ "$(id -u)" -ne 0 ]; then
        exec /run/wrappers/bin/sudo "$0" "$@"
      fi

      found=0
      for dev in /sys/bus/usb/devices/*; do
        [ -f "$dev/idVendor" ] && [ -f "$dev/idProduct" ] || continue
        if [ "$(cat "$dev/idVendor")" = "1bc7" ] && [ "$(cat "$dev/idProduct")" = "1900" ]; then
          found=1
          echo "Resetting Telit LN940 at $dev ..."
          echo 0 > "$dev/authorized"
          sleep 1
          echo 1 > "$dev/authorized"
        fi
      done

      if [ "$found" -eq 0 ]; then
        echo "Telit LN940 (1bc7:1900) not found under /sys/bus/usb/devices" >&2
        exit 1
      fi

      echo "Restarting systemd-resolved ..."
      systemctl restart systemd-resolved
      echo "Done. ModemManager will re-detect and reconnect lte-povo automatically."
    '';
  };
in
{
  # Disable USB 3.0 LPM (U1/U2) for Telit LN940: device-initiated U1 fails on
  # this host and qmi_wwan can get stuck in NETDEV WATCHDOG TX timeouts.
  boot.kernelParams = [ "usbcore.quirks=1bc7:1900:k" ];

  networking.modemmanager.enable = true;
  # NixOS does not add ModemManager to multi-user.target.wants, and
  # NetworkManager only listens on D-Bus without triggering activation.
  systemd.services.ModemManager.wantedBy = [ "multi-user.target" ];

  environment.systemPackages = [ lteReset ];

  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="1bc7", ATTR{idProduct}=="1900", ATTR{bConfigurationValue}!="1", RUN+="${pkgs.bash}/bin/sh -c 'echo 1 > /sys$env{DEVPATH}/bConfigurationValue'"
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="1bc7", ATTR{idProduct}=="1900", TEST=="power/control", ATTR{power/control}="on"
  '';

  networking.networkmanager.ensureProfiles.profiles.lte-povo = {
    connection = {
      id = "lte-povo";
      type = "gsm";
      autoconnect = true;
    };
    gsm.apn = "povo.jp";
    ipv4.method = "auto";
    ipv6.method = "auto";
  };
}
