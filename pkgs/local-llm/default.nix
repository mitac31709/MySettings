{
  lib,
  buildGoModule,
}:

buildGoModule {
  pname = "local-llm";
  version = "1.0.0";
  src = ./.;
  vendorHash = null;

  meta = {
    description = "On-demand llama.cpp server manager, CLI, and ACP stdio server for Qwen3.5-4B";
    platforms = lib.platforms.linux;
    mainProgram = "local-llm";
  };
}
