# ACPI power-button + keyd chord watcher over Linux evdev (zero-dependency Go).
{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "power-chords";
  version = "0.1.0";

  src = ./.;
  vendorHash = null;

  meta = {
    description = "Power-button chords across separate evdev input devices";
    platforms = lib.platforms.linux;
    mainProgram = "power-chords";
  };
}
