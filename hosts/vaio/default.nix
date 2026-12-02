# VAIO laptop (Intel 8th+ gen iGPU) host configuration.
{ ... }:

{
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/common.nix
    ../../modules/nixos/desktop.nix
    ../../modules/nixos/laptop.nix
    ../../modules/nixos/vaio.nix
    ../../modules/nixos/backup.nix
    ../../modules/nixos/remote-builder.nix
    ../../modules/nixos/nix-ld.nix
    ../../modules/nixos/release.nix
  ];

  # VAIO is 8 threads / 15 GiB RAM. Nix's default max-jobs=8 and cores=0
  # (each job may use every core) oversubscribe and push the machine into
  # swap — observed load ~14 and 2.9 GiB swap during a rebuild. 2 jobs × 4
  # cores keep all threads busy without stacking 8 linkers. The WSL remote
  # builder keeps maxJobs = 8.
  nix.settings = {
    max-jobs = 2;
    cores = 4;
  };

  # Match the NixOS release from the first install on this machine.
  system.stateVersion = "26.05";
}
