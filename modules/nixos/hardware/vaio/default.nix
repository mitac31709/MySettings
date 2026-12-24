# VAIO laptop (Intel 8th+ gen iGPU) overrides beyond ./laptop.nix.
{ ... }:

{
  imports = [
    ./audio.nix
    ./lte.nix
    ./power.nix
  ];

  # Prevent VAIO VJPK13C12N i8042 PS/2 controller from dropping KEY_UP (break)
  # scan codes under active multiplexing (touchpad already uses I2C HID ELAN0902).
  boot.kernelParams = [
    "i8042.nomux=1"
    "i8042.reset=1"
  ];
}
