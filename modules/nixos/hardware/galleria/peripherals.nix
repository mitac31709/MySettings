# GALLERIA desktop peripherals: Brother MFC-J6583CDW printer/scanner,
# Logitech Unifying receiver, ASUS AURA LED, SMART health, NTFS data drives.
{ pkgs, ... }:

{
  # Brother MFC-J6583CDW (A3 color inkjet): driverless IPP Everywhere / AirPrint
  # over LAN (mDNS via Avahi in core/default.nix) + IPP-over-USB fallback;
  # scanning via eSCL (sane-airscan). Monochrome laser drivers (brlaser) are
  # intentionally omitted because this model is an inkjet.
  services.ipp-usb.enable = true;
  hardware.sane = {
    enable = true;
    extraBackends = [ pkgs.sane-airscan ];
  };
  users.users.mitac.extraGroups = [
    "scanner"
    "lp"
  ];

  # ASUS PRIME B760M-AJ D4 Super I/O fan/temperature/voltage sensors for lm_sensors.
  boot.kernelModules = [ "nct6775" ];

  # Unprivileged USB ADB / Fastboot access is handled by built-in systemd
  # uaccess rules (pkgs.android-udev-rules was removed upstream).

  # Logitech Wireless Receiver (046D:C542, Unifying/Bolt mice & keyboards).
  # programs.solaar.enable sets hardware.logitech.wireless.enable by default.
  programs.solaar.enable = true;

  # ASUS AURA LED Controller (0B05:19AF) on an Intel motherboard.
  services.hardware.openrgb = {
    enable = true;
    motherboard = "intel";
  };

  # SMART disk health daemon (replaces CrystalDiskInfo / WD Dashboard).
  services.smartd.enable = true;

  # NTFS data drives (D:/E:/F:) + HDD spindown matching the Windows setup.
  boot.supportedFilesystems = [ "ntfs" ];

  services.udev.extraRules = ''
    # REALFORCE R4H (0853:031e): allow USB wakeup so the keyboard wakes the desktop.
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="0853", ATTR{idProduct}=="031e", ATTR{power/wakeup}="enabled"
    # De-authorize the secondary TP-Link UB500 USB Bluetooth dongle (2357:0604)
    # so BlueZ only binds the motherboard Intel AX201 Bluetooth (8087:0026) and
    # avoids dual-HCI pairing/audio routing conflicts.
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="2357", ATTR{idProduct}=="0604", ATTR{authorized}="0"
    # TOSHIBA DT02ABA400 4TB SATA HDD: 20-minute idle spindown (hdparm -S 240,
    # matching the Windows 1200 s disk-idle timeout).
    ACTION=="add", SUBSYSTEM=="block", KERNEL=="sd*", ENV{ID_MODEL}=="*DT02ABA400*", RUN+="${pkgs.hdparm}/bin/hdparm -S 240 /dev/%k"
  '';

  environment.systemPackages = with pkgs; [
    simple-scan
    lm_sensors
    smartmontools
    hdparm
    ntfs3g
  ];
}
