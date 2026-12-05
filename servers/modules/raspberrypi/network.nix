# NetworkManager (wired & Wi-Fi 802.1x PEAP/MSCHAPv2 via agenix),
# Tailscale exit node, and IP forwarding / conntrack sysctls.
#
# ModemManager, usb-modeswitch, libqmi, and the UX302NC (povo.jp) WWAN path
# (udev bind/regwatch, the declarative GSM profile) were removed. Wired and
# Wi-Fi, plus Cloudflare WARP (usque0) as the FreeAP upstream, stay as they are.
# NetworkManager enables ModemManager by default, so it is turned off explicitly.
{ ... }:

{
  # Pin onboard NICs to the names used by agenix NM profiles
  # (`interface-name=eth0` / `wlan0`), ntopng (`-i=eth0`), and
  # campus-apload (`IFACE = "wlan0"`). Without this, NixOS udev names
  # them end0 (macb) and wld0 (brcmfmac), and those bindings miss.
  # USB AP stays `10-freeap0` (see freeap.nix).
  #
  # These filenames match the temporary drop-ins that may already be on
  # the SD card (`/etc/systemd/network/10-rpi-onboard-*.link`). NixOS
  # setup-etc replaces a regular file at the same path with a symlink
  # to /etc/static via rename(2), so the first switch should adopt
  # them. If it warns "could not create symlink", remove the two
  # regular files and switch again:
  #   sudo rm -f /etc/systemd/network/10-rpi-onboard-eth0.link \
  #              /etc/systemd/network/10-rpi-onboard-wlan0.link
  systemd.network.links."10-rpi-onboard-eth0" = {
    matchConfig = {
      PermanentMACAddress = "2c:cf:67:5e:fa:79";
    };
    linkConfig = {
      Name = "eth0";
    };
  };
  systemd.network.links."10-rpi-onboard-wlan0" = {
    matchConfig = {
      PermanentMACAddress = "2c:cf:67:5e:fa:7a";
    };
    linkConfig = {
      Name = "wlan0";
    };
  };

  networking.networkmanager = {
    enable = true;
    # Use wpa_supplicant (not iwd) for wired 802.1x, campus PEAP/MSCHAPv2 Wi-Fi
    # ("Wired connection 1", "Hazamaru AP-{tr,E,Ryo,U}", "eduroam"), and WPA-PSK profiles.
    wifi.backend = "wpa_supplicant";

    # Keep FreeWiFi AP and WARP TUN interfaces out of NetworkManager
    # (matches /etc/NetworkManager/conf.d/99-unmanaged-usque0.conf).
    unmanaged = [
      "interface-name:usque0"
      "interface-name:freeap0"
      "interface-name:wlan1"
    ];
  };

  # Avoid dropping networking mid-switch if a rebuild fails.
  systemd.services.NetworkManager = {
    wantedBy = [ "multi-user.target" ];
    stopIfChanged = false;
  };

  # NetworkManager would otherwise start ModemManager (mkDefault true).
  # The Pi no longer uses the UX302NC / povo WWAN path.
  networking.modemmanager.enable = false;

  # Tailscale exit node.
  # Existing node identity in /var/lib/tailscale is restored after install, so no authKeyFile is used.
  services.tailscale = {
    enable = true;
    useRoutingFeatures = "server";
    openFirewall = true;
    extraSetFlags = [
      "--operator=mitac"
      "--advertise-exit-node"
      "--accept-dns=false"
    ];
  };

  # Trust tailscale0 so SSH, ntopng, code-server (if forwarded), iperf3, etc. traverse Tailscale cleanly.
  networking.firewall.trustedInterfaces = [ "tailscale0" ];

  # Kernel sysctls from inventory section 7 (99-ipforward.conf, 99-tailscale.conf, 90-conntrack-acct.conf).
  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    "net.ipv6.conf.all.forwarding" = 1;
    "net.netfilter.nf_conntrack_acct" = 1;
  };
}
