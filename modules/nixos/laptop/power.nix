# Shared laptop power management: zram, thermald, power-profiles-daemon, power-chords, power-save CPU units.
{ lib, pkgs, ... }:

let
  powerprofilesctlBin = "${pkgs.power-profiles-daemon}/bin/powerprofilesctl";

  powerSaveCpuOn = pkgs.writeShellScript "power-save-cpu-on" ''
    set -euo pipefail
    exec 9>/run/power-save-cpu.lock
    ${pkgs.util-linux}/bin/flock 9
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

    state_file=/run/power-save-paused-system-units
    if [ -f "$state_file" ]; then
      while IFS= read -r unit; do
        [ -n "$unit" ] || continue
        ${pkgs.systemd}/bin/systemctl start --no-block "$unit" 2>/dev/null || true
      done < "$state_file"
      rm -f "$state_file"
    fi
  '';

  powerNormalModeDefaults = pkgs.writeShellScript "power-normal-mode-defaults" ''
    set -euo pipefail
    # Keep normal mode responsive even on battery; reserve power throttling for power-save mode.
    ${powerprofilesctlBin} configure-battery-aware --disable 2>/dev/null || true
    if [ "$(${powerprofilesctlBin} get 2>/dev/null || true)" != "power-saver" ]; then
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
    description = "Restore normal CPU profile (balanced + turbo auto + balanced EPP)";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${powerSaveCpuOff}";
    };
  };

  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (action.id == "org.freedesktop.systemd1.manage-units" &&
          (action.lookup("unit") == "power-save-cpu-on.service" ||
           action.lookup("unit") == "power-save-cpu-off.service") &&
          action.lookup("verb") == "start" &&
          subject.isInGroup("wheel")) {
        return polkit.Result.YES;
      }
    });
  '';
}
