# VAIO laptop audio: PipeWire + WirePlumber + ALSA/PulseAudio compat + Bluetooth.
_:

{
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;

  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    wireplumber.enable = true;
  };

  # Bluetooth + A2DP/HFP audio (WirePlumber / PipeWire).
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = false;
  };
}
