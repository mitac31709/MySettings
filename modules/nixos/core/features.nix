# On/off switches for optional parts of the workstation.
# Every switch defaults to true, which is today's behavior. To drop a part on
# one host, set it in hosts/<name>/default.nix, e.g. `mitac.features.niri = false;`.
# NixOS modules read `config.mitac.features.*`; Home Manager modules read
# `osConfig.mitac.features.*`.
{ lib, ... }:

let
  feature =
    description:
    lib.mkOption {
      type = lib.types.bool;
      default = true;
      inherit description;
    };
in
{
  options.mitac.features = {
    niri = feature "Niri compositor session (second session next to Hyprland) and its Home Manager config.";
    activitywatch = feature "ActivityWatch server and watchers (Home Manager user services).";
    whatpulse = feature "WhatPulse app (Home Manager) and the whatpulse-pcap-service system service.";
    jquake = feature "JQuake earthquake early-warning app and its user service.";
    localLlm = feature "On-demand llama.cpp server manager (local-llm) and its user services.";
  };
}
