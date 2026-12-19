# Shared laptop power management: zram, thermald, power-profiles-daemon, power-chords, power-save CPU units.
{ lib, pkgs, ... }:

let
  powerprofilesctlBin = "${pkgs.power-profiles-daemon}/bin/powerprofilesctl";

  # Helper to read the currently selected `[bracketed]` token from sysfs files
  # such as `/sys/kernel/mm/transparent_hugepage/defrag`.
  readBracketed = ''
    read_bracketed() {
      local path="$1" fallback="$2" raw=""
      if [ -r "$path" ]; then
        raw="$(cat "$path" 2>/dev/null || true)"
        case "$raw" in
          *"["*"]"*)
            raw="''${raw#*\[}"
            raw="''${raw%%\]*}"
            printf '%s\n' "$raw"
            return 0
            ;;
        esac
      fi
      printf '%s\n' "$fallback"
    }
  '';

  # Shared snippet to undo extreme performance-mode overrides when returning to
  # normal or power-save mode.
  restorePerfOverrides = ''
    restore_knob() {
      local target="$1" save_file="$2" fallback="$3" val="$3"
      if [ -r "$save_file" ]; then
        val="$(cat "$save_file" 2>/dev/null || printf '%s' "$fallback")"
      fi
      [ -w "$target" ] && printf '%s\n' "$val" > "$target" 2>/dev/null || true
    }

    if [ -w /sys/devices/system/cpu/intel_pstate/hwp_dynamic_boost ]; then
      printf '0\n' > /sys/devices/system/cpu/intel_pstate/hwp_dynamic_boost 2>/dev/null || true
    fi
    if [ -w /sys/devices/system/cpu/intel_pstate/min_perf_pct ]; then
      saved_min=11
      if [ -r /run/power-perf-saved-min-perf-pct ]; then
        saved_min="$(cat /run/power-perf-saved-min-perf-pct 2>/dev/null || echo 11)"
      fi
      printf '%s\n' "$saved_min" > /sys/devices/system/cpu/intel_pstate/min_perf_pct 2>/dev/null || true
    fi
    if [ -w /sys/devices/system/cpu/intel_pstate/max_perf_pct ]; then
      saved_max=100
      if [ -r /run/power-perf-saved-max-perf-pct ]; then
        saved_max="$(cat /run/power-perf-saved-max-perf-pct 2>/dev/null || echo 100)"
      fi
      printf '%s\n' "$saved_max" > /sys/devices/system/cpu/intel_pstate/max_perf_pct 2>/dev/null || true
    fi
    for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
      [ -w "$f" ] && printf 'powersave\n' > "$f" 2>/dev/null || true
    done

    # Restore CPU energy_perf_bias and any deep C-states disabled in performance mode.
    saved_epb=6
    if [ -r /run/power-perf-saved-epb ]; then
      saved_epb="$(cat /run/power-perf-saved-epb 2>/dev/null || echo 6)"
    fi
    for f in /sys/devices/system/cpu/cpu*/power/energy_perf_bias; do
      [ -w "$f" ] && printf '%s\n' "$saved_epb" > "$f" 2>/dev/null || true
    done
    if [ -f /run/power-perf-saved-disabled-cstates ]; then
      while IFS= read -r cstate_disable; do
        [ -n "$cstate_disable" ] || continue
        [ -w "$cstate_disable" ] && printf '0\n' > "$cstate_disable" 2>/dev/null || true
      done < /run/power-perf-saved-disabled-cstates
      rm -f /run/power-perf-saved-disabled-cstates
    fi

    # Restore Intel TCC Offset thermal throttle point and RAPL package power limits.
    if [ -r /run/power-perf-saved-tcc-offset ]; then
      saved_tcc="$(cat /run/power-perf-saved-tcc-offset 2>/dev/null || true)"
      if [ -n "$saved_tcc" ]; then
        for cd in /sys/class/thermal/cooling_device*; do
          if [ -r "$cd/type" ] && [ "$(cat "$cd/type" 2>/dev/null || true)" = "TCC Offset" ] && [ -w "$cd/cur_state" ]; then
            printf '%s\n' "$saved_tcc" > "$cd/cur_state" 2>/dev/null || true
          fi
        done
      fi
    fi
    if [ -r /run/power-perf-saved-rapl-pl1 ] && [ -w /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw ]; then
      saved_pl1="$(cat /run/power-perf-saved-rapl-pl1 2>/dev/null || true)"
      [ -n "$saved_pl1" ] && printf '%s\n' "$saved_pl1" > /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw 2>/dev/null || true
    fi
    if [ -r /run/power-perf-saved-rapl-pl2 ] && [ -w /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw ]; then
      saved_pl2="$(cat /run/power-perf-saved-rapl-pl2 2>/dev/null || true)"
      [ -n "$saved_pl2" ] && printf '%s\n' "$saved_pl2" > /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw 2>/dev/null || true
    fi

    for card in /sys/class/drm/card*; do
      if [ -r "$card/gt_RPn_freq_mhz" ] && [ -w "$card/gt_min_freq_mhz" ]; then
        cat "$card/gt_RPn_freq_mhz" > "$card/gt_min_freq_mhz" 2>/dev/null || true
      fi
      restore_knob "$card/gt/gt0/rps_up_threshold_pct" /run/power-perf-saved-rps-up 95
      restore_knob "$card/gt/gt0/rps_down_threshold_pct" /run/power-perf-saved-rps-down 85
    done
    if [ -w /sys/module/pcie_aspm/parameters/policy ]; then
      printf 'default\n' > /sys/module/pcie_aspm/parameters/policy 2>/dev/null || true
    fi

    # Restore gaming kernel/VM sysctls, dynamic preemption, and THP/khugepaged policies.
    restore_knob /sys/kernel/debug/sched/preempt /run/power-perf-saved-sched-preempt lazy
    restore_knob /proc/sys/kernel/split_lock_mitigate /run/power-perf-saved-split-lock 1
    restore_knob /proc/sys/vm/swappiness /run/power-perf-saved-swappiness 180
    restore_knob /proc/sys/vm/vfs_cache_pressure /run/power-perf-saved-vfs-cache-pressure 50
    restore_knob /proc/sys/vm/compaction_proactiveness /run/power-perf-saved-compaction 20
    restore_knob /proc/sys/vm/watermark_boost_factor /run/power-perf-saved-watermark-boost 15000
    restore_knob /proc/sys/vm/watermark_scale_factor /run/power-perf-saved-watermark-scale 10
    restore_knob /proc/sys/vm/dirty_ratio /run/power-perf-saved-dirty-ratio 20
    restore_knob /proc/sys/vm/dirty_background_ratio /run/power-perf-saved-dirty-bg-ratio 10
    restore_knob /sys/kernel/mm/transparent_hugepage/defrag /run/power-perf-saved-thp-defrag madvise
    restore_knob /sys/kernel/mm/transparent_hugepage/khugepaged/defrag /run/power-perf-saved-khugepaged-defrag 1
    restore_knob /sys/kernel/mm/transparent_hugepage/khugepaged/scan_sleep_millisecs /run/power-perf-saved-khugepaged-scan 10000
  '';

  powerSaveCpuOn = pkgs.writeShellScript "power-save-cpu-on" ''
    set -euo pipefail
    exec 9>/run/power-save-cpu.lock
    ${pkgs.util-linux}/bin/flock 9
    ${restorePerfOverrides}
    ${powerprofilesctlBin} set power-saver 2>/dev/null || true
    for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
      [ -w "$f" ] && printf 'power\n' > "$f" 2>/dev/null || true
    done
    if [ -w /sys/devices/system/cpu/intel_pstate/no_turbo ]; then
      printf '1\n' > /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null || true
    fi
    if [ -w /sys/module/snd_hda_intel/parameters/power_save ]; then
      printf '1\n' > /sys/module/snd_hda_intel/parameters/power_save 2>/dev/null || true
    fi
    if [ -w /proc/sys/vm/dirty_writeback_centisecs ]; then
      printf '1500\n' > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || true
    fi

    # Pause heavy background system daemons only while power-save is active.
    state_file=/run/power-save-paused-system-units
    touch "$state_file"
    if ${pkgs.systemd}/bin/systemctl is-active --quiet system76-scheduler.service; then
      if ${pkgs.systemd}/bin/systemctl stop system76-scheduler.service 2>/dev/null; then
        ${pkgs.gnugrep}/bin/grep -qxF system76-scheduler.service "$state_file" \
          || printf 'system76-scheduler.service\n' >> "$state_file"
      fi
    fi
    if ${pkgs.systemd}/bin/systemctl is-active --quiet cloudflare-warp.service; then
      warp_status="$(${pkgs.cloudflare-warp}/bin/warp-cli --accept-tos --no-ansi --json status 2>/dev/null | ${pkgs.jq}/bin/jq -r '.status // empty' 2>/dev/null || true)"
      case "$warp_status" in
        Disconnected | "")
          if ${pkgs.systemd}/bin/systemctl stop cloudflare-warp.service 2>/dev/null; then
            ${pkgs.gnugrep}/bin/grep -qxF cloudflare-warp.service "$state_file" \
              || printf 'cloudflare-warp.service\n' >> "$state_file"
          fi
          ;;
      esac
    fi
  '';

  powerSaveCpuOff = pkgs.writeShellScript "power-save-cpu-off" ''
    set -euo pipefail
    exec 9>/run/power-save-cpu.lock
    ${pkgs.util-linux}/bin/flock 9
    ${restorePerfOverrides}
    ${powerprofilesctlBin} set balanced 2>/dev/null || true
    if [ -w /sys/devices/system/cpu/intel_pstate/no_turbo ]; then
      printf '0\n' > /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null || true
    fi
    for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
      [ -w "$f" ] && printf 'balance_performance\n' > "$f" 2>/dev/null || true
    done
    if [ -w /sys/module/snd_hda_intel/parameters/power_save ]; then
      printf '0\n' > /sys/module/snd_hda_intel/parameters/power_save 2>/dev/null || true
    fi
    if [ -w /proc/sys/vm/dirty_writeback_centisecs ]; then
      printf '500\n' > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || true
    fi

    for state_file in /run/power-save-paused-system-units /run/power-perf-paused-system-units; do
      if [ -f "$state_file" ]; then
        while IFS= read -r unit; do
          [ -n "$unit" ] || continue
          ${pkgs.systemd}/bin/systemctl start --no-block "$unit" 2>/dev/null || true
        done < "$state_file"
        rm -f "$state_file"
      fi
    done
  '';

  powerPerfCpuOn = pkgs.writeShellScript "power-perf-cpu-on" ''
    set -euo pipefail
    exec 9>/run/power-save-cpu.lock
    ${pkgs.util-linux}/bin/flock 9
    ${readBracketed}

    # Snapshot default kernel/pstate/thermal/RAPL knobs once before overriding for extreme gaming performance.
    snapshot_knob() {
      local src="$1" dst="$2"
      if [ ! -f "$dst" ] && [ -r "$src" ]; then
        cat "$src" > "$dst" 2>/dev/null || true
      fi
    }
    snapshot_knob /sys/devices/system/cpu/intel_pstate/min_perf_pct /run/power-perf-saved-min-perf-pct
    snapshot_knob /sys/devices/system/cpu/intel_pstate/max_perf_pct /run/power-perf-saved-max-perf-pct
    snapshot_knob /sys/devices/system/cpu/cpu0/power/energy_perf_bias /run/power-perf-saved-epb
    snapshot_knob /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw /run/power-perf-saved-rapl-pl1
    snapshot_knob /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw /run/power-perf-saved-rapl-pl2
    snapshot_knob /proc/sys/kernel/split_lock_mitigate /run/power-perf-saved-split-lock
    snapshot_knob /proc/sys/vm/swappiness /run/power-perf-saved-swappiness
    snapshot_knob /proc/sys/vm/vfs_cache_pressure /run/power-perf-saved-vfs-cache-pressure
    snapshot_knob /proc/sys/vm/compaction_proactiveness /run/power-perf-saved-compaction
    snapshot_knob /proc/sys/vm/watermark_boost_factor /run/power-perf-saved-watermark-boost
    snapshot_knob /proc/sys/vm/watermark_scale_factor /run/power-perf-saved-watermark-scale
    snapshot_knob /proc/sys/vm/dirty_ratio /run/power-perf-saved-dirty-ratio
    snapshot_knob /proc/sys/vm/dirty_background_ratio /run/power-perf-saved-dirty-bg-ratio
    snapshot_knob /sys/kernel/mm/transparent_hugepage/khugepaged/defrag /run/power-perf-saved-khugepaged-defrag
    snapshot_knob /sys/kernel/mm/transparent_hugepage/khugepaged/scan_sleep_millisecs /run/power-perf-saved-khugepaged-scan
    if [ ! -f /run/power-perf-saved-sched-preempt ] && [ -r /sys/kernel/debug/sched/preempt ]; then
      read_bracketed /sys/kernel/debug/sched/preempt lazy > /run/power-perf-saved-sched-preempt 2>/dev/null || true
    fi
    if [ ! -f /run/power-perf-saved-thp-defrag ] && [ -r /sys/kernel/mm/transparent_hugepage/defrag ]; then
      read_bracketed /sys/kernel/mm/transparent_hugepage/defrag madvise > /run/power-perf-saved-thp-defrag 2>/dev/null || true
    fi
    if [ ! -f /run/power-perf-saved-tcc-offset ]; then
      for cd in /sys/class/thermal/cooling_device*; do
        if [ -r "$cd/type" ] && [ "$(cat "$cd/type" 2>/dev/null || true)" = "TCC Offset" ] && [ -r "$cd/cur_state" ]; then
          cat "$cd/cur_state" > /run/power-perf-saved-tcc-offset 2>/dev/null || true
          break
        fi
      done
    fi

    ${powerprofilesctlBin} set performance 2>/dev/null || true
    if [ -w /sys/devices/system/cpu/intel_pstate/no_turbo ]; then
      printf '0\n' > /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null || true
    fi

    # Shared-TDP / PL1 iGPU-priority CPU tuning (Ice Lake UHD G1 is heavily GPU-bound):
    # Pinning all 4 CPU cores with `performance` governor + EPP=performance + EPB=0 +
    # hwp_dynamic_boost=1 holds CPU cores around 2.4-2.6 GHz (~18W), tripping PL1 (25W)
    # (`throttle_reason_pl1=1`) and starving the iGPU down to 350-550 MHz instead of 1050 MHz.
    # Use HWP hardware scaling (`powersave` + `balance_performance` + EPB=6 + dynamic boost off)
    # with a 65% AC / 60% battery CPU ceiling (~2.15-2.35 GHz) so idle cores drop voltage
    # immediately and hand ~10W of shared PL1 headroom straight back to the iGPU.
    for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
      [ -w "$f" ] && printf 'powersave\n' > "$f" 2>/dev/null || true
    done
    for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
      [ -w "$f" ] && printf 'balance_performance\n' > "$f" 2>/dev/null || true
    done
    for f in /sys/devices/system/cpu/cpu*/power/energy_perf_bias; do
      [ -w "$f" ] && printf '6\n' > "$f" 2>/dev/null || true
    done
    [ -w /sys/devices/system/cpu/intel_pstate/hwp_dynamic_boost ] && printf '0\n' > /sys/devices/system/cpu/intel_pstate/hwp_dynamic_boost 2>/dev/null || true
    ac_online=0
    for ac in /sys/class/power_supply/ACAD/online /sys/class/power_supply/AC/online; do
      if [ -r "$ac" ] && [ "$(cat "$ac" 2>/dev/null || echo 0)" = "1" ]; then
        ac_online=1
        break
      fi
    done
    if [ -w /sys/devices/system/cpu/intel_pstate/min_perf_pct ] && [ -r /run/power-perf-saved-min-perf-pct ]; then
      cat /run/power-perf-saved-min-perf-pct > /sys/devices/system/cpu/intel_pstate/min_perf_pct 2>/dev/null || true
    fi
    if [ "$ac_online" = "1" ]; then
      [ -w /sys/devices/system/cpu/intel_pstate/max_perf_pct ] && printf '65\n' > /sys/devices/system/cpu/intel_pstate/max_perf_pct 2>/dev/null || true
    else
      [ -w /sys/devices/system/cpu/intel_pstate/max_perf_pct ] && printf '60\n' > /sys/devices/system/cpu/intel_pstate/max_perf_pct 2>/dev/null || true
    fi

    # Disable deep CPU C-states (>=500 us wake latency, e.g. C3_ACPI 1048 us) to kill
    # frame-pacing & DXVK-submit wake spikes while keeping C1/C2 so idle cores still gate
    # power and leave shared TDP headroom for the iGPU.
    cstate_file=/run/power-perf-saved-disabled-cstates
    touch "$cstate_file"
    for state in /sys/devices/system/cpu/cpu*/cpuidle/state*; do
      if [ -r "$state/latency" ] && [ -r "$state/disable" ] && [ -w "$state/disable" ]; then
        lat="$(cat "$state/latency" 2>/dev/null || echo 0)"
        cur="$(cat "$state/disable" 2>/dev/null || echo 1)"
        if [ "$lat" -ge 500 ] 2>/dev/null && [ "$cur" = "0" ]; then
          if printf '1\n' > "$state/disable" 2>/dev/null; then
            ${pkgs.gnugrep}/bin/grep -qxF "$state/disable" "$cstate_file" \
              || printf '%s\n' "$state/disable" >> "$cstate_file"
          fi
        fi
      fi
    done

    # Raise Intel TCC thermal ceiling (e.g. offset 6 -> 2 = 98 C instead of 94 C) and
    # unlock RAPL sustained PL1 up to 28W / PL2 46W while keeping thermald + hardware
    # PROCHOT active so the shared CPU+iGPU package sustains peak clocks longer.
    for cd in /sys/class/thermal/cooling_device*; do
      if [ -r "$cd/type" ] && [ "$(cat "$cd/type" 2>/dev/null || true)" = "TCC Offset" ] && [ -w "$cd/cur_state" ]; then
        cur_tcc="$(cat "$cd/cur_state" 2>/dev/null || echo 0)"
        if [ "$cur_tcc" -gt 2 ] 2>/dev/null; then
          printf '2\n' > "$cd/cur_state" 2>/dev/null || true
        fi
      fi
    done
    if [ -w /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw ]; then
      cur_pl1="$(cat /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw 2>/dev/null || echo 0)"
      if [ "$cur_pl1" -gt 0 ] 2>/dev/null && [ "$cur_pl1" -lt 28000000 ] 2>/dev/null; then
        printf '28000000\n' > /sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw 2>/dev/null || true
      fi
    fi
    if [ -w /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw ]; then
      cur_pl2="$(cat /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw 2>/dev/null || echo 0)"
      if [ "$cur_pl2" -gt 0 ] 2>/dev/null && [ "$cur_pl2" -lt 46000000 ] 2>/dev/null; then
        printf '46000000\n' > /sys/class/powercap/intel-rapl:0/constraint_1_power_limit_uw 2>/dev/null || true
      fi
    fi

    # Lock Intel iGPU min/max/boost clocks to RP0 and lower RPS boost thresholds.
    for card in /sys/class/drm/card*; do
      if [ -r "$card/gt_RP0_freq_mhz" ]; then
        rp0="$(cat "$card/gt_RP0_freq_mhz" 2>/dev/null || true)"
        if [ -n "$rp0" ]; then
          [ -w "$card/gt_max_freq_mhz" ] && printf '%s\n' "$rp0" > "$card/gt_max_freq_mhz" 2>/dev/null || true
          [ -w "$card/gt_boost_freq_mhz" ] && printf '%s\n' "$rp0" > "$card/gt_boost_freq_mhz" 2>/dev/null || true
          [ -w "$card/gt_min_freq_mhz" ] && printf '%s\n' "$rp0" > "$card/gt_min_freq_mhz" 2>/dev/null || true
        fi
      fi
      snapshot_knob "$card/gt/gt0/rps_up_threshold_pct" /run/power-perf-saved-rps-up
      snapshot_knob "$card/gt/gt0/rps_down_threshold_pct" /run/power-perf-saved-rps-down
      [ -w "$card/gt/gt0/rps_up_threshold_pct" ] && printf '50\n' > "$card/gt/gt0/rps_up_threshold_pct" 2>/dev/null || true
      [ -w "$card/gt/gt0/rps_down_threshold_pct" ] && printf '20\n' > "$card/gt/gt0/rps_down_threshold_pct" 2>/dev/null || true
    done

    # Gaming kernel/VM latency & UMA shared-VRAM frametime-stability tuning:
    # - sched/preempt=full: lowest frame-submit scheduling jitter
    # - split_lock_mitigate=0: avoid multi-ms forced sleeps on Unity/Wine/Proton split locks
    # - swappiness=10 & vfs_cache_pressure=30: keep hot UMA textures/Vulkan buffers & game
    #   .pck dentries in physical RAM instead of burning shared TDP on zram compression
    # - compaction_proactiveness=0 & watermark_boost_factor=0: eliminate background reclaim spikes
    # - watermark_scale_factor=125: keep headroom to prevent direct-reclaim stalls
    # - dirty_ratio=20 / dirty_background_ratio=5: smooth shader-cache writeback
    # - THP defrag=never & khugepaged defrag=0 / 60s scan: prevent periodic compaction hitches
    [ -w /sys/kernel/debug/sched/preempt ] && printf 'full\n' > /sys/kernel/debug/sched/preempt 2>/dev/null || true
    [ -w /proc/sys/kernel/split_lock_mitigate ] && printf '0\n' > /proc/sys/kernel/split_lock_mitigate 2>/dev/null || true
    [ -w /proc/sys/kernel/sched_autogroup_enabled ] && printf '0\n' > /proc/sys/kernel/sched_autogroup_enabled 2>/dev/null || true
    [ -w /proc/sys/vm/swappiness ] && printf '10\n' > /proc/sys/vm/swappiness 2>/dev/null || true
    [ -w /proc/sys/vm/vfs_cache_pressure ] && printf '30\n' > /proc/sys/vm/vfs_cache_pressure 2>/dev/null || true
    [ -w /proc/sys/vm/compaction_proactiveness ] && printf '0\n' > /proc/sys/vm/compaction_proactiveness 2>/dev/null || true
    [ -w /proc/sys/vm/watermark_boost_factor ] && printf '0\n' > /proc/sys/vm/watermark_boost_factor 2>/dev/null || true
    [ -w /proc/sys/vm/watermark_scale_factor ] && printf '125\n' > /proc/sys/vm/watermark_scale_factor 2>/dev/null || true
    [ -w /proc/sys/vm/dirty_ratio ] && printf '20\n' > /proc/sys/vm/dirty_ratio 2>/dev/null || true
    [ -w /proc/sys/vm/dirty_background_ratio ] && printf '5\n' > /proc/sys/vm/dirty_background_ratio 2>/dev/null || true
    [ -w /sys/kernel/mm/transparent_hugepage/defrag ] && printf 'never\n' > /sys/kernel/mm/transparent_hugepage/defrag 2>/dev/null || true
    [ -w /sys/kernel/mm/transparent_hugepage/khugepaged/defrag ] && printf '0\n' > /sys/kernel/mm/transparent_hugepage/khugepaged/defrag 2>/dev/null || true
    [ -w /sys/kernel/mm/transparent_hugepage/khugepaged/scan_sleep_millisecs ] && printf '60000\n' > /sys/kernel/mm/transparent_hugepage/khugepaged/scan_sleep_millisecs 2>/dev/null || true

    # Eliminate PCIe ASPM link wake latency and keep audio/writeback responsive.
    if [ -w /sys/module/pcie_aspm/parameters/policy ]; then
      printf 'performance\n' > /sys/module/pcie_aspm/parameters/policy 2>/dev/null || true
    fi
    if [ -w /sys/module/snd_hda_intel/parameters/power_save ]; then
      printf '0\n' > /sys/module/snd_hda_intel/parameters/power_save 2>/dev/null || true
    fi
    if [ -w /proc/sys/vm/dirty_writeback_centisecs ]; then
      printf '500\n' > /proc/sys/vm/dirty_writeback_centisecs 2>/dev/null || true
    fi

    # Restore units paused by power-save mode, ensure foreground scheduler is active,
    # and pause disconnected cloudflare-warp.service to free RAM/wakeups for games.
    state_file=/run/power-save-paused-system-units
    if [ -f "$state_file" ]; then
      while IFS= read -r unit; do
        [ -n "$unit" ] || continue
        ${pkgs.systemd}/bin/systemctl start --no-block "$unit" 2>/dev/null || true
      done < "$state_file"
      rm -f "$state_file"
    fi
    ${pkgs.systemd}/bin/systemctl start --no-block system76-scheduler.service 2>/dev/null || true

    perf_state_file=/run/power-perf-paused-system-units
    touch "$perf_state_file"
    if ${pkgs.systemd}/bin/systemctl is-active --quiet cloudflare-warp.service; then
      warp_status="$(${pkgs.cloudflare-warp}/bin/warp-cli --accept-tos --no-ansi --json status 2>/dev/null | ${pkgs.jq}/bin/jq -r '.status // empty' 2>/dev/null || true)"
      case "$warp_status" in
        Disconnected | "")
          if ${pkgs.systemd}/bin/systemctl stop cloudflare-warp.service 2>/dev/null; then
            ${pkgs.gnugrep}/bin/grep -qxF cloudflare-warp.service "$perf_state_file" \
              || printf 'cloudflare-warp.service\n' >> "$perf_state_file"
          fi
          ;;
      esac
    fi
  '';

  powerNormalModeDefaults = pkgs.writeShellScript "power-normal-mode-defaults" ''
    set -euo pipefail
    if [ ! -f /run/power-perf-saved-min-perf-pct ] && [ -r /sys/devices/system/cpu/intel_pstate/min_perf_pct ]; then
      cat /sys/devices/system/cpu/intel_pstate/min_perf_pct > /run/power-perf-saved-min-perf-pct 2>/dev/null || true
    fi
    # Keep normal mode responsive even on battery; reserve power throttling for power-save mode.
    ${powerprofilesctlBin} configure-battery-aware --disable 2>/dev/null || true
    cur_profile="$(${powerprofilesctlBin} get 2>/dev/null || true)"
    if [ "$cur_profile" != "power-saver" ] && [ "$cur_profile" != "performance" ]; then
      for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
        [ -w "$f" ] && printf 'balance_performance\n' > "$f" 2>/dev/null || true
      done
      if [ -w /sys/module/snd_hda_intel/parameters/power_save ]; then
        printf '0\n' > /sys/module/snd_hda_intel/parameters/power_save 2>/dev/null || true
      fi
    fi
  '';
