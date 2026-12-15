# GALLERIA desktop power: zram swap tuned for 32 GiB RAM, desktop OOMD tuning,
# and hibernate masked (no swap partition for S4 resume).
{ lib, ... }:

{
  # 50% of 32 GiB RAM = 16 GiB of zstd-compressed swap (desktops keep more
  # headroom for page cache than the laptop profile's 100%).
  zramSwap = {
    enable = true;
    memoryPercent = 50;
    algorithm = "zstd";
  };

  # Guard against NVMe APST power-state timeouts under Intel VMD: on
  # GALLERIA_MITAC (2026-12-06), Disk 3 (SUNEAST SE800) triggered iaStorVD
  # RaidPort0 reset (ID 129) -> surprise removal (disk 157) -> BugCheck 0xA.
  boot.kernelParams = [ "nvme_core.default_ps_max_latency_us=0" ];

  # zram-friendly VM knobs: swap earlier into cheap compressed RAM, avoid
  # reading ahead multiple pages from zram (page-cluster=0).
  boot.kernel.sysctl = {
    "vm.swappiness" = 100;
    "vm.page-cluster" = 0;
    "vm.vfs_cache_pressure" = 50;
  };

  # core/default.nix enables systemd-oomd aggressively for the 8 GiB Chromebook.
  # On a 32 GiB desktop running local LLMs / CUDA builds, disable oomd across
  # root, system, and user slices and protect nix-daemon from premature kills
  # (keyd SysRq-f remains available as manual escape hatch).
  systemd.oomd = {
    enableRootSlice = lib.mkForce false;
    enableSystemSlice = lib.mkForce false;
    enableUserSlices = lib.mkForce false;
  };
  systemd.services.nix-daemon.serviceConfig.ManagedOOMPreference = "avoid";

  # No disk swap partition exists for S4 hibernation; mask hibernate targets so
  # nothing attempts to write a 32 GiB resume image into zram.
  systemd.targets = {
    hibernate.enable = false;
    hybrid-sleep.enable = false;
    suspend-then-hibernate.enable = false;
  };

  # power-profiles-daemon: switch balanced/performance profiles on AC desktop.
  services.power-profiles-daemon.enable = true;

  # Expose battery / power-supply state over org.freedesktop.UPower (BT headsets).
  services.upower.enable = true;

  # Physical power button suspends (matches the Windows power-button action).
  services.logind.settings.Login.HandlePowerKey = "suspend";
}
