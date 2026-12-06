# Declarative secrets via agenix, unlocked by a single shared master age key
# kept in Bitwarden (`agenix-master-key`) and installed at `/etc/agenix/master.key`.
#
# Each secret under `../../../secrets/*.age` is wired conditionally with
# `builtins.pathExists` so pure flake evaluation / CI always succeeds even before
# secrets are generated, and activates seamlessly once encrypted and git-tracked.
{
  config,
  inputs,
  lib,
  pkgs,
  flakeTarget ? "chromebook",
  ...
}:

let
  user = "mitac";
  secretsDir = ../../../secrets;
  hasSecretFile = filename: builtins.pathExists (secretsDir + "/${filename}");
  lanMouseSecretFile = "lan-mouse-${flakeTarget}.pem.age";
  nmConnectionsPath = config.age.secrets."nm-connections".path or "/run/agenix/nm-connections";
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
    (lib.optionalAttrs (hasSecretFile "nm-connections.age") {
      "nm-connections" = {
        file = secretsDir + "/nm-connections.age";
        owner = "root";
        group = "root";
        mode = "0600";
      };
    })
    (lib.optionalAttrs (hasSecretFile "tailscale-authkey.age") {
      "tailscale-authkey" = {
        file = secretsDir + "/tailscale-authkey.age";
        owner = "root";
        group = "root";
        mode = "0400";
      };
    })
    (lib.optionalAttrs (hasSecretFile "id-wsl-builder.age") {
      # Separate root (nix-daemon) and user (ssh client) descriptors from one ciphertext.
      "id-wsl-builder-root" = {
        file = secretsDir + "/id-wsl-builder.age";
        owner = "root";
        group = "root";
        mode = "0400";
      };
      "id-wsl-builder-user" = {
        file = secretsDir + "/id-wsl-builder.age";
        owner = user;
        group = "users";
        mode = "0400";
      };
    })
    (lib.optionalAttrs (hasSecretFile "id-ed25519.age") {
      "id-ed25519" = {
        file = secretsDir + "/id-ed25519.age";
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
    (lib.optionalAttrs (hasSecretFile "user-env.age") {
      "user-env" = {
        file = secretsDir + "/user-env.age";
        owner = user;
        group = "users";
        mode = "0400";
      };
    })
    (lib.optionalAttrs (hasSecretFile "wol-pc-env.age") {
      "wol-pc-env" = {
        file = secretsDir + "/wol-pc-env.age";
        owner = user;
        group = "users";
        mode = "0400";
      };
    })
    (lib.optionalAttrs (hasSecretFile "adbkey.age") {
      "adbkey" = {
        file = secretsDir + "/adbkey.age";
        owner = user;
        group = "users";
        mode = "0400";
      };
    })
    (lib.optionalAttrs (hasSecretFile "opencode-service.json.age") {
      "opencode-service.json" = {
        file = secretsDir + "/opencode-service.json.age";
        owner = user;
        group = "users";
        mode = "0400";
      };
    })
    (lib.optionalAttrs (hasSecretFile lanMouseSecretFile) {
      # Share one per-host TLS identity across mitac and the greetd greeter so
      # peers see the same fingerprint at the login screen and in Hyprland.
      "lan-mouse-pem" = {
        file = secretsDir + "/${lanMouseSecretFile}";
        owner = user;
        group = "users";
        mode = "0400";
      };
      "lan-mouse-greeter-pem" = {
        file = secretsDir + "/${lanMouseSecretFile}";
        owner = "greeter";
        group = "greeter";
        mode = "0400";
      };
    })
    # X (Twitter) cookies.txt for gallery-dl; only vaio's x-likes-wallpaper uses it.
    (lib.optionalAttrs (flakeTarget == "vaio" && hasSecretFile "x-likes-cookies.txt.age") {
      "x-likes-cookies.txt" = {
        file = secretsDir + "/x-likes-cookies.txt.age";
        owner = user;
        group = "users";
        mode = "0400";
      };
    })
    # Apple iCloud CalDAV credentials (ICLOUD_CALDAV_USERNAME / ICLOUD_CALDAV_PASSWORD).
    (lib.optionalAttrs (hasSecretFile "icloud-calendar-env.age") {
      "icloud-calendar-env" = {
        file = secretsDir + "/icloud-calendar-env.age";
        owner = user;
        group = "users";
        mode = "0400";
      };
    })
  ];

  systemd = {
    # Keep /etc/agenix strictly root-only even before the first key is written.
    tmpfiles.rules = [
      "d /etc/agenix 0700 root root -"
    ];

    services = {
      nm-agenix-profiles = lib.mkIf (hasSecretFile "nm-connections.age") {
        description = "Load agenix-encrypted NetworkManager profiles";
        wantedBy = [ "multi-user.target" ];
        after = [ "NetworkManager.service" ];
        wants = [ "NetworkManager.service" ];
        before = [ "network-online.target" ];
        restartTriggers = [
          (builtins.hashFile "sha256" (secretsDir + "/nm-connections.age"))
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.nm-agenix}/bin/nm-agenix deploy --src ${lib.escapeShellArg nmConnectionsPath}";
        };
      };

      # Automatically sync imperative Wi-Fi additions/edits (nmcli / nmtui) back
      # into secrets/nm-connections.age without needing interactive unlock.
      nm-agenix-sync = {
        description = "Sync local NetworkManager Wi-Fi profiles into secrets/nm-connections.age";
        wantedBy = [ "multi-user.target" ];
        after = [
          "NetworkManager.service"
          "nm-agenix-profiles.service"
        ];
        unitConfig = {
          ConditionPathExists = "/home/${user}/MySettings/secrets/master-pubkey.txt";
          ConditionDirectoryNotEmpty = "/etc/NetworkManager/system-connections";
        };
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.nm-agenix}/bin/nm-agenix sync --secrets-dir /home/${user}/MySettings/secrets --master-key /etc/agenix/master.key --skip-if-locked";
        };
      };
    };

    paths.nm-agenix-sync = {
      description = "Watch NetworkManager profiles and sync Wi-Fi changes into secrets/nm-connections.age";
      wantedBy = [ "multi-user.target" ];
      unitConfig = {
        ConditionPathExists = "/home/${user}/MySettings/secrets/master-pubkey.txt";
      };
      pathConfig = {
        PathChanged = "/etc/NetworkManager/system-connections";
        Unit = "nm-agenix-sync.service";
      };
    };
  };

  services.tailscale.authKeyFile = lib.mkIf (hasSecretFile "tailscale-authkey.age") (
    lib.mkDefault config.age.secrets."tailscale-authkey".path
  );

  environment.systemPackages = [
    pkgs.age
    inputs.agenix.packages.${pkgs.stdenv.hostPlatform.system}.default
  ];
}
