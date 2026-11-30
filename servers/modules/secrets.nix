# Server-only agenix secret declarations.
# Reuses the same Bitwarden master key (`/etc/agenix/master.key`, public key in
# `servers/secrets/master-pubkey.txt`) while remaining decoupled from desktop hosts.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  secretsDir = ../secrets;
  hasSecret = name: builtins.pathExists (secretsDir + "/${name}");
  userSecret = file: {
    file = secretsDir + "/${file}";
    owner = "mitac";
    group = "users";
    mode = "0400";
  };
  rootSecret = file: {
    file = secretsDir + "/${file}";
    owner = "root";
    group = "root";
    mode = "0400";
  };
in
{
  age.identityPaths = [ "/etc/agenix/master.key" ];

  age.secrets = {
    "restic-home-password" = userSecret "restic-home-password.age";
    "rclone-conf" = userSecret "rclone-conf.age";
    "gh-hosts.yml" = userSecret "gh-hosts.yml.age";
  }
  // lib.optionalAttrs (hasSecret "ubuntu-win-credentials.age") {
    # CIFS credentials for //192.168.1.33/photos on host ubuntu.
    "ubuntu-win-credentials" = rootSecret "ubuntu-win-credentials.age";
  }
  // lib.optionalAttrs (hasSecret "ubuntu-zstdvpn-env.age") {
    # EnvironmentFile (SLOWLINK_PSK=...) for zstdvpn-server container on host ubuntu.
    "ubuntu-zstdvpn-env" = rootSecret "ubuntu-zstdvpn-env.age";
  };

  systemd.tmpfiles.rules = [
    "d /etc/agenix 0700 root root -"
    "d /home/mitac/.config 0755 mitac users -"
    "d /home/mitac/.config/gh 0700 mitac users -"
    "L+ /home/mitac/.config/gh/hosts.yml - - - - ${config.age.secrets."gh-hosts.yml".path}"
  ];

  environment.systemPackages = [
    pkgs.age
    inputs.agenix.packages.${pkgs.stdenv.hostPlatform.system}.default
  ];
}
