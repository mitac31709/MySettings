# Declarative self-hosted Honcho (Plastic Labs) memory server for `gmktek`.
#
# Runs pgvector (pg15) + Redis 8.2 + Honcho API + Honcho Deriver via Docker Compose
# on an isolated private bridge network; only the API is exposed on loopback
# (127.0.0.1:8010 -> container :8000, avoiding teiki-livenote on :8000 and
# archiveteam-warrior on :8001).
#
# Secrets (LLM_OPENAI_API_KEY / LLM_GEMINI_API_KEY) live in /home/mitac/honcho/.env (0600).
{
  pkgs,
  ...
}:

let
  openrouterBaseUrl = "https://openrouter.ai/api/v1";
  cheapModel = "meta/muse-ember-1.1";

  honchoEnv = [
    "DB_CONNECTION_URI=postgresql+psycopg://postgres:postgres@database:5432/postgres"
    "CACHE_URL=redis://redis:6379/0?suppress=true"
    "CACHE_ENABLED=true"
    "AUTH_USE_AUTH=false"
    "LOG_LEVEL=INFO"
    "EMBED_MESSAGES=true"
    "EMBEDDING_VECTOR_DIMENSIONS=1536"
    "EMBEDDING_MAX_TOKENS_PER_REQUEST=16000"
    "EMBEDDING_MODEL_CONFIG__TRANSPORT=openai"
    "EMBEDDING_MODEL_CONFIG__MODEL=qwen/qwen3-embedding-8b"
    "EMBEDDING_MODEL_CONFIG__MAX_BATCH_SIZE=16"
    "EMBEDDING_MODEL_CONFIG__OVERRIDES__BASE_URL=${openrouterBaseUrl}"
    "DERIVER_ENABLED=true"
    "DERIVER_WORKERS=6"
    "DERIVER_MODEL_CONFIG__TRANSPORT=openai"
    "DERIVER_MODEL_CONFIG__MODEL=${cheapModel}"
    "DERIVER_MODEL_CONFIG__THINKING_EFFORT=low"
    "DERIVER_MODEL_CONFIG__MAX_OUTPUT_TOKENS=8192"
    "DERIVER_MODEL_CONFIG__STRUCTURED_OUTPUT_MODE=json_object"
    "DERIVER_MODEL_CONFIG__OVERRIDES__BASE_URL=${openrouterBaseUrl}"
    "SUMMARY_ENABLED=true"
    "SUMMARY_MAX_TOKENS_SHORT=4096"
    "SUMMARY_MODEL_CONFIG__TRANSPORT=openai"
    "SUMMARY_MODEL_CONFIG__MODEL=${cheapModel}"
    "SUMMARY_MODEL_CONFIG__THINKING_EFFORT=low"
    "SUMMARY_MODEL_CONFIG__MAX_OUTPUT_TOKENS=8192"
    "SUMMARY_MODEL_CONFIG__OVERRIDES__BASE_URL=${openrouterBaseUrl}"
    "DREAM_ENABLED=true"
    "DREAM_DEDUCTION_MODEL_CONFIG__TRANSPORT=openai"
    "DREAM_DEDUCTION_MODEL_CONFIG__MODEL=${cheapModel}"
    "DREAM_DEDUCTION_MODEL_CONFIG__THINKING_EFFORT=low"
    "DREAM_DEDUCTION_MODEL_CONFIG__MAX_OUTPUT_TOKENS=8192"
    "DREAM_DEDUCTION_MODEL_CONFIG__OVERRIDES__BASE_URL=${openrouterBaseUrl}"
    "DREAM_INDUCTION_MODEL_CONFIG__TRANSPORT=openai"
    "DREAM_INDUCTION_MODEL_CONFIG__MODEL=${cheapModel}"
    "DREAM_INDUCTION_MODEL_CONFIG__THINKING_EFFORT=low"
    "DREAM_INDUCTION_MODEL_CONFIG__MAX_OUTPUT_TOKENS=8192"
    "DREAM_INDUCTION_MODEL_CONFIG__OVERRIDES__BASE_URL=${openrouterBaseUrl}"
    "DIALECTIC_LEVELS__minimal__MODEL_CONFIG__TRANSPORT=openai"
    "DIALECTIC_LEVELS__minimal__MODEL_CONFIG__MODEL=${cheapModel}"
    "DIALECTIC_LEVELS__minimal__MODEL_CONFIG__OVERRIDES__BASE_URL=${openrouterBaseUrl}"
    "DIALECTIC_LEVELS__low__MODEL_CONFIG__TRANSPORT=openai"
    "DIALECTIC_LEVELS__low__MODEL_CONFIG__MODEL=${cheapModel}"
    "DIALECTIC_LEVELS__low__MODEL_CONFIG__OVERRIDES__BASE_URL=${openrouterBaseUrl}"
    "DIALECTIC_LEVELS__medium__MODEL_CONFIG__TRANSPORT=openai"
    "DIALECTIC_LEVELS__medium__MODEL_CONFIG__MODEL=${cheapModel}"
    "DIALECTIC_LEVELS__medium__MODEL_CONFIG__OVERRIDES__BASE_URL=${openrouterBaseUrl}"
    "DIALECTIC_LEVELS__high__MODEL_CONFIG__TRANSPORT=openai"
    "DIALECTIC_LEVELS__high__MODEL_CONFIG__MODEL=${cheapModel}"
    "DIALECTIC_LEVELS__high__MODEL_CONFIG__OVERRIDES__BASE_URL=${openrouterBaseUrl}"
    "DIALECTIC_LEVELS__max__MODEL_CONFIG__TRANSPORT=openai"
    "DIALECTIC_LEVELS__max__MODEL_CONFIG__MODEL=${cheapModel}"
    "DIALECTIC_LEVELS__max__MODEL_CONFIG__OVERRIDES__BASE_URL=${openrouterBaseUrl}"
  ];

  composeSpec = {
    services = {
      database = {
        image = "pgvector/pgvector:pg15";
        restart = "unless-stopped";
        command = [
          "postgres"
          "-c"
          "max_connections=200"
        ];
        environment = [
          "POSTGRES_DB=postgres"
          "POSTGRES_USER=postgres"
          "POSTGRES_PASSWORD=postgres"
          "POSTGRES_HOST_AUTH_METHOD=trust"
          "PGDATA=/var/lib/postgresql/data/pgdata"
        ];
        volumes = [
          "/etc/honcho/init.sql:/docker-entrypoint-initdb.d/init.sql:ro"
          "honcho-pgdata:/var/lib/postgresql/data"
        ];
        healthcheck = {
          test = [
            "CMD-SHELL"
            "pg_isready -U postgres -d postgres"
          ];
          interval = "5s";
          timeout = "5s";
          retries = 10;
        };
      };

      redis = {
        image = "redis:8.2";
        restart = "unless-stopped";
        volumes = [ "honcho-redis:/data" ];
        healthcheck = {
          test = [
            "CMD-SHELL"
            "redis-cli ping"
          ];
          interval = "5s";
          timeout = "5s";
          retries = 10;
        };
      };

      api = {
        image = "ghcr.io/plastic-labs/honcho:latest";
        restart = "unless-stopped";
        entrypoint = [
          "sh"
          "docker/entrypoint.sh"
        ];
        depends_on = {
          database.condition = "service_healthy";
          redis.condition = "service_healthy";
        };
        ports = [ "127.0.0.1:8010:8000" ];
        environment = honchoEnv;
        env_file = [ "/home/mitac/honcho/.env" ];
        healthcheck = {
          test = [
            "CMD"
            "/app/.venv/bin/python"
            "-c"
            "import urllib.request; urllib.request.urlopen('http://localhost:8000/health', timeout=2).read()"
          ];
          interval = "5s";
          timeout = "5s";
          retries = 10;
          start_period = "15s";
        };
      };

      deriver = {
        image = "ghcr.io/plastic-labs/honcho:latest";
        restart = "unless-stopped";
        entrypoint = [
          "/app/.venv/bin/python"
          "-m"
          "src.deriver"
        ];
        depends_on = {
          api.condition = "service_healthy";
          database.condition = "service_healthy";
          redis.condition = "service_healthy";
        };
        environment = honchoEnv;
        env_file = [ "/home/mitac/honcho/.env" ];
      };

      mcp = {
        build = {
          context = "https://github.com/plastic-labs/honcho.git#main:mcp";
          dockerfile = "Dockerfile";
        };
        restart = "unless-stopped";
        depends_on = {
          api.condition = "service_healthy";
        };
        ports = [ "127.0.0.1:8011:3000" ];
        environment = [
          "HONCHO_API_URL=http://api:8000"
          "HONCHO_BASE_URL=http://api:8000"
          "HONCHO_WORKSPACE=openclaw"
        ];
        env_file = [ "/home/mitac/honcho/.env" ];
        healthcheck = {
          test = [
            "CMD"
            "bun"
            "-e"
            "fetch('http://127.0.0.1:3000/health').then((r)=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"
          ];
          interval = "5s";
          timeout = "5s";
          retries = 10;
          start_period = "10s";
        };
      };
    };

    volumes = {
      honcho-pgdata = { };
      honcho-redis = { };
    };
  };

  honchoLens = pkgs.python3Packages.buildPythonApplication {
    pname = "honcho-lens";
    version = "0.2.0-unstable-2026-09-12";
    pyproject = true;

    src = pkgs.fetchFromGitHub {
      owner = "gweber";
      repo = "honcho-lens";
      rev = "1eb3ec8465130af0be5848fe07900083b16aafc5";
      hash = "sha256-5Ccc8M2SD2TMz5syzSQRCotysYfSF0U+/e/cBjm+KWc=";
    };

    build-system = with pkgs.python3Packages; [ hatchling ];
    dependencies = with pkgs.python3Packages; [
      fastapi
      uvicorn
      httpx
    ];

    doCheck = false;
  };
