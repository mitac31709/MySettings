# Shared OpenCode provider definitions consumed by both desktop Home Manager
# (`modules/home/agents/agent-skills.nix`) and headless server configs
# (`servers/modules/gmktek/opencode.nix`).
{
  "colab-inkling" = {
    npm = "@ai-sdk/openai-compatible";
    name = "Google Colab (Inkling 2 Mini)";
    options = {
      baseURL = "http://127.0.0.1:18924/v1";
      apiKey = "colab-local";
      timeout = 600000;
    };
    models = {
      "inkling-2-mini" = {
        name = "Inkling 2 Mini (Colab On-Demand)";
        tool_call = true;
        reasoning = true;
        limit = {
          context = 32768;
          output = 8192;
        };
      };
      "huihui-qwen3.8-27b-abliterated" = {
        name = "Huihui Qwen3.8 27B Abliterated (Colab On-Demand)";
        tool_call = true;
        reasoning = true;
        limit = {
          context = 32768;
          output = 8192;
        };
      };
      "loyal-puli-30b" = {
        name = "Loyal Puli 30B Ternary (Colab On-Demand)";
        tool_call = true;
        reasoning = true;
        limit = {
          context = 32768;
          output = 8192;
        };
      };
      "qwen4-35b-a3b" = {
        name = "Qwen4 35B-A3B (Colab On-Demand)";
        attachment = true;
        tool_call = true;
        reasoning = true;
        modalities = {
          input = [
            "text"
            "image"
          ];
          output = [ "text" ];
        };
        limit = {
          context = 131072;
          output = 16384;
        };
      };
    };
  };
}
