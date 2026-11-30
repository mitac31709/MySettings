# Telit LN940 WWAN. The factory USB config 2 is ECM (cdc_ether), which
# ModemManager cannot drive; config 1 exposes QMI plus the AT ports.
{ pkgs, ... }:

{
  networking.modemmanager.enable = true;
  # NixOS does not add ModemManager to multi-user.target.wants, and
  # NetworkManager only listens on D-Bus without triggering activation.
  systemd.services.ModemManager.wantedBy = [ "multi-user.target" ];

  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="1bc7", ATTR{idProduct}=="1900", ATTR{bConfigurationValue}!="1", RUN+="${pkgs.bash}/bin/sh -c 'echo 1 > /sys$env{DEVPATH}/bConfigurationValue'"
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
