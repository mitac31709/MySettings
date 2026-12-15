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
      AllowUsers = [ "mitac" ];
    };
  };

  # Shared Nix remote-builder key (same pubkey the laptops' builders use).
  users.users.mitac.openssh.authorizedKeys.keyFiles =
    lib.optional (builtins.pathExists ../../../../secrets/id-wsl-builder.pub) ../../../../secrets/id-wsl-builder.pub;

  # Let vaio/chromebook remote builds via SSH as `mitac` (in @wheel) use this
  # daemon; NixOS already adds "root" by default.
  nix.settings.trusted-users = [ "@wheel" ];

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
  # Note: setting `services.sunshine.settings` makes Sunshine's config read-only
  # from the web UI (see nixpkgs sunshine.nix). After verifying output indices
  # with `journalctl --user -u sunshine`, add `output_name = "...";` below.
  # Restrict ports to the home LAN (tailscale0 is already trusted in core).
  services.sunshine = {
    enable = true;
    autoStart = true;
    capSysAdmin = true;
    openFirewall = false;
    settings = {
      locale = "ja";
      address_family = "ipv4";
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

  # Samba server exporting the `photos` share (`//192.168.1.33/photos`) so
  # `servers/modules/gmktek/default.nix`'s `/mnt/windows-hdd` CIFS mount keeps
  # working after migrating from Windows. Unlike Windows (Everyone:Full +
  # Public 445), enforce SMB2+, LAN/Tailscale-only access, and authenticated
  # `mitac` user (`sudo smbpasswd -a mitac` once on bare metal).
  services.samba = {
    enable = true;
    openFirewall = false;
    settings = {
      global = {
        workgroup = "WORKGROUP";
        "server string" = "galleria-mitac";
        "server role" = "standalone server";
        "server min protocol" = "SMB2_10";
        "smb encrypt" = "desired";
        "server signing" = "auto";
        "map to guest" = "never";
        "hosts allow" = "192.168.1. 100.64.0.0/10 127.0.0.1 ::1";
        "hosts deny" = "0.0.0.0/0";
        "disable netbios" = "yes";
        "smb ports" = "445";
      };
      photos = {
        path = "/mnt/games-ai/Prog/twitter-likejs-download/photos";
        comment = "Twitter/X media archive shared with gmktek";
        browseable = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "valid users" = "mitac";
        "force user" = "mitac";
        "force group" = "users";
        "create mask" = "0664";
        "directory mask" = "0775";
      };
    };
  };

  networking.firewall.extraCommands = ''
    # Sunshine streaming (LAN-only; tailscale0 is already trusted in core).
    iptables -A nixos-fw -p tcp -s 192.168.1.0/24 -m multiport --dports 47984,47989,47990,48010 -j nixos-fw-accept
    iptables -A nixos-fw -p udp -s 192.168.1.0/24 -m multiport --dports 47998:48000,48002,48010 -j nixos-fw-accept
    # WebMirror HTTP (LAN-only, matching Windows WebMirror-HTTP-8080-LAN-Private).
    iptables -A nixos-fw -p tcp -s 192.168.1.0/24 --dport 8080 -j nixos-fw-accept
    # Samba SMB2/3 `photos` share (LAN-only; never exposed on Public networks).
    iptables -A nixos-fw -p tcp -s 192.168.1.0/24 --dport 445 -j nixos-fw-accept
  '';

  # Wireshark GUI + dumpcap; capture needs the wireshark group.
  programs.wireshark = {
    enable = true;
    package = pkgs.wireshark;
  };
  users.users.mitac.extraGroups = [ "wireshark" ];

  # sshfs/fuse mounts by unprivileged users.
  programs.fuse.userAllowOther = true;

  environment.systemPackages = with pkgs; [
    cifs-utils
    cloudflared
    ethtool
    wireguard-tools
    proton-vpn
    zerotierone
    sshfs
  ];
}
