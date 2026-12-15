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

  # Tailscale exit node + home LAN subnet router (matching live Windows
  # AdvertiseRoutes = 0.0.0.0/0, ::/0, 192.168.1.0/24 and shell.nix ts-home-routes).
  # List-typed flags merge with core/default.nix's "--operator=mitac".
  services.tailscale.useRoutingFeatures = "both";
  services.tailscale.extraUpFlags = [
    "--advertise-exit-node"
    "--advertise-routes=192.168.1.0/24"
  ];
  services.tailscale.extraSetFlags = [
    "--advertise-exit-node"
    "--advertise-routes=192.168.1.0/24"
  ];

  # Disable Cloudflare WARP on this desktop exit node: on Windows GALLERIA_MITAC,
  # always-on WARP hijacks DNS (127.0.2.2/3) and blocks Tailscale's controlplane
  # sync (Self.Online=False).
  services.cloudflare-warp.enable = lib.mkForce false;

  # Wake-on-LAN + disable EEE (Energy-Efficient Ethernet) on the Realtek
  # Gaming 2.5GbE (10EC:8125). Realtek r8169 EEE is notorious for intermittent
  # link drops/resets on 2.5G switches; ACTION=="add|change" keeps it sticky
  # across suspend/resume.
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="net", ATTR{address}=="e8:9c:25:7c:8f:e6", RUN+="${pkgs.ethtool}/bin/ethtool -s %k wol g", RUN+="${pkgs.ethtool}/bin/ethtool --set-eee %k eee off"
  '';

  # Sunshine game streaming (Moonlight client); NVENC preset 3 (p3).
  # Note: On a 3-monitor Wayland/KMS setup, pin `output_name` in ~/.config/sunshine/sunshine.conf
  # (or Sunshine Web UI https://localhost:47990 -> Audio/Video) after verifying
  # `journalctl --user -u sunshine` output indices so Moonlight captures the 4K primary display.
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
    proton-vpn
    zerotierone
    sshfs
  ];
}
