# Telit LN940 WWAN (1bc7:1900) exposes 3 USB configurations:
#   1: QMI (qmi_wwan) + AT ports — suffers from rx_over_errors / continuous
#      rx_errors floods and NETDEV WATCHDOG TX hangs on this host/firmware.
#   2: ECM (cdc_ether, factory default) — ModemManager cannot drive it.
#   3: MBIM (cdc_mbim) — standard NTB framing, natively driven by ModemManager.
#
# Caveat: the kernel `option` USB serial driver has a class-wildcard entry for
# 1bc7:1900 (designed for QMI config 1) and steals interface 3.0 (CDC MBIM
# control, class 02/0e/00) if it binds before `cdc_mbim`. We load `cdc_mbim`
# ahead of `option` and also rebind 3.0 from `option` to `cdc_mbim` via udev
# and `lte-reset`.
{ lib, pkgs, ... }:

let
  lteBindMbim = pkgs.writeShellApplication {
    name = "lte-bind-mbim";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.kmod
    ];
    text = ''
      intf="''${1:-}"
      [ -n "$intf" ] || exit 0
      [ -d "/sys/bus/usb/devices/$intf" ] || exit 0

      modprobe cdc_mbim || true

      if [ -L "/sys/bus/usb/drivers/option/$intf" ]; then
        printf '%s' "$intf" > /sys/bus/usb/drivers/option/unbind || true
      fi

      if [ ! -e "/sys/bus/usb/devices/$intf/driver" ] && [ -w /sys/bus/usb/drivers/cdc_mbim/bind ]; then
        printf '%s' "$intf" > /sys/bus/usb/drivers/cdc_mbim/bind || true
      fi
    '';
  };

  lteFailover = pkgs.writeShellApplication {
    name = "lte-failover";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.modemmanager
      pkgs.networkmanager
      pkgs.util-linux
    ];
    text = ''
      export LC_ALL=C

      log() {
        logger -t lte-auto-switch "$*"
      }

      # Ignore Wi-Fi AP / shared connections (e.g. mobile hotspot) and
      # non-activated (e.g. stuck `activating`) profiles so an incomplete Wi-Fi
      # attempt does not block LTE failover.
      has_non_mobile_uplink() {
        local uuid type state mode ipv4_method
        while IFS=: read -r uuid type state; do
          [ "$state" = "activated" ] || continue
          case "$type" in
            802-11-wireless | 802-3-ethernet) ;;
            *) continue ;;
          esac
          mode="$(nmcli -g 802-11-wireless.mode connection show uuid "$uuid" 2>/dev/null || true)"
          ipv4_method="$(nmcli -g ipv4.method connection show uuid "$uuid" 2>/dev/null || true)"
          if [ "$mode" = "ap" ] || [ "$ipv4_method" = "shared" ]; then
            continue
          fi
          return 0
        done < <(nmcli -t -f UUID,TYPE,STATE connection show --active 2>/dev/null || true)
        return 1
      }

      has_active_gsm() {
        nmcli -t -f TYPE connection show --active 2>/dev/null | grep -qx 'gsm'
      }

      wait_for_modem_ready() {
        local _ state
        for _ in $(seq 1 15); do
          if mmcli -L 2>/dev/null | grep -q '/org/freedesktop/ModemManager1/Modem/'; then
            state="$(mmcli -m any 2>/dev/null | awk -F: '/\|[[:space:]]+state:/ { gsub(/[[:space:]]/, "", $2); print $2; exit }')"
            case "$state" in
              registered | enabled | searching | disabled)
                # Give NetworkManager's auto-enable step a moment to settle if it just probed.
                [ "$state" = "disabled" ] && sleep 2
                return 0
                ;;
            esac
          fi
          sleep 2
        done
        return 1
      }

      set_lte_power() {
        local mode="$1"
        local dev
        if [ "$mode" = "auto" ]; then
          # MBIM modems require `--disable` before `--set-power-low` so the
          # cellular RF actually powers down while Wi-Fi/wired is active.
          mmcli -m any --disable >/dev/null 2>&1 || true
          mmcli -m any --set-power-low >/dev/null 2>&1 || true
        fi
        for dev in /sys/bus/usb/devices/*; do
          [ -f "$dev/idVendor" ] && [ -f "$dev/idProduct" ] || continue
          if [ "$(cat "$dev/idVendor")" = "1bc7" ] && [ "$(cat "$dev/idProduct")" = "1900" ]; then
            [ -w "$dev/power/control" ] && printf '%s\n' "$mode" > "$dev/power/control" 2>/dev/null || true
          fi
        done
        if [ "$mode" = "on" ]; then
          mmcli -m any --set-power-on >/dev/null 2>&1 || true
          mmcli -m any --enable >/dev/null 2>&1 || true
        fi
      }

      # Debounce so brief Wi-Fi roams / re-auths do not spin up LTE unnecessarily.
      sleep 8

      if has_non_mobile_uplink; then
        wait_for_modem_ready || true
        set_lte_power auto
        exit 0
      fi

      if [ "$(nmcli radio wwan 2>/dev/null || true)" != "enabled" ]; then
        log "WWAN radio is disabled; skipping LTE failover"
        wait_for_modem_ready || true
        set_lte_power auto
        exit 0
      fi

      if has_active_gsm; then
        set_lte_power on
        exit 0
      fi

      # Wake USB + cellular RF before probing / connecting LTE.
      set_lte_power on

      # On cold boot / resume, ModemManager may still be probing Telit LN940.
      gsm_ready=0
      for _ in $(seq 1 10); do
        if has_non_mobile_uplink; then
          exit 0
        fi
        if nmcli -t -f TYPE,STATE device status 2>/dev/null \
          | awk -F: '$1 == "gsm" && ($2 == "disconnected" || $2 == "connected") { found = 1; exit } END { exit (found ? 0 : 1) }'
        then
          gsm_ready=1
          break
        fi
        sleep 2
      done

      if [ "$gsm_ready" -ne 1 ] || has_non_mobile_uplink || has_active_gsm; then
        exit 0
      fi

      # Prefer the declarative ensureProfiles entry if a legacy /etc duplicate exists.
      target_uuid="$(
        nmcli -t -f UUID,TYPE,NAME,FILENAME connection show 2>/dev/null \
          | awk -F: '$2 == "gsm" && $3 == "lte-povo" && $4 ~ /^\/(var\/)?run\/NetworkManager\// { print $1; exit }'
      )"
      if [ -z "$target_uuid" ]; then
        target_uuid="$(
          nmcli -t -f UUID,TYPE,NAME connection show 2>/dev/null \
            | awk -F: '$2 == "gsm" && $3 == "lte-povo" { print $1; exit }'
        )"
      fi

      if [ -n "$target_uuid" ]; then
        log "no Wi-Fi/wired uplink; bringing up lte-povo ($target_uuid)"
        nmcli connection up uuid "$target_uuid" >/dev/null 2>&1 \
          || log "failed to bring up lte-povo ($target_uuid)"
      fi
    '';
  };

  lteReset = pkgs.writeShellApplication {
    name = "lte-reset";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
      lteBindMbim
    ];
    text = ''
      if [ "$(id -u)" -ne 0 ]; then
        exec /run/wrappers/bin/sudo "$0" "$@"
      fi

      found=0
      for dev in /sys/bus/usb/devices/*; do
        [ -f "$dev/idVendor" ] && [ -f "$dev/idProduct" ] || continue
        if [ "$(cat "$dev/idVendor")" = "1bc7" ] && [ "$(cat "$dev/idProduct")" = "1900" ]; then
          found=1
          echo "Resetting Telit LN940 at $dev ..."
          echo 0 > "$dev/authorized"
          sleep 1
          echo 1 > "$dev/authorized"
          # Re-authorizing reverts to factory config 2 (cdc_ether) without firing
          # an ACTION=="add" udev event, so switch back to config 3 (MBIM) explicitly.
          sleep 1
          if [ -w "$dev/bConfigurationValue" ] && [ "$(cat "$dev/bConfigurationValue")" != "3" ]; then
            echo 3 > "$dev/bConfigurationValue"
          fi
          if [ -w "$dev/power/control" ]; then
            echo on > "$dev/power/control"
          fi
          sleep 1
          for intf in "$dev":*; do
            [ -f "$intf/bInterfaceClass" ] && [ -f "$intf/bInterfaceSubClass" ] || continue
            if [ "$(cat "$intf/bInterfaceClass")" = "02" ] && [ "$(cat "$intf/bInterfaceSubClass")" = "0e" ]; then
              lte-bind-mbim "$(basename "$intf")"
            fi
          done
        fi
      done

      if [ "$found" -eq 0 ]; then
        echo "Telit LN940 (1bc7:1900) not found under /sys/bus/usb/devices" >&2
        exit 1
      fi

      echo "Restarting systemd-resolved ..."
      systemctl restart systemd-resolved
      systemctl restart --no-block lte-failover.service || true
      echo "Done. ModemManager will re-detect the MBIM modem (lte-povo connects automatically when offline)."
    '';
  };
in
{
  # Disable USB 3.0 LPM (U1/U2) for Telit LN940: device-initiated U1 fails on
  # this host.
  boot.kernelParams = [ "usbcore.quirks=1bc7:1900:k" ];

  # Ensure `cdc_mbim` registers before `option` so `option`'s wildcard match for
  # 1bc7:1900 does not claim the MBIM control interface (class 02/0e/00).
  boot.kernelModules = [ "cdc_mbim" ];
  boot.extraModprobeConfig = ''
    softdep option pre: cdc_mbim
  '';

  networking.modemmanager.enable = true;
  # NixOS does not add ModemManager to multi-user.target.wants, and
  # NetworkManager only listens on D-Bus without triggering activation.
  systemd.services.ModemManager.wantedBy = [ "multi-user.target" ];

  environment.systemPackages = [ lteReset ];

  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="1bc7", ATTR{idProduct}=="1900", ATTR{bConfigurationValue}!="3", RUN+="${pkgs.bash}/bin/sh -c 'echo 3 > /sys$env{DEVPATH}/bConfigurationValue'"
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="1bc7", ATTR{idProduct}=="1900", TEST=="power/control", ATTR{power/control}="on"
    ACTION=="add|bind", SUBSYSTEM=="usb", DRIVER=="option", ATTRS{idVendor}=="1bc7", ATTRS{idProduct}=="1900", ATTR{bInterfaceClass}=="02", ATTR{bInterfaceSubClass}=="0e", ATTR{bInterfaceProtocol}=="00", RUN+="${lteBindMbim}/bin/lte-bind-mbim %k"
  '';

  # Keep LTE disconnected while Wi-Fi or wired Ethernet is up so a cellular
  # link cannot hold stale IPv6 default routes or DNS servers alongside Wi-Fi.
  # `lte-failover.service` brings `lte-povo` up after an 8s debounce when no
  # Wi-Fi/wired uplink is connected.
  systemd.services.lte-failover = {
    description = "Bring up LTE (lte-povo) when no Wi-Fi or wired uplink is active";
    after = [
      "NetworkManager.service"
      "ModemManager.service"
      "suspend.target"
      "hibernate.target"
      "hybrid-sleep.target"
      "suspend-then-hibernate.target"
    ];
    wants = [
      "NetworkManager.service"
      "ModemManager.service"
    ];
    wantedBy = [
      "multi-user.target"
      "suspend.target"
      "hibernate.target"
      "hybrid-sleep.target"
      "suspend-then-hibernate.target"
    ];
    restartIfChanged = false;
    serviceConfig = {
      Type = "simple";
      ExecStart = "${lteFailover}/bin/lte-failover";
    };
  };

  networking.networkmanager.dispatcherScripts = [
    {
      source = pkgs.writeShellScript "85-lte-auto-switch" ''
        set -euo pipefail
        export LC_ALL=C
        export PATH="${
          lib.makeBinPath [
            pkgs.coreutils
            pkgs.gawk
            pkgs.modemmanager
            pkgs.networkmanager
            pkgs.systemd
            pkgs.util-linux
          ]
        }:$PATH"

        iface="''${1:-}"
        action="''${2:-}"

        case "$action" in
          up | down) ;;
          *) exit 0 ;;
        esac

        case "$iface" in
          lo | CloudflareWARP | tailscale* | docker* | podman* | veth* | br-* | virbr* | vboxnet* | tun* | tap*)
            exit 0
            ;;
        esac

        log() {
          logger -t lte-auto-switch "$*"
        }

        # Ignore Wi-Fi AP / shared connections (e.g. mobile hotspot) and
        # non-activated (e.g. stuck `activating`) profiles so a failing Wi-Fi
        # attempt does not tear down an active GSM uplink.
        has_non_mobile_uplink() {
          local uuid type state mode ipv4_method
          while IFS=: read -r uuid type state; do
            [ "$state" = "activated" ] || continue
            case "$type" in
              802-11-wireless | 802-3-ethernet) ;;
              *) continue ;;
            esac
            mode="$(nmcli -g 802-11-wireless.mode connection show uuid "$uuid" 2>/dev/null || true)"
            ipv4_method="$(nmcli -g ipv4.method connection show uuid "$uuid" 2>/dev/null || true)"
            if [ "$mode" = "ap" ] || [ "$ipv4_method" = "shared" ]; then
              continue
            fi
            return 0
          done < <(nmcli -t -f UUID,TYPE,STATE connection show --active 2>/dev/null || true)
          return 1
        }

        set_lte_power() {
          local mode="$1"
          local dev
          if [ "$mode" = "auto" ]; then
            mmcli -m any --disable >/dev/null 2>&1 || true
            mmcli -m any --set-power-low >/dev/null 2>&1 || true
          fi
          for dev in /sys/bus/usb/devices/*; do
            [ -f "$dev/idVendor" ] && [ -f "$dev/idProduct" ] || continue
            if [ "$(cat "$dev/idVendor")" = "1bc7" ] && [ "$(cat "$dev/idProduct")" = "1900" ]; then
              [ -w "$dev/power/control" ] && printf '%s\n' "$mode" > "$dev/power/control" 2>/dev/null || true
            fi
          done
          if [ "$mode" = "on" ]; then
            mmcli -m any --set-power-on >/dev/null 2>&1 || true
            mmcli -m any --enable >/dev/null 2>&1 || true
          fi
        }

        disconnect_gsm() {
          local uuid type name
          while IFS=: read -r uuid type name; do
            [ "$type" = "gsm" ] || continue
            log "Wi-Fi/wired active ($iface $action); disconnecting GSM '$name' ($uuid)"
            nmcli connection down uuid "$uuid" >/dev/null 2>&1 || true
          done < <(nmcli -t -f UUID,TYPE,NAME connection show --active 2>/dev/null || true)
        }

        if [ "$action" = "up" ]; then
          if has_non_mobile_uplink; then
            disconnect_gsm
            set_lte_power auto
            # Let lte-failover run asynchronously in case ModemManager is still
            # probing the modem at boot (its non-mobile branch waits and powers RF low).
            systemctl restart --no-block lte-failover.service >/dev/null 2>&1 || true
          fi
        elif [ "$action" = "down" ]; then
          # Do not re-dial LTE when a GSM interface itself was disconnected.
          case "$iface" in
            wwp* | wwan* | cdc-wdm*) exit 0 ;;
          esac

          dev_type="$(
            nmcli -t -f GENERAL.DEVICE,GENERAL.IP-IFACE,GENERAL.TYPE device show 2>/dev/null \
              | awk -F: -v target="$iface" '
                  /^GENERAL\.DEVICE:/ { d = $2 }
                  /^GENERAL\.IP-IFACE:/ { ip = $2 }
                  /^GENERAL\.TYPE:/ { t = $2 }
                  /^$/ { if (d == target || ip == target) { print t; exit }; d = ""; ip = ""; t = "" }
                  END { if (d == target || ip == target) print t }
                '
          )"
          case "$dev_type" in
            wifi | ethernet | "")
              if ! has_non_mobile_uplink; then
                systemctl restart --no-block lte-failover.service >/dev/null 2>&1 || true
              fi
              ;;
          esac
        fi
      '';
    }
  ];

  # Remove any legacy imperative /etc lte-povo profile (which can carry
  # autoconnect=true and fight lte-failover / 85-lte-auto-switch).
  systemd.tmpfiles.rules = [
    "r /etc/NetworkManager/system-connections/lte-povo*.nmconnection"
  ];

  networking.networkmanager.ensureProfiles.profiles.lte-povo = {
    connection = {
      id = "lte-povo";
      type = "gsm";
      # Managed by lte-failover.service / 85-lte-auto-switch so LTE stays off
      # while Wi-Fi or wired Ethernet is connected.
      autoconnect = false;
    };
    gsm.apn = "povo.jp";
    ipv4 = {
      method = "auto";
      route-metric = 700;
      dns-priority = 200;
    };
    ipv6 = {
      method = "auto";
      route-metric = 700;
      dns-priority = 200;
    };
  };
}
