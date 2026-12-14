# GALLERIA desktop virtualisation: Docker (with the NVIDIA container
# toolkit from ./graphics.nix) + libvirt/QEMU for VMs.
{ pkgs, ... }:

{
  virtualisation.docker = {
    enable = true;
    daemon.settings = {
      builder.gc = {
        enabled = true;
        defaultKeepStorage = "20GB";
      };
    };
  };

  virtualisation.libvirtd.enable = true;
  programs.virt-manager.enable = true;

  users.users.mitac.extraGroups = [
    "docker"
    "libvirtd"
  ];

  environment.systemPackages = with pkgs; [
    docker-compose
    kubectl
  ];
}
