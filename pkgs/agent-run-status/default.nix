# Small user service that speaks T3 Code's orchestration v2 RPC and writes
# $XDG_RUNTIME_DIR/agent-run-status.json for the Colorshell agent-run card.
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
