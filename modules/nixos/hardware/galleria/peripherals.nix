# GALLERIA desktop peripherals: Brother MFC-J6583CDW printer/scanner,
# Logitech Unifying receiver, ASUS AURA LED, SMART health, NTFS data drives.
{ pkgs, ... }:

{
  # Brother MFC-J6583CDW: brlaser (laser-class PostScript) + the generic
  # MFC-J6580CDW cupswrapper listed for this series; eSCL via sane-airscan.
  services.printing.drivers = with pkgs; [
    brlaser
    brgenml1cupswrapper
  ];
  hardware.sane = {
    enable = true;
    extraBackends = [ pkgs.sane-airscan ];
  };
  users.users.mitac.extraGroups = [
    "scanner"
    "lp"
  ];

  # Logitech Wireless Receiver (046D:C542, Unifying/Bolt mice & keyboards).
  hardware.logitech.wireless = {
    enable = true;
    enableGraphical = true;
  };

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