in
{
  imports = [ ./power-chords.nix ];

  # zram at 100% of RAM (zstd) gives compressed memory swap without a swapfile.
  zramSwap = {
    enable = true;
    memoryPercent = 100;
    algorithm = "zstd";
  };

  # zram-friendly VM knobs + zero-regression laptop tuning:
  # - swap earlier into cheap compressed RAM without multi-page readahead
  # - disable NMI watchdog timer interrupts on every core
  # - keep default 5s dirty writeback in normal mode (15s is scoped to power-save-cpu-on)
  boot.kernel.sysctl = {
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
    "vm.vfs_cache_pressure" = 50;
    "kernel.nmi_watchdog" = 0;
    "vm.dirty_writeback_centisecs" = 500;
  };

  # Note: avoid `pcie_aspm.policy=powersave` and `iwlwifi power_save=1` —
  # on VAIO (AX200 / Ice Lake) they trigger missed beacons / auth timeouts and
  # wake latency regressions. HDA audio `power_save=1` is scoped to power-save mode.

  services = {
    # Sustained performance under Intel laptop thermal limits.
    thermald.enable = true;

    # Expose battery / power-supply state over org.freedesktop.UPower for
    # WirePlumber, Bluetooth battery reporting, and desktop portals.
    upower.enable = true;

    # power-profiles-daemon: zero-polling C daemon with native Intel HWP/EPP support
    # (replaces auto-cpufreq, whose Python polling loop burned ~10% of a CPU core continuously).
    power-profiles-daemon.enable = true;

    # COSMIC defaults switcheroo-control on, which is only needed for dual-GPU
    # hybrid graphics (single-GPU laptops do not use it).
    switcherooControl.enable = lib.mkForce false;
  };

  # Keep normal mode at full balanced performance on battery; power-saving cuts
  # are applied only when `power-save` mode is explicitly enabled.
  systemd.services.power-normal-mode-defaults = {
    description = "Keep normal-mode CPU EPP and HDA audio responsive on battery";
    wantedBy = [ "multi-user.target" ];
    after = [ "power-profiles-daemon.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${powerNormalModeDefaults}";
    };
  };

  # Oneshot CPU profile switches invoked by user-space `power-save` without sudo prompts.
  systemd.services.power-save-cpu-on = {
    description = "Apply power-save CPU profile (power-saver + no turbo + EPP=power)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${powerSaveCpuOn}";
    };
  };

  systemd.services.power-save-cpu-off = {
    description = "Restore normal CPU profile (balanced + turbo auto + balance_performance EPP)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${powerSaveCpuOff}";
    };
  };

  systemd.services.power-perf-cpu-on = {
    description = "Apply extreme performance profile (EPP/EPB=0, HWP boost, deep C-state cap, RAPL/TCC headroom, iGPU RP0, preempt=full, UMA VM tuning)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${powerPerfCpuOn}";
    };
  };

  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (action.id == "org.freedesktop.systemd1.manage-units" &&
          (action.lookup("unit") == "power-save-cpu-on.service" ||
           action.lookup("unit") == "power-save-cpu-off.service" ||
           action.lookup("unit") == "power-perf-cpu-on.service") &&
          action.lookup("verb") == "start" &&
          subject.isInGroup("wheel")) {
        return polkit.Result.YES;
      }
    });
  '';
}
