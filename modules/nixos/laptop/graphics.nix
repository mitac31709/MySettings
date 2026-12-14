# Shared Intel laptop firmware + VA-API (8th+ gen iGPU / SOF).
{ pkgs, ... }:

{
  # SOF DSP firmware (Tiger Lake Chromebook + 10th+ gen Intel VAIO).
  # Keep redistributable firmware from modules/nixos/core/default.nix and add SOF here.
  hardware.firmware = [ pkgs.sof-firmware ];

  # Ice Lake eDP (VAIO) previously hit `i915_flip` GPU hangs with PSR/DC enabled.
  # Testing kernel 6.18+ defaults (both PSR and DC5/DC6 enabled) so the SoC can
  # enter DC6 and Package C6-C10 at idle. If flip hangs / fake iowait return,
  # re-add `boot.kernelParams = [ "i915.enable_psr=0" ];` (and `enable_dc=0` if needed).

  # Intel iGPU (8th+ gen / Iris Xe / Core Ultra): VA-API for Parsec's
  # FFMPEG hardware encode/decode. Without intel-media-driver there is no
  # iHD_drv_video.so under /run/opengl-driver and Parsec falls back to software.
  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [ intel-media-driver ];
  };

  environment.sessionVariables.LIBVA_DRIVER_NAME = "iHD";
}
