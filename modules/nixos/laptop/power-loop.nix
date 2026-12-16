# Autonomous power/system improvement loop helpers (`power-probe` and `power-loop-apply`).
#
# Provides narrow, Nix-store-pinned root helpers via NOPASSWD sudo so AI agents
# can measure Intel RAPL / Package C-states / i915 DMC and safely apply or
# roll back non-kernel NixOS generations without exposing unrestricted root.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (import ../../../lib/machine.nix) repoPath hiraginoDir lolifoxArchive;
  defaultHost = config.networking.hostName;

  # Read-only root telemetry probe: samples battery, Intel RAPL, pmc_core
  # Package C-states & LTR, i915 DMC, display/backlight, LTE RF, active
  # PCI/USB devices, top CPU processes, top IRQs, and kernel health.
  powerProbeRoot = pkgs.writeShellApplication {
    name = "power-probe-root";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.jq
      pkgs.modemmanager
      pkgs.power-profiles-daemon
      pkgs.procps
      pkgs.systemd
      pkgs.util-linux
    ];
    text = ''
      set -euo pipefail
      export LC_ALL=C

      DURATION="''${1:-10}"
      case "$DURATION" in
        "" | *[!0-9]*)
          echo "usage: power-probe-root [duration_sec 1..60]" >&2
          exit 2
          ;;
      esac
      if [ "$DURATION" -lt 1 ] || [ "$DURATION" -gt 60 ]; then
        echo "duration_sec must be between 1 and 60" >&2
        exit 2
      fi

      read_rapl() {
        local d
        for d in /sys/class/powercap/intel-rapl* /sys/class/powercap/intel-rapl*/*; do
          [ -f "$d/energy_uj" ] && [ -f "$d/name" ] || continue
          [ -L "$d" ] && continue
          printf '%s|%s\n' "$(cat "$d/name" 2>/dev/null || echo unknown)" "$(cat "$d/energy_uj" 2>/dev/null || echo 0)"
        done | sort -u
      }

      read_proc_ticks() {
        local f pid
        for f in /proc/[0-9]*/stat; do
          [ -r "$f" ] || continue
          pid="''${f#/proc/}"
          pid="''${pid%/stat}"
          awk -v pid="$pid" '{
            line=$0
            rp=match(line, /\)[^)]*$/)
            if (rp == 0) next
            lp=index(line, "(")
            comm=substr(line, lp+1, rp-lp-1)
            rest=substr(line, rp+2)
            n=split(rest, a, " ")
            if (n >= 13) printf "%s %d %s\n", pid, a[12]+a[13], comm
          }' "$f" 2>/dev/null || true
        done
      }

      read_pkg_cstates() {
        if [ -r /sys/kernel/debug/pmc_core/package_cstate_show ]; then
          awk -F: '/^Package C/ {
            k=$1; gsub(/[[:space:]]+/, "", k);
            v=$2; gsub(/[[:space:]]+/, "", v);
            print k, v
          }' /sys/kernel/debug/pmc_core/package_cstate_show 2>/dev/null || true
        fi
      }

      bat_dir=""
      for b in /sys/class/power_supply/BAT*; do
        [ -d "$b" ] && { bat_dir="$b"; break; }
      done

      ncpus="$(find /sys/devices/system/cpu -maxdepth 1 -type d -name 'cpu[0-9]*' | wc -l)"
      clk="$(getconf CLK_TCK)"

      r0="$(read_rapl)"
      p0="$(read_proc_ticks)"
      i0="$(cat /proc/interrupts)"
      c0="$(read_pkg_cstates)"
      t0="$(date +%s%N)"

      bat_samples=""
      for _ in $(seq 1 "$DURATION"); do
        if [ -n "$bat_dir" ] && [ -r "$bat_dir/power_now" ]; then
          w="$(cat "$bat_dir/power_now" 2>/dev/null || echo 0)"
          bat_samples="$bat_samples $(awk -v w="$w" 'BEGIN{printf "%.3f", w/1000000}')"
        fi
        sleep 1
      done

      t1="$(date +%s%N)"
      r1="$(read_rapl)"
      p1="$(read_proc_ticks)"
      i1="$(cat /proc/interrupts)"
      c1="$(read_pkg_cstates)"
      dt="$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.3f", (b-a)/1e9}')"

      bat_status="unknown"
      bat_cap=0
      if [ -n "$bat_dir" ]; then
        bat_status="$(cat "$bat_dir/status" 2>/dev/null || echo unknown)"
        bat_cap="$(cat "$bat_dir/capacity" 2>/dev/null || echo 0)"
      fi
      bat_stats="$(printf '%s\n' "$bat_samples" | awk '{
        if (NF == 0) { printf "0 0 0\n"; exit }
        s=0; min=$1; max=$1;
        for (i=1; i<=NF; i++) { s+=$i; if ($i<min) min=$i; if ($i>max) max=$i }
        printf "%.3f %.3f %.3f\n", s/NF, min, max
      }')"
      read -r bat_avg bat_min bat_max <<< "$bat_stats"

      rapl_json="$(awk -F'|' -v dt="$dt" '
        NR==FNR { a[$1]=$2; next }
        {
          if ($1 in a) {
            duj = $2 - a[$1]; if (duj < 0) duj = 0;
            w[$1] = duj / (dt * 1e6);
          }
        }
        END {
          psys = ("psys" in w) ? w["psys"] : 0;
          pkg  = ("package-0" in w) ? w["package-0"] : 0;
          core = ("core" in w) ? w["core"] : 0;
          uncore = (pkg > core) ? (pkg - core) : 0;
          plat = (psys > pkg) ? (psys - pkg) : 0;
          printf "{\"psys_w\":%.3f,\"package_w\":%.3f,\"core_w\":%.3f,\"uncore_w\":%.3f,\"platform_w\":%.3f}", psys, pkg, core, uncore, plat;
        }
      ' <(printf '%s\n' "$r0") <(printf '%s\n' "$r1"))"

      pcstate_json="$(awk -v dt="$dt" '
        NR==FNR { a[$1]=$2; next }
        {
          if ($1 in a) {
            d = $2 - a[$1]; if (d < 0) d = 0;
            vals[$1] = d;
          }
        }
        END {
          total_us = dt * 1e6;
          c10 = ("PackageC10" in vals) ? vals["PackageC10"] : 0;
          c8  = ("PackageC8" in vals) ? vals["PackageC8"] : 0;
          c6  = ("PackageC6" in vals) ? vals["PackageC6"] : 0;
          c3  = ("PackageC3" in vals) ? vals["PackageC3"] : 0;
          c2  = ("PackageC2" in vals) ? vals["PackageC2"] : 0;
          printf "{\"c2_us\":%d,\"c3_us\":%d,\"c6_us\":%d,\"c8_us\":%d,\"c10_us\":%d,\"pc10_pct\":%.1f}",
            c2, c3, c6, c8, c10, (total_us > 0 ? (c10 / total_us * 100) : 0);
        }
      ' <(printf '%s\n' "$c0") <(printf '%s\n' "$c1"))"

      dc5=0
      dc6=0
      for dmc in /sys/kernel/debug/dri/*/i915_dmc_info; do
        [ -r "$dmc" ] || continue
        dc5="$(awk -F: '/DC3 -> DC5 count/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$dmc" 2>/dev/null || echo 0)"
        dc6="$(awk -F: '/DC5 -> DC6 count/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$dmc" 2>/dev/null || echo 0)"
        break
      done

      bl_bright="$(cat /sys/class/backlight/intel_backlight/brightness 2>/dev/null || echo 0)"
      bl_actual="$(cat /sys/class/backlight/intel_backlight/actual_brightness 2>/dev/null || echo 0)"
      bl_max="$(cat /sys/class/backlight/intel_backlight/max_brightness 2>/dev/null || echo 0)"
      bl_power="$(cat /sys/class/backlight/intel_backlight/bl_power 2>/dev/null || echo -1)"
      dpms_state="$(cat /sys/class/drm/card*-eDP-1/dpms 2>/dev/null | head -n1 || echo unknown)"

      mm_out="$(mmcli -m any 2>/dev/null || true)"
      lte_state="$(printf '%s\n' "$mm_out" | awk -F: '/\|[[:space:]]+state:/ { gsub(/[[:space:]]/, "", $2); print $2; exit }')"
      lte_pwr="$(printf '%s\n' "$mm_out" | awk -F: '/\|[[:space:]]+power state:/ { gsub(/[[:space:]]/, "", $2); print $2; exit }')"
      lte_tech="$(printf '%s\n' "$mm_out" | awk -F: '/\|[[:space:]]+access tech:/ { gsub(/[[:space:]]/, "", $2); print $2; exit }')"

      top_procs_json="$(awk -v dt="$dt" -v clk="$clk" '
        NR==FNR { a[$1]=$2; next }
        {
          pid=$1; t=$2; $1=""; $2=""; sub(/^  /,"");
          d = t - (pid in a ? a[pid] : 0);
          if (d > 0) {
            pct = (d / clk) / dt * 100;
            printf "%.2f\t%s\t%s\n", pct, pid, $0;
          }
        }
      ' <(printf '%s\n' "$p0") <(printf '%s\n' "$p1") | sort -rn | head -n 12 | jq -Rn '
        [inputs | split("\t") | {cpu_pct: (.[0] | tonumber), pid: (.[1] | tonumber), comm: .[2]}]
      ')"

      top_irqs_json="$(awk -v dt="$dt" -v n="$ncpus" '
        NR==FNR {
          if (FNR==1) next;
          irq=$1; sub(/:$/,"",irq);
          if (NF < n+2) next;
          s=0; for(i=2;i<=n+1;i++) s+=$i;
          desc=""; for(i=n+2;i<=NF;i++) desc=desc (i>n+2?" ":"") $i;
          a[irq]=s; d[irq]=desc; next;
        }
        FNR>1 {
          irq=$1; sub(/:$/,"",irq);
          if (NF < n+2) next;
          s=0; for(i=2;i<=n+1;i++) s+=$i;
          if (irq in a) {
            rate=(s-a[irq])/dt;
            if (rate >= 2.0) printf "%.1f\t%s\t%s\n", rate, irq, d[irq];
          }
        }
      ' <(printf '%s\n' "$i0") <(printf '%s\n' "$i1") | sort -rn | head -n 10 | jq -Rn '
        [inputs | split("\t") | {per_sec: (.[0] | tonumber), irq: .[1], desc: .[2]}]
      ')"

      pci_active_json="$(for d in /sys/bus/pci/devices/*; do
        [ -r "$d/power/runtime_status" ] || continue
        [ "$(cat "$d/power/runtime_status")" = "active" ] || continue
        drv="$(basename "$(readlink "$d/driver" 2>/dev/null || echo -)")"
        printf '%s\t%s\t%s\n' "$(basename "$d")" "$drv" "$(cat "$d/power/control" 2>/dev/null || echo ?)"
      done | jq -Rn '[inputs | split("\t") | {addr: .[0], driver: .[1], control: .[2]}]')"

      usb_active_json="$(for d in /sys/bus/usb/devices/*; do
        [ -f "$d/product" ] || continue
        [ "$(cat "$d/power/runtime_status" 2>/dev/null || true)" = "active" ] || continue
        printf '%s\t%s\t%s\n' "$(basename "$d")" "$(cat "$d/product" 2>/dev/null || echo ?)" "$(cat "$d/power/control" 2>/dev/null || echo ?)"
      done | jq -Rn '[inputs | split("\t") | {dev: .[0], product: .[1], control: .[2]}]')"

      d_state_count="$(ps -eo stat= | awk '$1 ~ /D/ { c++ } END { print c+0 }')"
      aer_badtlp="$(journalctl -k -b --no-pager 2>/dev/null | grep -c 'BadTLP' || true)"
      i915_hangs="$(journalctl -k -b --no-pager 2>/dev/null | grep -c 'GPU HANG' || true)"
      power_profile="$(powerprofilesctl get 2>/dev/null || echo unknown)"
      cur_sys="$(basename "$(readlink -f /run/current-system)")"

      jq -n \
        --arg ts "$(date -Iseconds)" \
        --arg host "$(hostname)" \
        --arg current_system "$cur_sys" \
        --argjson duration_s "$dt" \
        --arg power_profile "$power_profile" \
        --arg bat_status "$bat_status" \
        --argjson bat_cap "$bat_cap" \
        --argjson bat_avg "$bat_avg" \
        --argjson bat_min "$bat_min" \
        --argjson bat_max "$bat_max" \
        --argjson rapl "$rapl_json" \
        --argjson pcstates "$pcstate_json" \
        --argjson dc5 "''${dc5:-0}" \
        --argjson dc6 "''${dc6:-0}" \
        --argjson bl_bright "$bl_bright" \
        --argjson bl_actual "$bl_actual" \
        --argjson bl_max "$bl_max" \
        --argjson bl_power "$bl_power" \
        --arg dpms "$dpms_state" \
        --arg lte_state "''${lte_state:-none}" \
        --arg lte_pwr "''${lte_pwr:-none}" \
        --arg lte_tech "''${lte_tech:-none}" \
        --argjson pci_active "$pci_active_json" \
        --argjson usb_active "$usb_active_json" \
        --argjson top_procs "$top_procs_json" \
        --argjson top_irqs "$top_irqs_json" \
        --argjson d_state "$d_state_count" \
        --argjson aer_badtlp "$aer_badtlp" \
        --argjson i915_hangs "$i915_hangs" \
        '{
          timestamp: $ts,
          host: $host,
          current_system: $current_system,
          duration_s: $duration_s,
          power_profile: $power_profile,
          battery: {
            status: $bat_status,
            capacity_pct: $bat_cap,
            avg_w: $bat_avg,
            min_w: $bat_min,
            max_w: $bat_max
          },
          rapl: $rapl,
          package_cstates: $pcstates,
          i915_dmc: { dc3_to_dc5: $dc5, dc5_to_dc6: $dc6 },
          display: {
            brightness: $bl_bright,
            actual_brightness: $bl_actual,
            max_brightness: $bl_max,
            bl_power: $bl_power,
            dpms: $dpms
          },
          lte: { state: $lte_state, power_state: $lte_pwr, access_tech: $lte_tech },
          pci_active: $pci_active,
          usb_active: $usb_active,
          top_processes: $top_procs,
          top_interrupts: $top_irqs,
          health: {
            d_state_count: $d_state,
            aer_badtlp_count: $aer_badtlp,
            i915_hang_count: $i915_hangs
          }
        }'
    '';
  };

  # Narrow root helper for safe generation snapshot, non-kernel switch, and rollback.
  powerLoopApplyRoot = pkgs.writeShellApplication {
    name = "power-loop-apply-root";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.nix
      pkgs.systemd
    ];
    text = ''
      set -euo pipefail
      export LC_ALL=C

      STATE_DIR="/var/lib/power-loop"
      GCROOT_DIR="/nix/var/nix/gcroots/per-user/root"
      BASELINE_LINK="$GCROOT_DIR/power-loop-baseline"
      BASELINE_META="$STATE_DIR/baseline.json"
      PROFILE="/nix/var/nix/profiles/system"

      mkdir -p "$STATE_DIR" "$GCROOT_DIR"

      validate_system_path() {
        local p="$1"
        case "$p" in
          /nix/store/*-nixos-system-*) ;;
          *)
            echo "Refusing non-system store path: $p" >&2
            exit 1
            ;;
        esac
        if [ ! -x "$p/bin/switch-to-configuration" ]; then
          echo "Missing switch-to-configuration in: $p" >&2
          exit 1
        fi
      }

      do_snapshot() {
        local git_head="''${1:-unknown}"
        local cur
        cur="$(readlink -f /run/current-system)"
        validate_system_path "$cur"
        ln -sfn "$cur" "$BASELINE_LINK"
        jq -n \
          --arg system_path "$cur" \
          --arg git_head "$git_head" \
          --arg timestamp "$(date -Iseconds)" \
          '{system_path: $system_path, git_head: $git_head, timestamp: $timestamp}' \
          > "$BASELINE_META"
        cat "$BASELINE_META"
      }

      do_status() {
        local cur base="" meta="{}"
        cur="$(readlink -f /run/current-system)"
        if [ -L "$BASELINE_LINK" ]; then
          base="$(readlink -f "$BASELINE_LINK" 2>/dev/null || true)"
        fi
        if [ -r "$BASELINE_META" ]; then
          meta="$(cat "$BASELINE_META")"
        fi
        jq -n \
          --arg current_system "$cur" \
          --arg baseline_system "$base" \
          --argjson baseline_meta "$meta" \
          '{current_system: $current_system, baseline_system: $baseline_system, baseline: $baseline_meta}'
      }

      do_switch() {
        local new_sys="$1"
        local git_head="''${2:-unknown}"
        validate_system_path "$new_sys"

        # Ensure a baseline snapshot exists before switching so rollback is always possible.
        if [ ! -L "$BASELINE_LINK" ]; then
          do_snapshot "$git_head" >/dev/null
        fi

        local cur cur_k new_k cur_p new_p
        cur="$(readlink -f /run/current-system)"
        cur_k="$(readlink -f "$cur/kernel" 2>/dev/null || true)"
        new_k="$(readlink -f "$new_sys/kernel" 2>/dev/null || true)"
        cur_p="$(cat "$cur/kernel-params" 2>/dev/null || true)"
        new_p="$(cat "$new_sys/kernel-params" 2>/dev/null || true)"

        if [ "$cur_k" != "$new_k" ] || [ "$cur_p" != "$new_p" ]; then
          jq -n \
            --arg status "needs_reboot" \
            --arg reason "kernel_or_params_changed" \
            --arg current_system "$cur" \
            --arg candidate_system "$new_sys" \
            --arg current_kernel "$cur_k" \
            --arg candidate_kernel "$new_k" \
            --arg current_params "$cur_p" \
            --arg candidate_params "$new_p" \
            '{
              status: $status,
              reason: $reason,
              current_system: $current_system,
              candidate_system: $candidate_system,
              kernel_changed: ($current_kernel != $candidate_kernel),
              params_changed: ($current_params != $candidate_params),
              current_params: $current_params,
              candidate_params: $candidate_params
            }'
          exit 2
        fi

        nix-env -p "$PROFILE" --set "$new_sys"
        "$new_sys/bin/switch-to-configuration" switch

        jq -n \
          --arg status "switched" \
          --arg previous_system "$cur" \
          --arg active_system "$new_sys" \
          --arg baseline_system "$(readlink -f "$BASELINE_LINK")" \
          '{
            status: $status,
            previous_system: $previous_system,
            active_system: $active_system,
            baseline_system: $baseline_system
          }'
      }

      do_rollback() {
        if [ ! -L "$BASELINE_LINK" ]; then
          echo "No baseline snapshot found at $BASELINE_LINK" >&2
          exit 1
        fi
        local base
        base="$(readlink -f "$BASELINE_LINK")"
        validate_system_path "$base"

        nix-env -p "$PROFILE" --set "$base"
        "$base/bin/switch-to-configuration" switch

        jq -n \
          --arg status "rolled_back" \
          --arg active_system "$base" \
          '{status: $status, active_system: $active_system}'
      }

      cmd="''${1:-}"
      case "$cmd" in
        snapshot)
          do_snapshot "''${2:-unknown}"
          ;;
        status)
          do_status
          ;;
        switch)
          [ $# -ge 2 ] || { echo "usage: power-loop-apply-root switch <store-path> [git-head]" >&2; exit 2; }
          do_switch "$2" "''${3:-unknown}"
          ;;
        rollback)
          do_rollback
          ;;
        *)
          echo "usage: power-loop-apply-root <snapshot|status|switch|rollback>" >&2
          exit 2
          ;;
      esac
    '';
  };

  # Unprivileged user-facing wrapper for `power-probe`.
  powerProbe = pkgs.writeShellApplication {
    name = "power-probe";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      set -euo pipefail
      save=0
      duration=10
      while [ $# -gt 0 ]; do
        case "$1" in
          --save) save=1; shift ;;
          -h|--help)
            echo "usage: power-probe [--save] [duration_sec]"
            exit 0
            ;;
          *)
            duration="$1"; shift ;;
        esac
      done

      out="$(/run/wrappers/bin/sudo -n ${powerProbeRoot}/bin/power-probe-root "$duration")"
      if [ "$save" -eq 1 ]; then
        state_dir="''${XDG_STATE_HOME:-$HOME/.local/state}/power-loop"
        mkdir -p "$state_dir"
        printf '%s\n' "$out" | jq -c '.' >> "$state_dir/history.jsonl"
      fi
      printf '%s\n' "$out"
    '';
  };

  # Unprivileged user-facing wrapper for `power-loop-apply`.
  powerLoopApply = pkgs.writeShellApplication {
    name = "power-loop-apply";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.git
      pkgs.nix
    ];
    text = ''
      set -euo pipefail

      repo=${lib.escapeShellArg repoPath}
      host=${lib.escapeShellArg defaultHost}
      cmd="''${1:-}"
      shift || true

      case "$cmd" in
        snapshot)
          git_head="$(git -C "$repo" rev-parse --short HEAD 2>/dev/null || echo unknown)"
          exec /run/wrappers/bin/sudo -n ${powerLoopApplyRoot}/bin/power-loop-apply-root snapshot "$git_head"
          ;;
        status)
          exec /run/wrappers/bin/sudo -n ${powerLoopApplyRoot}/bin/power-loop-apply-root status
          ;;
        rollback)
          exec /run/wrappers/bin/sudo -n ${powerLoopApplyRoot}/bin/power-loop-apply-root rollback
          ;;
        switch)
          while [ $# -gt 0 ]; do
            case "$1" in
              --host) host="$2"; shift 2 ;;
              --repo) repo="$2"; shift 2 ;;
              *) echo "unknown arg: $1" >&2; exit 2 ;;
            esac
          done
          git_head="$(git -C "$repo" rev-parse --short HEAD 2>/dev/null || echo unknown)"
          nix_args=(build "$repo#nixosConfigurations.$host.config.system.build.toplevel" --no-link --print-out-paths)
          if [ -d ${lib.escapeShellArg hiraginoDir} ] || [ -f ${lib.escapeShellArg lolifoxArchive} ]; then
            nix_args+=(--impure)
          fi
          new_sys="$(nix "''${nix_args[@]}" | tail -n1)"
          exec /run/wrappers/bin/sudo -n ${powerLoopApplyRoot}/bin/power-loop-apply-root switch "$new_sys" "$git_head"
          ;;
        *)
          echo "usage: power-loop-apply <snapshot|status|switch [--host NAME]|rollback>" >&2
          exit 2
          ;;
      esac
    '';
  };
in
{
  environment.systemPackages = [
    powerProbe
    powerLoopApply
  ];

  # Narrow NOPASSWD sudo rules restricted strictly to the immutable Nix-store
  # power-probe and power-loop-apply root helpers (no arbitrary root access).
  security.sudo.extraRules = [
    {
      groups = [ "wheel" ];
      commands = [
        {
          command = "${powerProbeRoot}/bin/power-probe-root";
          options = [ "NOPASSWD" ];
        }
        {
          command = "${powerLoopApplyRoot}/bin/power-loop-apply-root";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];
}
