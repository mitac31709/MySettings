# On-demand llama.cpp local LLM backend and CLI (`local-llm`, Qwen3.5-4B Q4_K_M).
{
  lib,
  pkgs,
  osConfig,
  flakeTarget ? "chromebook",
  ...
}:

let
  isGalleria = flakeTarget == "galleria";
  llamaPkg = if isGalleria then pkgs.llama-cpp-vulkan else pkgs.llama-cpp;

  localLlm = pkgs.writeShellApplication {
    name = "local-llm";
    runtimeInputs = [
      pkgs.coreutils
      llamaPkg
      pkgs.xdg-utils
    ];
    text = ''
      export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      export LOCAL_LLM_LLAMA_SERVER=${lib.getExe' llamaPkg "llama-server"}
      export LOCAL_LLM_LLAMA_CLI=${lib.getExe' llamaPkg "llama-cli"}
      export LOCAL_LLM_BACKEND="''${LOCAL_LLM_BACKEND:-auto}"
      export LOCAL_LLM_PHONE_PORT="''${LOCAL_LLM_PHONE_PORT:-18923}"
      ${lib.optionalString isGalleria ''
        export LOCAL_LLM_GPU_LAYERS="''${LOCAL_LLM_GPU_LAYERS:-999}"
      ''}
      exec ${lib.getExe pkgs.local-llm} "$@"
    '';
  };
in
lib.mkIf osConfig.mitac.features.localLlm {
  home.packages = [
    llamaPkg
    localLlm
  ];

  xdg.dataFile."applications/local-llm.desktop".text = ''
    [Desktop Entry]
    Type=Application
    Name=Local LLM (Qwen3.5-4B)
    GenericName=llama.cpp WebUI
    Comment=Start Qwen3.5-4B via llama-server and open WebUI
    Exec=${lib.getExe localLlm} web
    Icon=utilities-terminal
    Terminal=false
    Categories=Development;Utility;
    StartupNotify=false
  '';
}
