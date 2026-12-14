# Shared Intel laptop firmware + VA-API (8th+ gen iGPU / SOF).
{ pkgs, ... }:

{
  # SOF DSP firmware (Tiger Lake Chromebook + 10th+ gen Intel VAIO).
  # Keep redistributable firmware from modules/nixos/core/default.nix and add SOF here.
  hardware.firmware = [ pkgs.sof-firmware ];

  # Ice Lake eDP (VAIO): i915_flip stuck in drm_atomic_helper_wait_for_flip_done
  # (GPU HANG ecode 11:0:00000000) when PSR is enabled.
  # Keep PSR disabled, but re-enable display DC states (DC5/DC6) on kernel 6.18+
  # so the SoC can enter Package C6-C10 at idle (re-add `i915.enable_dc=0` if
  # flip hangs return).
  boot.kernelParams = [
    "i915.enable_psr=0"
  ];

  # Intel iGPU (8th+ gen / Iris Xe / Core Ultra): VA-API for Parsec's
  # FFMPEG hardware encode/decode. Without intel-media-driver there is no
  # iHD_drv_video.so under /run/opengl-driver and Parsec falls back to software.
  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [ intel-media-driver ];
  };

  environment.sessionVariables.LIBVA_DRIVER_NAME = "iHD";
}
