# Telit LN940 WWAN. The factory USB config 2 is ECM (cdc_ether), which
# ModemManager cannot drive; config 1 exposes QMI plus the AT ports.
{ pkgs, ... }:

{
  networking.modemmanager.enable = true;

  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="1bc7", ATTR{idProduct}=="1900", ATTR{bConfigurationValue}!="1", RUN+="${pkgs.bash}/bin/sh -c 'echo 1 > /sys$env{DEVPATH}/bConfigurationValue'"
  '';

  networking.networkmanager.ensureProfiles.profiles.lte-docomo = {
    connection = {
      id = "lte-docomo";
      type = "gsm";
      autoconnect = true;
    };
    gsm.apn = "spmode.ne.jp";
    ipv4.method = "auto";
    ipv6.method = "auto";
  };
}
