# GALLERIA desktop virtualisation: Docker (with NVIDIA CDI container toolkit
# from ./graphics.nix) + libvirt/QEMU + VirtualBox coexistence on Linux 6.12+.
{ pkgs, ... }:

{
  # On Linux 6.12+, `kvm-intel` grabs VMX root mode on load by default, causing
  # VirtualBox to fail with VERR_VMX_IN_VMX_ROOT_MODE. Setting `=0` lets KVM
  # acquire VMX on demand so libvirt/QEMU and VirtualBox coexist cleanly.
  boot.kernelParams = [ "kvm.enable_virt_at_load=0" ];

  virtualisation.docker = {
    enable = true;
    daemon.settings = {
      # Keep BuildKit cache & container logs capped for the 128 GB SSD root.
      builder.gc = {
        enabled = true;
        defaultKeepStorage = "5GB";
      };
      log-driver = "json-file";
      log-opts = {
        max-size = "10m";
        max-file = "3";
      };
    };
  };

  virtualisation.libvirtd.enable = true;
  programs.virt-manager.enable = true;

  # `kvm` grants direct `/dev/kvm` access (required by Android Emulator).
  users.users.mitac.extraGroups = [
    "docker"
    "libvirtd"
    "kvm"
  ];

  environment.systemPackages = with pkgs; [
    docker-compose
    kubectl
  ];
}
