# On-demand Google Colab Inkling 2 Mini OpenAI-compatible proxy (`colab-inkling`).
# Exposes http://127.0.0.1:18924/v1 for OpenCode / T3 Code subagents.
# Wakes a Colab GPU (default L4) via google-colab-cli on first inference request
# and auto-stops after idle timeout (default 900s) so compute units aren't wasted.
# Optional overrides can be placed in ~/.config/colab-inkling/env.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  colabInkling = pkgs.writeShellApplication {
    name = "colab-inkling";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.openssh
      pkgs.uv
    ];
    text = ''
      export PATH="$HOME/.local/bin:$PATH"
      export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      exec ${lib.getExe pkgs.colab-inkling} "$@"
    '';
  };
in
{
  home.packages = [ colabInkling ];

  systemd.user.services.colab-inkling-proxy = {
    Unit = {
      Description = "On-demand Google Colab Inkling 2 Mini OpenAI-compatible proxy";
      After = [ "network-online.target" ];
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
    };
    Service = {
      Type = "simple";
      Environment = [
        "PATH=${config.home.homeDirectory}/.local/bin:/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin"
        "COLAB_INKLING_HOST=127.0.0.1"
        "COLAB_INKLING_PORT=18924"
        "COLAB_INKLING_GPU=L4"
        "COLAB_INKLING_MODEL=inkling-2-mini"
        "COLAB_INKLING_IDLE_TIMEOUT=900"
        "COLAB_INKLING_DISCONNECT_TIMEOUT=180"
      ];
      EnvironmentFile = "-%h/.config/colab-inkling/env";
      ExecStart = "${lib.getExe colabInkling} serve";
      TimeoutStopSec = 30;
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };
}
