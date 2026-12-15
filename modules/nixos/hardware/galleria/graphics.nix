# GALLERIA desktop graphics: NVIDIA GeForce RTX 4070 SUPER (10DE:2783,
# AD104, 12 GiB) — early KMS, open kernel module, fbdev explicit sync,
# S3 VRAM preservation on /var/tmp, VA-API, and CUDA toolkit for local AI.
{
  config,
  lib,
  pkgs,
  ...
}:

{
  services.xserver.videoDrivers = [ "nvidia" ];

  # Early KMS on an NVIDIA-only host (i5-14400F has no iGPU): prevents
  # simpledrm -> nvidia_drm handover blanks during bootvine / greetd startup.
  boot.initrd.kernelModules = [
    "nvidia"
    "nvidia_modeset"
    "nvidia_uvm"
    "nvidia_drm"
  ];

  # Enable fbdev + modeset for clean DRM handover, explicit sync on Hyprland
  # 0.57+, and reliable S3 resume.
  boot.kernelParams = [
    "nvidia-drm.modeset=1"
    "nvidia-drm.fbdev=1"
  ];

  # Keep S3 VRAM preservation on disk-backed `/var/tmp` (safe even with `/tmp`
  # mounted on tmpfs in hosts/galleria/default.nix). `hardware.nvidia.powerManagement.enable`
  # already emits `NVreg_PreserveVideoMemoryAllocations=1`.
  boot.extraModprobeConfig = ''
    options nvidia NVreg_TemporaryFilePath=/var/tmp
  '';

  # Software rendering for kmscon TTY2-6 avoids nvidia_drm GBM/libliftoff
  # black-screen quirks on virtual consoles.
  services.kmscon.config.hwaccel = lib.mkForce false;

  hardware.nvidia = {
    modesetting.enable = true;
    # Desktop on AC power: keep VRAM preserved across S3 suspend/resume.
    powerManagement.enable = true;
    # Fine-grained (per-GPU) power management is for Optimus laptops with an
    # iGPU to fall back on; a single-GPU desktop has nothing to offload to.
    powerManagement.finegrained = false;
    # Open kernel module (recommended on Ada/AD104 since driver 555).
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

  # nvidia-container-toolkit: CUDA containers (Docker / Podman via CDI) see the RTX 4070 SUPER.
  hardware.nvidia-container-toolkit.enable = true;

  environment.sessionVariables = {
    LIBVA_DRIVER_NAME = "nvidia";
    GBM_BACKEND = "nvidia-drm";
    __GLX_VENDOR_LIBRARY_NAME = "nvidia";
    NVD_BACKEND = "direct";
    CUDA_PATH = "${pkgs.cudaPackages.cudatoolkit}";
    CUDA_HOME = "${pkgs.cudaPackages.cudatoolkit}";
    # Ada Lovelace (RTX 4070 SUPER, SM 8.9) for PyTorch / ExLlamaV3 source builds.
    TORCH_CUDA_ARCH_LIST = "8.9";
    # OpenMP threads must not busy-wait (they starve the CUDA feeder threads).
    KMP_BLOCKTIME = "0";
    OMP_WAIT_POLICY = "PASSIVE";
  };

  environment.systemPackages = with pkgs; [
    cudaPackages.cudatoolkit
    nvtop
    vulkan-tools
  ];

  # Python AI / manylinux venvs (ComfyUI / ExLlamaV3 / PyTorch / uv) link CUDA,
  # libstdc++, zstd, and codec libraries directly via nix-ld.
  programs.nix-ld.libraries = with pkgs; [
    cudaPackages.cudatoolkit
    stdenv.cc.cc.lib
    zstd
    xz
    bzip2
    ncurses
    ffmpeg
  ];
}
