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

    state_file=/run/power-save-paused-system-units
    if [ -f "$state_file" ]; then
      while IFS= read -r unit; do
        [ -n "$unit" ] || continue
        ${pkgs.systemd}/bin/systemctl start --no-block "$unit" 2>/dev/null || true
      done < "$state_file"
      rm -f "$state_file"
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

    # COSMIC defaults switcheroo-control on, which is only needed for dual-GPU
    # hybrid graphics (single-GPU laptops do not use it).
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
