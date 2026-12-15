# GALLERIA desktop audio: PipeWire + WirePlumber + ALSA (32-bit) +
# PulseAudio compat + RTKit + Bluetooth. Realtek ALC897 (10EC:0897) plus
# NVIDIA HDMI/DP audio (10DE:00A5); RNNoise replaces NVIDIA Broadcast /
# ASUS AI Noise Cancelation, the null-sink replaces VB-Audio Virtual Cable.
{ pkgs, ... }:

{
  services.pulseaudio.enable = false;
  security.rtkit.enable = true;

  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    wireplumber.enable = true;

    extraConfig.pipewire = {
      # RNNoise LADSPA noise-canceling virtual microphone (filter-chain).
      "99-input-denoising" = {
        "context.modules" = [
          {
            name = "libpipewire-module-filter-chain";
            args = {
              "node.description" = "Noise Canceling Source";
              "media.name" = "Noise Canceling Source";
              "filter.graph" = {
                nodes = [
                  {
                    type = "ladspa";
                    name = "rnnoise";
                    plugin = "${pkgs.rnnoise-plugin.ladspa}/lib/ladspa/librnnoise_ladspa.so";
                    label = "noise_suppressor_mono";
                    control = {
                      "VAD Threshold (%)" = 30.0;
                    };
                  }
                ];
              };
              "capture.props" = {
                "node.name" = "capture.rnnoise_source";
                "node.passive" = true;
                "audio.rate" = 48000;
              };
              "playback.props" = {
                "node.name" = "rnnoise_source";
                "media.class" = "Audio/Source";
                "audio.rate" = 48000;
              };
            };
          }
        ];
      };

      # Virtual Audio Cable (Line 1): persistent null sink for app -> app
      # routing (OBS, Discord, VoiceMeeter-style chains on Windows).
      # Low `priority.session` ensures hardware sinks (ALC897 / HDMI) stay default.
      "99-virtual-cable" = {
        "context.objects" = [
          {
            factory = "adapter";
            args = {
              "factory.name" = "support.null-audio-sink";
              "node.name" = "virtual-cable-line1";
              "node.description" = "Virtual Audio Cable (Line 1)";
              "media.class" = "Audio/Sink";
              "object.linger" = true;
              "priority.session" = 100;
              "audio.position" = [
                "FL"
                "FR"
              ];
            };
          }
        ];
      };
    };

    # Explicit high-quality Bluetooth codecs for paired devices (Nothing Ear (a), etc.).
    wireplumber.extraConfig."10-bluetooth-codecs" = {
      "monitor.bluez.properties" = {
        "bluez5.enable-sbc-xq" = true;
        "bluez5.enable-msbc" = true;
        "bluez5.enable-hw-volume" = true;
        "bluez5.codecs" = [
          "sbc"
          "sbc_xq"
          "aac"
          "ldac"
          "aptx"
          "aptx_hd"
        ];
      };
    };
  };

  # Bluetooth + A2DP/HFP audio (WirePlumber / PipeWire).
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };

  environment.systemPackages = with pkgs; [
    helvum
    qpwgraph
    easyeffects
    pavucontrol
  ];
}
