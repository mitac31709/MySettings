# GALLERIA desktop power: zram swap tuned for 32 GiB RAM, no battery quirks.
{ ... }:

{
  # 50% of 32 GiB RAM = 16 GiB of zstd-compressed swap (desktops keep more
  # headroom for page cache than the laptop profile's 100%).
  zramSwap = {
    enable = true;
    memoryPercent = 50;
    algorithm = "zstd";
  };

  # zram-friendly VM knobs: swap earlier into cheap compressed RAM, avoid
  # reading ahead multiple pages from zram (page-cluster=0).
  boot.kernel.sysctl = {
    "vm.swappiness" = 100;
    "vm.page-cluster" = 0;
    "vm.vfs_cache_pressure" = 50;
  };

  # power-profiles-daemon: switch balanced/performance profiles on AC desktop.
  services.power-profiles-daemon.enable = true;

  # Expose battery / power-supply state over org.freedesktop.UPower.
  services.upower.enable = true;

  # Physical power button suspends (matches the Windows power-button action).
  services.logind.settings.Login.HandlePowerKey = "suspend";
}
