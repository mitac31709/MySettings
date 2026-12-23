# On-demand llama.cpp local LLM backend and CLI (`local-llm`, Qwen3.5-4B Q4_K_M).
{
  lib,
  pkgs,
  osConfig,
  ...
}:

let
  localLlm = pkgs.writeShellApplication {
    name = "local-llm";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.llama-cpp
      pkgs.xdg-utils
    ];
    text = ''
      export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      export LOCAL_LLM_LLAMA_SERVER=${lib.getExe' pkgs.llama-cpp "llama-server"}
      export LOCAL_LLM_LLAMA_CLI=${lib.getExe' pkgs.llama-cpp "llama-cli"}
      export LOCAL_LLM_PULI_BIN=${lib.getExe pkgs.puli-vulkan}
      export LOCAL_LLM_BACKEND="''${LOCAL_LLM_BACKEND:-auto}"
      export LOCAL_LLM_PHONE_PORT="''${LOCAL_LLM_PHONE_PORT:-18923}"
      exec ${lib.getExe pkgs.local-llm} "$@"
    '';
  };
  puliLocal = pkgs.writeShellApplication {
    name = "puli-local";
    text = ''
      export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      exec ${lib.getExe pkgs.puli-vulkan} "$@"
    '';
  };
in
lib.mkIf osConfig.mitac.features.localLlm {
  home.packages = [
    pkgs.llama-cpp
    localLlm
    puliLocal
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