in
{
  environment.etc."honcho/init.sql".text = ''
    CREATE EXTENSION IF NOT EXISTS vector;
    CREATE EXTENSION IF NOT EXISTS pg_trgm;
    CREATE EXTENSION IF NOT EXISTS btree_gin;
  '';

  environment.etc."honcho/docker-compose.yml".text = builtins.toJSON composeSpec;

  systemd.services.honcho = {
    description = "Honcho self-hosted AI memory server (Docker Compose)";
    after = [
      "docker.service"
      "network-online.target"
    ];
    requires = [ "docker.service" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "/home/mitac/honcho/.env";
    path = [
      pkgs.docker
      pkgs.docker-compose
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.docker}/bin/docker compose --project-name honcho -f /etc/honcho/docker-compose.yml up -d --build --remove-orphans";
      ExecStop = "${pkgs.docker}/bin/docker compose --project-name honcho -f /etc/honcho/docker-compose.yml down";
      TimeoutStartSec = "10min";
    };
  };

  systemd.services.honcho-lens = {
    description = "Honcho Lens web UI for inspecting and curating Honcho memory";
    after = [
      "network-online.target"
      "honcho.service"
    ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "simple";
      User = "mitac";
      Group = "users";
      WorkingDirectory = "/home/mitac/honcho";
      Environment = [
        "HONCHO_URL=http://127.0.0.1:8010"
        "HONCHO_WORKSPACE=openclaw"
        "LENS_HOST=127.0.0.1"
        "LENS_PORT=8600"
        "LENS_MEMORY_FILES=/home/mitac/.hermes/memories/MEMORY.md:/home/mitac/.hermes/memories/USER.md:/home/mitac/.openclaw/workspace-main/SOUL.md:/home/mitac/.openclaw/workspace-main/USER.md"
      ];
      ExecStart = "${honchoLens}/bin/honcho-lens";
      Restart = "always";
      RestartSec = 5;
    };
  };
}
