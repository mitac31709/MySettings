# Chromebook USB-C power-role policy via Cros EC ioctl (zero-dependency Go).
{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "chromebook-typec-prefer-sink";
  version = "0.1.0";

  src = ./.;
  vendorHash = null;

  meta = {
    description = "Chromebook USB-C power-role policy via Cros EC";
    platforms = lib.platforms.linux;
    mainProgram = "chromebook-typec-prefer-sink";
  };
}
