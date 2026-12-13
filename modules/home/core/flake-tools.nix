# Scripts that used to be started as ~/MySettings/scripts/... are installed
# into the Nix store. Commands that must edit or build the checkout receive
# mitac.repoPath (default: lib/machine.nix).
{
  config,
  inputs,
  lib,
  pkgs,
  flakeTarget ? null,
  ...
}:
let
  machine = import ../../../lib/machine.nix;
  repoPath = config.mitac.repoPath;
  agenixPkg = inputs.agenix.packages.${pkgs.stdenv.hostPlatform.system}.default;

  wrapWithEnv =
    extraEnv: name: runtimeInputs: script:
    pkgs.writeShellApplication {
      inherit name runtimeInputs;
      text = ''
        export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
        export FLAKE_CHECK_BIN=${lib.escapeShellArg (lib.getExe pkgs.flake-update-check-flake)}
        ${extraEnv}
        exec ${pkgs.bash}/bin/bash ${script} ${lib.escapeShellArg repoPath} "$@"
      '';
    };

  wrap = wrapWithEnv "";

  netTools = [
    pkgs.cacert
    pkgs.coreutils
    pkgs.curl
    pkgs.gawk
    pkgs.git
    pkgs.gnugrep
    pkgs.gnused
    pkgs.jq
    pkgs.nix
  ];

  flakeUpdateCheck = wrap "flake-update-check" (
    netTools
    ++ [
      pkgs.libnotify
    ]
  ) ../../../scripts/flake-update-check.sh;
  flakeUpdate =
    wrapWithEnv
      ''
        export MITAC_FLAKE_HOST=${lib.escapeShellArg config.mitac.flakeHost}
        export MITAC_HIRAGINO_DIR=${lib.escapeShellArg machine.hiraginoDir}
        export MITAC_LOLIFOX_ARCHIVE=${lib.escapeShellArg machine.lolifoxArchive}
        export MITAC_FLAKE_UPDATE_CHECK=${lib.escapeShellArg (lib.getExe flakeUpdateCheck)}
      ''
      "flake-update"
      (
        netTools
        ++ [
          pkgs.nix-output-monitor
          pkgs.nodejs-official
        ]
      )
      ../../../scripts/flake-update.sh;
  # Compare the live checkout with the running system's embedded build identity.
  mySettingsStatus = wrap "my-settings-status" netTools ../../../scripts/my-settings-status.sh;
  secretsTool = wrap "secrets" [
    agenixPkg
    pkgs.age
    pkgs.coreutils
    pkgs.git
    pkgs.gnugrep
    pkgs.gnused
    pkgs.jq
    pkgs.nix
    pkgs.nm-agenix
    pkgs.rbw
  ] ../../../scripts/secrets-tool.sh;
in
{
  options.mitac = {
    repoPath = lib.mkOption {
      type = lib.types.str;
      default = machine.repoPath;
      description = ''
        Working copy of this flake. rebuild and flake-update run Nix against
        this directory. Change the default in lib/machine.nix.
      '';
    };

    flakeHost = lib.mkOption {
      type = lib.types.str;
      default = if flakeTarget != null then flakeTarget else machine.flakeHost;
      description = "nixosConfigurations name appended by rebuild.";
    };

    scripts = lib.mkOption {
      type = lib.types.attrsOf lib.types.package;
      internal = true;
      default = { };
      description = "Checkout scripts packaged into the Nix store.";
    };
  };

  config = {
    mitac.scripts = {
      inherit
        flakeUpdate
        flakeUpdateCheck
        mySettingsStatus
        secretsTool
        ;
    };

    home.packages = [
      flakeUpdate
      flakeUpdateCheck
      mySettingsStatus
      secretsTool
    ];
  };
}
