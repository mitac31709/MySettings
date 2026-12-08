# Declarative Hermes Agent wiring for host `ubuntu` (GMKtec NucBox G3).
#
# Manages:
#   - hermes-gateway.service (single owner profile `default` + public `siesta-safe`)
#   - CLI / ACP wrapper commands (`hermes`, `hermes-acp`, `hermes-agent`,
#     `hermes-acp-t3`, `grokbot` compatibility alias -> default, `siesta-safe`)
#     exposed both in system PATH and via ~/.local/bin/* symlinks
#   - Generic custom skills symlinked into ~/.hermes/skills/ from the Nix store
#
# Personal/dynamic state (SOUL.md, memories/, state.db, secrets/, mitac-context,
# dosei-style, grokbot-memory) remains mutable under ~/.hermes and is backed up
# daily by restic (`backup.nix`).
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

  hermesAgentWrapper = pkgs.writeShellScriptBin "hermes-agent" ''
    exec ${hermesBin} --run-module run_agent "$@"
  '';

  # Compatibility alias after merging `grokbot` into `default`
  # (used by ~/dosei/bin/generate.sh and manual runs).
  grokbotWrapper = pkgs.writeShellScriptBin "grokbot" ''
    exec ${hermesBin} "$@"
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
    "hermes-agent" = "${hermesAgentWrapper}/bin/hermes-agent";
    "hermes-acp-t3" = "${hermesAcpT3Wrapper}/bin/hermes-acp-t3";
    "grokbot" = "${grokbotWrapper}/bin/grokbot";
    "siesta-safe" = "${siestaSafeWrapper}/bin/siesta-safe";
  };

  # Generic custom skills managed declaratively in Nix store and linked into
  # ~/.hermes/skills/<relpath>.
  declaredSkills = {
    "grokbot/interrupt-resume" = ./hermes-skills/interrupt-resume;
    "grokbot/nix-config-refactor" = ./hermes-skills/nix-config-refactor;
    "grokbot/pick-tools-from-stars" = ./hermes-skills/pick-tools-from-stars;
    "grokbot/teiki-test-materials" = ./hermes-skills/teiki-test-materials;
    "creative/math-explainer-video" = ./hermes-skills/math-explainer-video;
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

  linkSkillCmds = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (rel: src: ''
      link="${hermesHome}/skills/${rel}"
      parent="$(dirname "$link")"
      install -d -m 0755 -o ${user} -g ${group} "$parent"
      if [ -d "$link" ] && [ ! -L "$link" ]; then
        rm -rf "$link"
      fi
      ln -sfn ${lib.escapeShellArg "${src}"} "$link"
      chown -h ${user}:${group} "$link"
    '') declaredSkills
  );
in
{
  environment.systemPackages = [
    hermesWrapper
    hermesAcpWrapper
    hermesAgentWrapper
    hermesAcpT3Wrapper
    grokbotWrapper
    siestaSafeWrapper
  ];

  # Sync declarative wrappers into ~/.local/bin and generic skills into ~/.hermes/skills.
  system.activationScripts.hermesDeclaredAssets = lib.stringAfter [ "users" ] ''
    if [ -d ${lib.escapeShellArg homeDir} ]; then
      install -d -m 0755 -o ${user} -g ${group} ${lib.escapeShellArg "${homeDir}/.local/bin"}
      ${linkWrapperCmds}
    fi
    if [ -d ${lib.escapeShellArg "${hermesHome}/skills"} ]; then
      ${linkSkillCmds}
    fi
  '';

  # TODO: Hermes auth/API secrets live under ~/.hermes/ (.env, auth.json).
  systemd.services.hermes-gateway = {
    description = "Hermes Agent Gateway - Messaging Platform Integration";
    after = [ "network-online.target" ];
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
        "PATH=${hermesHome}/hermes-agent/node_modules/.bin:${hermesHome}/tools/node-26.12.1-linux-x64/bin:${hermesHome}/tools/npm-12.2.2-linux-x64/bin:${homeDir}/.local/bin:/run/current-system/sw/bin"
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
