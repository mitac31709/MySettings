# Server-only agenix secret declarations.
# Reuses the same Bitwarden master key (`/etc/agenix/master.key`, public key in
# `servers/secrets/master-pubkey.txt`), while keeping module definitions and
# server-specific `.age` files completely decoupled from desktop hosts.
{
  inputs,
  lib,
  pkgs,
  ...
}:
let
  user = "mitac";
  secretsDir = ../secrets;
  hasSecretFile = filename: builtins.pathExists (secretsDir + "/${filename}");
in
{
  age.identityPaths = [ "/etc/agenix/master.key" ];

  age.secrets = lib.mkMerge [
    (lib.optionalAttrs (hasSecretFile "restic-home-password.age") {
      "restic-home-password" = {
        file = secretsDir + "/restic-home-password.age";
        owner = user;
        group = "users";
        mode = "0400";
      };
    })
    (lib.optionalAttrs (hasSecretFile "rclone-conf.age") {
      "rclone-conf" = {
        file = secretsDir + "/rclone-conf.age";
        owner = user;
        group = "users";
        mode = "0400";
      };
    })
    (lib.optionalAttrs (hasSecretFile "gh-hosts.yml.age") {
      "gh-hosts.yml" = {
        file = secretsDir + "/gh-hosts.yml.age";
        owner = user;
        group = "users";
        mode = "0400";
      };
    })
    (lib.optionalAttrs (hasSecretFile "ubuntu-win-credentials.age") {
      # CIFS credentials for //192.168.1.33/photos on host ubuntu.
      "ubuntu-win-credentials" = {
        file = secretsDir + "/ubuntu-win-credentials.age";
        owner = "root";
        group = "root";
        mode = "0400";
      };
    })
    (lib.optionalAttrs (hasSecretFile "ubuntu-zstdvpn-env.age") {
      # EnvironmentFile (SLOWLINK_PSK=...) for zstdvpn-server container on host ubuntu.
      "ubuntu-zstdvpn-env" = {
        file = secretsDir + "/ubuntu-zstdvpn-env.age";
        owner = "root";
        group = "root";
        mode = "0400";
      };
    })
  ];

  systemd.tmpfiles.rules = [
    "d /etc/agenix 0700 root root -"
  ];

  environment.systemPackages = [
    pkgs.age
    inputs.agenix.packages.${pkgs.stdenv.hostPlatform.system}.default
  ];
}
