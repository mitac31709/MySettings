# Shared Intel laptop firmware + VA-API (8th+ gen iGPU / SOF).
{ pkgs, ... }:

{
  # SOF DSP firmware (Tiger Lake Chromebook + 10th+ gen Intel VAIO).
  # Keep redistributable firmware from modules/nixos/core/default.nix and add SOF here.
  hardware.firmware = [ pkgs.sof-firmware ];

  # Ice Lake eDP (VAIO): PSR and display DC states (DC5/DC6) cause `i915_flip`
  # stalls / page-flip delays (lock screen input/render stall after resume and
  # overall UI lag) even on kernel 6.18+. Keep both disabled.
  boot.kernelParams = [
    "i915.enable_psr=0"
    "i915.enable_dc=0"
  ];

  # Intel iGPU (8th+ gen / Iris Xe / Core Ultra): VA-API for Parsec's
  # FFMPEG hardware encode/decode. Without intel-media-driver there is no
  # iHD_drv_video.so under /run/opengl-driver and Parsec falls back to software.
  hardware.graphics = {
    enable = true;
    # Required for 32-bit Wine/DXVK/Vulkan games launched through Lutris.
    enable32Bit = true;
    extraPackages = with pkgs; [ intel-media-driver ];
  };

  # Relax i915 rcs0 preemption timeout from the 640 ms default so heavy DXVK/3D
  # shader & draw-call bursts on low-power Intel iGPUs do not trip premature GPU
  # hang resets (`VK_ERROR_DEVICE_LOST`). Heartbeat (default 2500 ms) still
  # catches genuine hangs.
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="drm", KERNEL=="card[0-9]|card[0-9][0-9]", DRIVERS=="i915", ATTR{engine/rcs0/preempt_timeout_ms}="10000"
  '';

  environment.sessionVariables.LIBVA_DRIVER_NAME = "iHD";
}
