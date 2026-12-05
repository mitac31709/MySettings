# Small user service that speaks t3code 0.1.11's orchestration v2 RPC and writes
# $XDG_RUNTIME_DIR/agent-run-status.json for the Colorshell agent-run card.
# The protocol is pinned: modules/home/desktop/hyprland.nix refuses to evaluate when
# pkgs.t3code.version is not 0.1.11.
{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "agent-run-status";
  version = "0.1.11";

  src = ./.;
  vendorHash = null;

  meta = {
    description = "T3 Code run-status bridge for the Colorshell agent card";
    homepage = "https://github.com/pingdotgg/t3code";
    license = lib.licenses.mit;
    mainProgram = "agent-run-status";
    platforms = lib.platforms.linux;
  };
}
