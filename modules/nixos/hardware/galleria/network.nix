# GALLERIA desktop network: SSH server (also a Nix remote-builder target for
# vaio/chromebook), Tailscale exit node, Sunshine streaming, Wireshark.
{ lib, pkgs, ... }:

{
  # core/default.nix disables openssh globally (laptops are clients only);
  # this desktop must serve — mkForce beats that plain `false`. Port 2222
  # preserves compatibility with vaio/chromebook core/remote-builder.nix.
  services.openssh = {
    enable = lib.mkForce true;
    ports = [
      22
      2222
    ];
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  # Shared Nix remote-builder key (same pubkey the laptops' builders use).
  users.users.mitac.openssh.authorizedKeys.keyFiles =
    lib.optional (builtins.pathExists ../../../../secrets/id-wsl-builder.pub) ../../../../secrets/id-wsl-builder.pub;

  # Let vaio/chromebook remote builds via SSH as `mitac` use this daemon.
  nix.settings.trusted-users = [
    "root"
    "@wheel"
    "mitac"
  ];

  # Tailscale exit node: the list-typed flags merge with core/default.nix's
  # "--operator=mitac" (both extraUpFlags and extraSetFlags concatenate).
  services.tailscale.useRoutingFeatures = "both";
  services.tailscale.extraUpFlags = [ "--advertise-exit-node" ];
  services.tailscale.extraSetFlags = [ "--advertise-exit-node" ];

  # Wake-on-LAN for the Realtek Gaming 2.5GbE (10EC:8125).
  services.udev.extraRules = ''

    ACTION=="add", SUBSYSTEM=="net", ATTR{address}=="e8:9c:25:7c:8f:e6", RUN+="${pkgs.ethtool}/bin/ethtool -s %k wol g"
  '';

  # Sunshine game streaming (Moonlight client); NVENC preset 3 (p3).
  services.sunshine = {
    enable = true;
    autoStart = true;
    capSysAdmin = true;
    openFirewall = true;
    settings = {
      locale = "ja";
      address_family = "both";
      nvenc_preset = 3;
      origin_web_ui_allowed = "lan";
    };
    applications = {
      env = {
        PATH = "$(PATH):$(HOME)/.local/bin";
      };
      apps = [
        {
          name = "Desktop";
          image-path = "desktop.png";
        }
        {
          name = "Steam Big Picture";
          detached = [ "steam steam://open/bigpicture" ];
          image-path = "steam.png";
        }
      ];
    };
  };

  # Wireshark GUI + dumpcap; capture needs the wireshark group.
  programs.wireshark = {
    enable = true;
    package = pkgs.wireshark;
  };
  users.users.mitac.extraGroups = [ "wireshark" ];

  # sshfs/fuse mounts by unprivileged users.
  programs.fuse.userAllowOther = true;

  environment.systemPackages = with pkgs; [
    cloudflared
    ethtool
    wireguard-tools
    protonvpn-gui
    zerotierone
    sshfs
  ];
}
