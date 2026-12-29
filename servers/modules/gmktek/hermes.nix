# Minimal declarative Hermes Agent wiring for host `gmktek` (GMKtec NucBox G3).
#
# Manages only:
#   - hermes-gateway.service (ordered after honcho.service)
#   - CLI / ACP wrapper commands (`hermes`, `hermes-acp`, `hermes-acp-t3`, `siesta-safe`)
#
# Mutable state (config.yaml, honcho.json, SOUL.md, memories/, skills/, cron/,
# state.db, .env, auth.json) lives solely under ~/.hermes (no Nix-side skill
# copy sync) and is backed up daily by restic (`backup.nix`).
{
  lib,
  pkgs,
  ...
}:
let
  user = "mitac";
  group = "users";
  homeDir = "/home/${user}";
  hermesHome = "${homeDir}/.hermes";
  hermesBin = "${hermesHome}/hermes-agent/.hermes/bin/hermes";
  hermesAcpBin = "${hermesHome}/hermes-agent/.hermes/bin/hermes-acp";

  hermesWrapper = pkgs.writeShellScriptBin "hermes" ''
    exec ${hermesBin} "$@"
  '';

  hermesAcpWrapper = pkgs.writeShellScriptBin "hermes-acp" ''
    exec ${hermesAcpBin} "$@"
  '';

  siestaSafeWrapper = pkgs.writeShellScriptBin "siesta-safe" ''
    exec ${hermesBin} -p siesta-safe "$@"
  '';

  # ACP JSON-RPC shim for T3 Code clients: rewrites non-existent `params.cwd` to `~`.
  hermesAcpT3Wrapper = pkgs.writers.writePython3Bin "hermes-acp-t3" { doCheck = false; } ''
    import json
    import os
    import signal
    import subprocess
    import sys

    METHODS_WITH_CWD = {"session/new", "session/load", "session/fork", "session/resume"}
    FALLBACK_CWD = os.path.expanduser("~")

    proc = subprocess.Popen(
        ["${hermesAcpWrapper}/bin/hermes-acp"],
        stdin=subprocess.PIPE,
        stdout=sys.stdout,
        stderr=sys.stderr,
    )


    def forward_sig(signum, _frame):
        if proc.poll() is None:
            proc.send_signal(signum)


    signal.signal(signal.SIGTERM, forward_sig)
    signal.signal(signal.SIGINT, forward_sig)

    try:
        for line in sys.stdin.buffer:
            out = line
            try:
                msg = json.loads(line.decode("utf-8"))
                if isinstance(msg, dict) and msg.get("method") in METHODS_WITH_CWD:
                    params = msg.get("params")
                    if isinstance(params, dict):
                        cwd = params.get("cwd")
                        if isinstance(cwd, str) and not os.path.isdir(cwd):
                            params["cwd"] = FALLBACK_CWD
                            out = (json.dumps(msg, ensure_ascii=False) + "\n").encode("utf-8")
            except Exception:
                pass
            proc.stdin.write(out)
            proc.stdin.flush()
    except BrokenPipeError:
        pass
    finally:
        if proc.stdin:
            try:
                proc.stdin.close()
            except Exception:
                pass

    sys.exit(proc.wait())
  '';

  wrappers = {
    "hermes" = "${hermesWrapper}/bin/hermes";
    "hermes-acp" = "${hermesAcpWrapper}/bin/hermes-acp";
    "hermes-acp-t3" = "${hermesAcpT3Wrapper}/bin/hermes-acp-t3";
    "siesta-safe" = "${siestaSafeWrapper}/bin/siesta-safe";
  };

  linkWrapperCmds = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: target: ''
      link="${homeDir}/.local/bin/${name}"
      if [ -e "$link" ] && [ ! -L "$link" ]; then
        rm -f "$link"
      fi
      ln -sfn ${lib.escapeShellArg target} "$link"
      chown -h ${user}:${group} "$link"
    '') wrappers
  );
in
{
  environment.systemPackages = [
    hermesWrapper
    hermesAcpWrapper
    hermesAcpT3Wrapper
    siestaSafeWrapper
  ];

  system.activationScripts.hermesWrappers = lib.stringAfter [ "users" ] ''
    if [ -d ${lib.escapeShellArg homeDir} ]; then
      install -d -m 0755 -o ${user} -g ${group} ${lib.escapeShellArg "${homeDir}/.local/bin"}
      ${linkWrapperCmds}
    fi
  '';

  systemd.services.hermes-gateway = {
    description = "Hermes Agent Gateway - Messaging Platform Integration";
    after = [
      "network-online.target"
      "honcho.service"
    ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    unitConfig = {
      StartLimitIntervalSec = 0;
      ConditionPathExists = hermesBin;
    };
    serviceConfig = {
      User = user;
      Group = group;
      WorkingDirectory = hermesHome;
      Environment = [
        "HOME=${homeDir}"
        "PATH=${hermesHome}/hermes-agent/node_modules/.bin:${homeDir}/.local/bin:/run/current-system/sw/bin"
        "HERMES_HOME=${hermesHome}"
        "HERMES_SUPERVISED_CHILD=1"
      ];
      ExecStart = ''"${hermesBin}" "gateway" "run"'';
      Restart = "always";
      RestartSec = 5;
      RestartForceExitStatus = 75;
      SuccessExitStatus = 75;
      RestartPreventExitStatus = 78;
      KillMode = "mixed";
      ExecReload = "${pkgs.coreutils}/bin/kill -USR1 $MAINPID";
      ExecStop = ''-"${hermesBin}" "--run-module" "gateway.systemd_stop_mark"'';
      ExecStopPost = ''-"${hermesBin}" "--run-module" "gateway.cgroup_cleanup"'';
      TimeoutStopSec = 70;
    };
  };
}
