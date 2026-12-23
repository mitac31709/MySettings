# Host `gmktek` networking: DHCP on enp3s0, SSH (password only from LAN / tailnet),
# Tailscale exit node + subnet router, SoftEther VPN, AdGuard Home.
{ lib, ... }:

{
  # DHCP on enp3s0 (MAC e0:51:d8:1e:90:95 -> router reservation 192.168.1.50).
  # ClientIdentifier = "mac" avoids RFC 4361 DUID mismatch with the router reservation.
  networking.useDHCP = false;
  networking.useNetworkd = true;
  systemd.network.wait-online.anyInterface = true;
  systemd.network.networks."10-enp3s0" = {
    matchConfig.MACAddress = "e0:51:d8:1e:90:95";
    networkConfig = {
      DHCP = "yes";
      IPv6AcceptRA = true;
    };
    dhcpV4Config.ClientIdentifier = "mac";
  };

  # Matches Ubuntu today (ufw ENABLED=no); router forwards TCP 22/443/25565, UDP 500/4500/1194.
  networking.firewall.enable = false;

  # Matches live /etc/ssh/sshd_config: key-only globally, password allowed only from
  # LAN/loopback or Tailscale peers arriving on this host's Tailscale LocalAddress.
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
      PubkeyAuthentication = true;
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      AuthenticationMethods = "publickey";
    };
    extraConfig = ''
      Match Address 192.168.1.0/24,127.0.0.1/32,::1/128
        PasswordAuthentication yes
        AuthenticationMethods publickey password

      Match LocalAddress 100.124.196.22,fd7a:115c:a1e0::f101:c484 Address 100.64.0.0/10,fd7a:115c:a1e0::/48
        PasswordAuthentication yes
        AuthenticationMethods publickey password
    '';
  };

  # Global PasswordAuthentication = false makes NixOS drop pam_unix from the sshd
  # PAM stack (only pam_deny remains), so the Match-block password login for the
  # LAN and the tailnet never succeeded. Keep pam_unix so those Match blocks work.
  security.pam.services.sshd.unixAuth = lib.mkForce true;

  # Tailscale exit node + home LAN subnet router (/var/lib/tailscale restored).
  services.tailscale = {
    useRoutingFeatures = "server";
    extraSetFlags = [
      "--operator=mitac"
      "--advertise-exit-node"
      "--advertise-routes=192.168.1.0/24"
    ];
  };

  # SoftEther VPN Server — disabled 2026-12-23 (unused; was holding 0.0.0.0:443 and blocking
  # tailscale serve/funnel on HTTPS 443). Config remains in /var/lib/softether/vpnserver/.
  # Re-enable: services.softether = { enable = true; vpnserver.enable = true; };

  # AdGuard Home from nixpkgs (state in /var/lib/AdGuardHome, DynamicUser).
  # settings = null keeps AdGuardHome.yaml fully mutable: the restored ~/AdGuardHome had no
  # AdGuardHome.yaml (only data/), so the first start runs the setup wizard, which creates the
  # admin user without putting a password hash into this repo.
  # Port 3000 is taken by ntopng (network_mode host, -w 3000), so the web UI moves to 3001.
  # DNS :53 must be bound to concrete addresses (e.g. 192.168.1.50 / 100.124.196.22) in the
  # wizard, because systemd-resolved's stub already holds 127.0.0.53:53 and 127.0.0.54:53.
  services.adguardhome = {
    enable = true;
    mutableSettings = true;
    extraArgs = [
      "--web-addr"
      "0.0.0.0:3001"
    ];
  };
}
