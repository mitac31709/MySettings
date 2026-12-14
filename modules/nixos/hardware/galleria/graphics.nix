# GALLERIA desktop graphics: NVIDIA GeForce RTX 4070 SUPER (10DE:2783,
# AD104, 12 GiB) — open kernel module, VA-API via nvidia-vaapi-driver, CUDA
# toolkit for local AI (ComfyUI / ExLlamaV3 / PyTorch venvs).
{ config, pkgs, ... }:

{
  services.xserver.videoDrivers = [ "nvidia" ];

  hardware.nvidia = {
    modesetting.enable = true;
    # Desktop on AC power: runtime power management off is not needed, but
    # keep the driver able to suspend D3cold-capable GPUs between frames.
    powerManagement.enable = true;
    # Fine-grained (per-GPU) power management is for Optimus laptops with an
    # iGPU to fall back on; a single-GPU desktop has nothing to offload to.
    powerManagement.finegrained = false;
    # Open kernel module (supported on Ada/AD104 since driver 555).
    open = true;
    nvidiaSettings = true;
    package = config.boot.kernelPackages.nvidiaPackages.stable;
  };

  hardware.graphics = {
    enable = true;
    enable32Bit = true;
    extraPackages = with pkgs; [
      nvidia-vaapi-driver
      libva-vdpau-driver
    ];
  };

  # nvidia-container-toolkit: CUDA containers (Docker) see the RTX 4070 SUPER.
  hardware.nvidia-container-toolkit.enable = true;

  environment.sessionVariables = {
    LIBVA_DRIVER_NAME = "nvidia";
    GBM_BACKEND = "nvidia-drm";
    __GLX_VENDOR_LIBRARY_NAME = "nvidia";
    NVD_BACKEND = "direct";
    CUDA_PATH = "${pkgs.cudaPackages.cudatoolkit}";
    # OpenMP threads must not busy-wait (they starve the CUDA feeder threads).
    KMP_BLOCKTIME = "0";
    OMP_WAIT_POLICY = "PASSIVE";
  };

  environment.systemPackages = with pkgs; [
    cudaPackages.cudatoolkit
    nvtopPackages.nvidia
    vulkan-tools
  ];

  # Python AI venvs (ComfyUI / ExLlamaV3 / PyTorch) link CUDA + libstdc++
  # directly; expose both through nix-ld so their binaries resolve cleanly.
  programs.nix-ld.libraries = [
    pkgs.cudaPackages.cudatoolkit
    pkgs.stdenv.cc.cc.lib
  ];
}
