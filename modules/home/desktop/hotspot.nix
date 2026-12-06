# Mobile hotspot CLI (`hotspot`) backed by NetworkManager (`ipv4.method = shared`,
# `802-11-wireless.mode = ap`, fixed 10.42.0.1/24 subnet matching the firewall rules
# in modules/nixos/core/default.nix).
{
  lib,
  pkgs,
  ...
}:

let
  hotspotPkg = pkgs.writeShellApplication {
    name = "hotspot";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.gnused
      pkgs.iproute2
      pkgs.jq
      pkgs.libnotify
      pkgs.networkmanager
      pkgs.openssl
      pkgs.qrencode
    ];
    text = ''
      set -euo pipefail
      export LC_ALL=C

      CON_NAME="mobile-hotspot"
      SUBNET_CIDR="10.42.0.1/24"
      DEFAULT_BAND="bg"

      usage() {
        cat <<'EOF'
      Usage: hotspot <command> [options]

      Commands:
        on [--ssid NAME] [--password PASS] [--band bg|a]
            Start mobile hotspot (creates profile with random WPA2 password on first run)
        off
            Stop mobile hotspot
        toggle
            Toggle mobile hotspot ON/OFF
        status [--json]
            Show hotspot state, SSID, password, interface, and connected clients
        qr
            Print Wi-Fi QR code in the terminal
        config [--ssid NAME] [--password PASS] [--band bg|a]
            Update saved hotspot profile without starting it
      EOF
      }

      notify() {
        local title="$1"
        local body="$2"
        if [ -n "''${WAYLAND_DISPLAY:-}" ] || [ -n "''${DISPLAY:-}" ]; then
          notify-send -a "network" -i "network-wireless-hotspot-symbolic" "$title" "$body" >/dev/null 2>&1 || true
        fi
      }

      find_wifi_device() {
        nmcli -t -f DEVICE,TYPE device status 2>/dev/null \
          | awk -F: '$2 == "wifi" { print $1; exit }'
      }

      profile_exists() {
        nmcli -t -f NAME connection show 2>/dev/null | grep -Fxq "$CON_NAME"
      }

      is_active() {
        nmcli -t -f NAME connection show --active 2>/dev/null | grep -Fxq "$CON_NAME"
      }

      active_iface() {
        nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null \
          | awk -F: -v name="$CON_NAME" '$1 == name { print $2; exit }'
      }

      get_ssid() {
        nmcli -g 802-11-wireless.ssid connection show "$CON_NAME" 2>/dev/null || true
      }

      get_password() {
        nmcli -s -g 802-11-wireless-security.psk connection show "$CON_NAME" 2>/dev/null || true
      }

      get_band() {
        nmcli -g 802-11-wireless.band connection show "$CON_NAME" 2>/dev/null || true
      }

      generate_password() {
        openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 12
      }

      default_ssid() {
        local host
        host="$(tr -d ' \t\r\n' < /proc/sys/kernel/hostname 2>/dev/null || true)"
        printf '%s-hotspot' "''${host:-nixos}"
      }

      ensure_profile() {
        local req_ssid="''${1:-}"
        local req_pass="''${2:-}"
        local req_band="''${3:-}"
        local wifi_dev

        if [ -n "$req_pass" ] && [ "''${#req_pass}" -lt 8 ]; then
          echo "Error: WPA2 password must be at least 8 characters." >&2
          exit 1
        fi

        if [ -n "$req_band" ] && [ "$req_band" != "bg" ] && [ "$req_band" != "a" ]; then
          echo "Error: --band must be 'bg' (2.4 GHz) or 'a' (5 GHz)." >&2
          exit 1
        fi

        if ! profile_exists; then
          wifi_dev="$(find_wifi_device)"
          if [ -z "$wifi_dev" ]; then
            echo "Error: no Wi-Fi device found." >&2
            exit 1
          fi
          local ssid="''${req_ssid:-$(default_ssid)}"
          local pass="''${req_pass:-$(generate_password)}"
          local band="''${req_band:-$DEFAULT_BAND}"

          nmcli connection add \
            type wifi \
            ifname "$wifi_dev" \
            con-name "$CON_NAME" \
            autoconnect no \
            ssid "$ssid" \
            802-11-wireless.mode ap \
            802-11-wireless.band "$band" \
            ipv4.method shared \
            ipv4.addresses "$SUBNET_CIDR" \
            ipv6.method ignore \
            wifi-sec.key-mgmt wpa-psk \
            wifi-sec.psk "$pass" >/dev/null
          return 0
        fi

        local -a mod_args=()
        if [ -n "$req_ssid" ]; then
          mod_args+=(802-11-wireless.ssid "$req_ssid")
        fi
        if [ -n "$req_pass" ]; then
          mod_args+=(wifi-sec.psk "$req_pass")
        fi
        if [ -n "$req_band" ]; then
          mod_args+=(802-11-wireless.band "$req_band")
        fi
        if [ "''${#mod_args[@]}" -gt 0 ]; then
          nmcli connection modify "$CON_NAME" "''${mod_args[@]}"
        fi
      }

      count_clients() {
        local iface="$1"
        if [ -z "$iface" ]; then
          echo 0
          return
        fi
        ip -4 neigh show dev "$iface" 2>/dev/null \
          | awk '$1 ~ /^10\.42\.0\./ && ($NF == "REACHABLE" || $NF == "STALE" || $NF == "DELAY" || $NF == "PROBE") { c++ } END { print c + 0 }'
      }

      escape_qr_field() {
        printf '%s' "$1" | sed 's/\\/\\\\/g; s/;/\\;/g; s/,/\\,/g; s/"/\\"/g; s/:/\\:/g'
      }

      parse_config_flags() {
        OPT_SSID=""
        OPT_PASS=""
        OPT_BAND=""
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --ssid)
              OPT_SSID="''${2:?--ssid requires a value}"
              shift 2
              ;;
            --password | --pass)
              OPT_PASS="''${2:?--password requires a value}"
              shift 2
              ;;
            --band)
              OPT_BAND="''${2:?--band requires a value}"
              shift 2
              ;;
            -h | --help)
              usage
              exit 0
              ;;
            *)
              echo "Unknown option: $1" >&2
              usage >&2
              exit 1
              ;;
          esac
        done
      }

      cmd_on() {
        parse_config_flags "$@"

        local wifi_dev
        wifi_dev="$(find_wifi_device)"
        if [ -z "$wifi_dev" ]; then
          echo "Error: no Wi-Fi device found." >&2
          notify "ホットスポット起動失敗" "Wi-Fi デバイスが見つかりません"
          exit 1
        fi

        if [ "$(nmcli radio wifi 2>/dev/null || true)" != "enabled" ]; then
          nmcli radio wifi on
        fi

        ensure_profile "$OPT_SSID" "$OPT_PASS" "$OPT_BAND"

        # Ensure interface binding matches the current Wi-Fi device.
        nmcli connection modify "$CON_NAME" connection.interface-name "$wifi_dev"

        if is_active; then
          nmcli connection down "$CON_NAME" >/dev/null 2>&1 || true
        fi

        if ! nmcli connection up "$CON_NAME" >/dev/null; then
          notify "ホットスポット起動失敗" "NetworkManager で AP を開始できませんでした"
          exit 1
        fi

        local ssid pass
        ssid="$(get_ssid)"
        pass="$(get_password)"
        notify "モバイルホットスポット開始" "SSID: $ssid\nPW: $pass"
        printf 'Hotspot started\n  SSID:     %s\n  Password: %s\n  Subnet:   %s\n' "$ssid" "$pass" "$SUBNET_CIDR"
      }

      cmd_off() {
        if ! is_active; then
          echo "Hotspot is already off."
          return 0
        fi
        nmcli connection down "$CON_NAME" >/dev/null
        notify "モバイルホットスポット停止" "ホットスポットをオフにしました"
        echo "Hotspot stopped."
      }

      cmd_toggle() {
        if is_active; then
          cmd_off
        else
          cmd_on "$@"
        fi
      }

      cmd_config() {
        parse_config_flags "$@"
        ensure_profile "$OPT_SSID" "$OPT_PASS" "$OPT_BAND"
        local ssid pass band
        ssid="$(get_ssid)"
        pass="$(get_password)"
        band="$(get_band)"
        printf 'Hotspot profile updated\n  SSID:     %s\n  Password: %s\n  Band:     %s\n' "$ssid" "$pass" "''${band:-$DEFAULT_BAND}"
        if is_active; then
          echo "Note: hotspot is currently active; run 'hotspot on' to apply changes."
        fi
      }

      cmd_status() {
        local as_json=0
        if [ "''${1:-}" = "--json" ]; then
          as_json=1
        fi

        local wifi_dev active iface ssid pass band clients wifi_avail
        wifi_dev="$(find_wifi_device)"
        if [ -n "$wifi_dev" ]; then
          wifi_avail=true
        else
          wifi_avail=false
        fi

        if is_active; then
          active=true
          iface="$(active_iface)"
        else
          active=false
          iface="$wifi_dev"
        fi

        if profile_exists; then
          ssid="$(get_ssid)"
          pass="$(get_password)"
          band="$(get_band)"
        else
          ssid="$(default_ssid)"
          pass=""
          band="$DEFAULT_BAND"
        fi

        if [ "$active" = "true" ]; then
          clients="$(count_clients "$iface")"
        else
          clients=0
        fi

        if [ "$as_json" -eq 1 ]; then
          jq -nc \
            --argjson active "$active" \
            --argjson wifiAvailable "$wifi_avail" \
            --argjson clients "$clients" \
            --arg ssid "$ssid" \
            --arg password "$pass" \
            --arg band "''${band:-$DEFAULT_BAND}" \
            --arg iface "$iface" \
            --arg ip "10.42.0.1" \
            '{
              active: $active,
              wifiAvailable: $wifiAvailable,
              ssid: $ssid,
              password: $password,
              band: $band,
              iface: $iface,
              ip: $ip,
              clients: $clients
            }'
          return 0
        fi

        if [ "$active" = "true" ]; then
          printf 'Status:   ACTIVE\n'
          printf 'SSID:     %s\n' "$ssid"
          printf 'Password: %s\n' "$pass"
          printf 'Band:     %s\n' "''${band:-$DEFAULT_BAND}"
          printf 'Device:   %s (10.42.0.1/24)\n' "$iface"
          printf 'Clients:  %s\n' "$clients"
          if [ "$clients" -gt 0 ]; then
            echo ""
            echo "Connected clients:"
            ip -4 neigh show dev "$iface" 2>/dev/null \
              | awk '$1 ~ /^10\.42\.0\./ && ($NF == "REACHABLE" || $NF == "STALE" || $NF == "DELAY" || $NF == "PROBE") { printf "  %-15s %s (%s)\n", $1, $5, $NF }'
          fi
        else
          printf 'Status:   INACTIVE\n'
          printf 'SSID:     %s\n' "$ssid"
          if [ -n "$pass" ]; then
            printf 'Password: %s\n' "$pass"
          else
            printf 'Password: (generated on first start)\n'
          fi
          printf 'Band:     %s\n' "''${band:-$DEFAULT_BAND}"
        fi
      }

      cmd_qr() {
        if ! profile_exists; then
          ensure_profile "" "" ""
        fi
        local ssid pass esc_ssid esc_pass
        ssid="$(get_ssid)"
        pass="$(get_password)"
        esc_ssid="$(escape_qr_field "$ssid")"
        esc_pass="$(escape_qr_field "$pass")"

        printf 'SSID:     %s\nPassword: %s\n\n' "$ssid" "$pass"
        qrencode -t ANSIUTF8 "WIFI:T:WPA;S:''${esc_ssid};P:''${esc_pass};;"
      }

      cmd="''${1:-status}"
      shift || true

      case "$cmd" in
        on | start | up) cmd_on "$@" ;;
        off | stop | down) cmd_off "$@" ;;
        toggle) cmd_toggle "$@" ;;
        status) cmd_status "$@" ;;
        qr) cmd_qr "$@" ;;
        config) cmd_config "$@" ;;
        -h | --help | help) usage ;;
        *)
          echo "Unknown command: $cmd" >&2
          usage >&2
          exit 1
          ;;
      esac
    '';
  };
in
{
  options.mitac.hotspot.package = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    default = hotspotPkg;
    description = "Mobile hotspot CLI wrapper (`hotspot`).";
  };

  config = {
    home.packages = [ hotspotPkg ];
  };
}
