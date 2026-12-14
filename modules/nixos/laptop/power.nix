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
  '';

  powerSaveCpuOff = pkgs.writeShellScript "power-save-cpu-off" ''
    set -euo pipefail
    exec 9>/run/power-save-cpu.lock
    ${pkgs.util-linux}/bin/flock 9
    ac_online=0
    for ps in /sys/class/power_supply/*; do
      [ -r "$ps/type" ] || continue
      case "$(cat "$ps/type")" in
        Mains|USB|USB_PD|USB_C)
          if [ -r "$ps/online" ] && [ "$(cat "$ps/online")" = "1" ]; then
            ac_online=1
            break
          fi
          ;;
      esac
    done
    target_epp="balance_power"
    [ "$ac_online" = "1" ] && target_epp="balance_performance"
    ${powerprofilesctlBin} set balanced 2>/dev/null || true
    if [ -w /sys/devices/system/cpu/intel_pstate/no_turbo ]; then
      printf '0\n' > /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null || true
    fi
    for f in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
      [ -w "$f" ] && printf '%s\n' "$target_epp" > "$f" 2>/dev/null || true
    done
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

  # zram-friendly VM knobs + laptop idle power tuning:
  # - swap earlier into cheap compressed RAM without multi-page readahead
  # - disable NMI watchdog timer interrupts on every core
  # - batch dirty page writebacks every 15s to reduce NVMe wakeups
  boot.kernel.sysctl = {
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
    "vm.vfs_cache_pressure" = 50;
    "kernel.nmi_watchdog" = 0;
    "vm.dirty_writeback_centisecs" = 1500;
  };

  # Enable PCIe ASPM powersave system-wide (devices with link quirks, e.g. VAIO
  # AX200, override their own link ASPM via udev).
  boot.kernelParams = [ "pcie_aspm.policy=powersave" ];

  # Allow Intel Wi-Fi radio to sleep between beacons (paired with iwlmvm power_scheme=2)
  # and power down the HDA audio codec 1s after playback stops.
  boot.extraModprobeConfig = ''
    options iwlwifi power_save=1
    options snd_hda_intel power_save=1
  '';

  services = {
    # Sustained performance under Intel laptop thermal limits.
    thermald.enable = true;

    # Expose battery / power-supply state over org.freedesktop.UPower for
    # WirePlumber, Bluetooth battery reporting, and desktop portals.
    upower.enable = true;

    # power-profiles-daemon: zero-polling C daemon with native Intel HWP/EPP support
    # (replaces auto-cpufreq, whose Python polling loop burned ~10% of a CPU core continuously).
    power-profiles-daemon.enable = true;

    # COSMIC defaults these on, but on single-GPU laptops:
    # - system76-scheduler runs a permanent Python+BCC execsnoop eBPF tracer (~290 MiB RAM + CPU wakeups)
    # - switcheroo-control is only needed for dual-GPU hybrid graphics
    system76-scheduler.enable = lib.mkForce false;
    switcherooControl.enable = lib.mkForce false;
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
