# Headless Raspberry Pi 5 server profile (no desktop, no lightdm, no rpi-connect, no CUPS).
{
  lib,
  options,
  pkgs,
  flakeTarget ? "raspberrypi",
  ...
}:

{
  imports = [
    ./users.nix
    ./secrets.nix
    ./network.nix
    ./freeap.nix
    ./lecture.nix
    ./campus-apload.nix
    ./monitoring.nix
    ./shimesaba.nix
    ./backup.nix
  ];

  networking.hostName = lib.mkDefault flakeTarget;

  # /tmp in RAM: fewer small writes to the SD card, and it is cleared on every boot.
  # 1 GiB cap of 7.9 GiB RAM (tmpfs only uses what is stored; /tmp holds about 72 KiB today).
  # Nix builds in build-dir (default /nix/var/nix/builds). /tmp is a 1 GiB tmpfs, so keep
  # build-dir on the disk so a large local build cannot hit the 1 GiB cap.
  # Not under /var/tmp: Nix 2.30+ refuses a build-dir whose path or any parent directory
  # is world-writable, and /var/tmp is 1777. /var/lib is 0755 root:root, so use /var/lib/nix-build.
  boot.tmp = {
    useTmpfs = true;
    tmpfsSize = "1G";
  };
  nix.settings.build-dir = "/var/lib/nix-build";
  systemd.tmpfiles.rules = [ "d /var/lib/nix-build 0700 root root 7d" ];

  # Matches live /etc/systemd/timesyncd.conf.d/10-campus-ntp.conf.
  services.timesyncd = {
    enable = true;
    servers = [
      "ntp.tokyo-ct.ac.jp"
      "172.20.0.19"
      "172.20.0.18"
    ];
    fallbackServers = [
      "time.google.com"
      "ntp.nict.jp"
    ];
  };

  # Match existing Raspberry Pi OS locale while keeping UTF-8 Japanese available
  # for matplotlib graph rendering (campus-apload-final).
  i18n.defaultLocale = "en_GB.UTF-8";
  i18n.supportedLocales = [
    "C.UTF-8/UTF-8"
    "en_GB.UTF-8/UTF-8"
    "en_US.UTF-8/UTF-8"
    "ja_JP.UTF-8/UTF-8"
  ];

  # Server-only: disable desktop, display managers, printing, Bluetooth, Avahi.
  services.xserver.enable = false;
  services.printing.enable = false;
  services.avahi.enable = false;
  hardware.bluetooth.enable = false;

  # Cap journald disk usage (the 28.8GB SD card previously accumulated ~2.1GB of journals).
  # Newer nixpkgs removed services.journald.extraConfig in favor of
  # services.journald.settings; pick whichever this nixpkgs has, so a future
  # nixos-raspberrypi bump does not fail to evaluate here.
  services.journald =
    if options.services.journald ? settings then
      {
        settings.Journal = {
          SystemMaxUse = "200M";
          RuntimeMaxUse = "50M";
        };
      }
    else
      {
        extraConfig = ''
          SystemMaxUse=200M
          RuntimeMaxUse=50M
        '';
      };

  # Japanese font for matplotlib charts (campus-apload-final).
  fonts.packages = [ pkgs.noto-fonts-cjk-sans ];

  # TODO: If /usr/local/share/ca-certificates/burp-ca.crt is still needed,
  # copy it into this repo (or deploy via agenix) and add it to:
  # security.pki.certificateFiles = [ ./burp-ca.crt ];

  nix.settings = {
    trusted-users = [
      "root"
      "@wheel"
    ];
  };

  environment.systemPackages = with pkgs; [
    vim
    git
    curl
    wget
    rsync
    btop
    htop
    gh
    tmux
    screen
    tree
    ncdu
    strace
    inetutils # telnet
    unzip
    zip
    wakeonlan
    speedtest-cli
    jq
    iperf3
    iw
    ethtool
    usbutils
    pciutils
    i2c-tools
    conntrack-tools
    tcpdump
    alsa-utils
    ffmpeg
    python3
  ];
}
