# On/off switches for optional parts of the workstation.
# Every switch defaults to true, which is today's behavior. To drop a part on
# one host, set it in hosts/<name>/default.nix, e.g. `mitac.features.jquake = false;`.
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
    cosmic = feature "COSMIC desktop environment session (optional session alongside Hyprland).";
    activitywatch = feature "ActivityWatch server and watchers (Home Manager user services).";
    whatpulse = feature "WhatPulse app (Home Manager).";
    jquake = feature "JQuake earthquake early-warning app and its user service.";
    localLlm = feature "On-demand llama.cpp server manager (local-llm) and its user services.";
    powerSave = feature "Laptop battery/AC auto-switch watcher (power-save-watcher user service).";
  };
}
