# Headless home server configuration for host `ubuntu` (GMKtec NucBox G3, Intel N100).
# Reproduces the Ubuntu 24.04 server without a desktop stack.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  winCredsPath =
    config.age.secrets."ubuntu-win-credentials".path or "/run/agenix/ubuntu-win-credentials";

  # Shared PATH for lecture-asr (via publish_hook) and lecture-publish.
  lecturePath = with pkgs; [
    bash
    coreutils
    util-linux # flock
    python3 # publish-excludes.py
    rsync
    git
    gh
    openssh
    gnused
    gnugrep
  ];

  # lecture-asr runtime from nixpkgs (replaces the Ubuntu uv venv whose python
  # symlinked to /usr/bin/python3.12). All of these come from cache.nixos.org;
  # ctranslate2 is built with Ruy, so compute_type=int8 works on CPU.
  lectureAsrPython = pkgs.python3.withPackages (
    ps: with ps; [
      faster-whisper # pulls ctranslate2, onnxruntime, huggingface-hub, tokenizers, av, numpy
      av
      pyyaml
    ]
  );

  # `lecture-asr run|transcribe F|classify F|refilter F|gemini F` for systemd and manual runs.
  lectureAsr = pkgs.writeShellScriptBin "lecture-asr" ''
    exec ${lectureAsrPython}/bin/python /home/mitac/lectures/bin/lecture_asr.py "$@"
  '';

  # Tilion Fortress: local stealth Chromium engine + `tilion` / `tilion-mcp` / `fortress-browser`.
  tilionFortress = pkgs.callPackage ../../pkgs/tilion-fortress { };
in
{
  imports = [
    ./base.nix
    ./network.nix
    ./containers.nix
    ./backup.nix
    ./release.nix
  ];

  services.fstrim.enable = true;
  services.thermald.enable = true;

  # Pin uid = 1000 to match live ubuntu and znc container user 1000:1000.
  users.users.mitac = {
    uid = 1000;
    extraGroups = [ "docker" ];
    openssh.authorizedKeys = {
      keyFiles = [ ../../secrets/id-wsl-builder.pub ];
      keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINA+Viz0A1SfEl0MwqyLjLicGL+8tTGntansBGu/K8RX grokbot-box"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGPC4hGzSF3S6BzLUPeHAO5TGPR3xRWefQpgpmrUYL9J"
        ''command="${lib.getExe pkgs.rrsync} -wo -no-del /home/mitac/lectures/inbox",restrict,from="100.71.240.112" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK2N8cVaSxLCHbwt1k0d7uCsSjGSp9vTUytf4B5z70Eo pi-lecture-upload''
      ];
    };
  };
  users.users.root.openssh.authorizedKeys.keyFiles = [ ../../secrets/id-wsl-builder.pub ];

  # Dynamic linker for prebuilt Python wheels (ctranslate2/onnxruntime/av/numpy) & Hermes.
  # nixpkgs defaults already include stdenv.cc.cc, zlib, openssl, curl, libxml2, xz, bzip2.
  programs.nix-ld = {
    enable = true;
    libraries = with pkgs; [
      libffi
      sqlite
      libxcrypt
      glib
      icu
    ];
  };

  # TODO: Encrypt ubuntu's /etc/win-credentials into servers/secrets/ubuntu-win-credentials.age.
  fileSystems."/mnt/windows-hdd" = {
    device = "//192.168.1.33/photos";
    fsType = "cifs";
    options = [
      "credentials=${winCredsPath}"
      "uid=mitac"
      "gid=users"
      "dir_mode=0775"
      "file_mode=0664"
      "iocharset=utf8"
      "nofail"
      "_netdev"
      "x-systemd.automount"
      "x-systemd.mount-timeout=15s"
      "x-systemd.idle-timeout=300s"
    ];
  };

  # Restored home-directory services (ConditionPathExists keeps first boot clean before restore).
  systemd.services = {
    # TODO: Hermes auth/API secrets live under ~/.hermes/ (.env, auth.json).
    hermes-gateway = {
      description = "Hermes Agent Gateway - Messaging Platform Integration";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig = {
        StartLimitIntervalSec = 0;
        ConditionPathExists = "/home/mitac/.hermes/hermes-agent/.hermes/bin/hermes";
      };
      serviceConfig = {
        User = "mitac";
        Group = "users";
        WorkingDirectory = "/home/mitac/.hermes";
        Environment = [
          "HOME=/home/mitac"
          "PATH=/home/mitac/.hermes/hermes-agent/node_modules/.bin:/home/mitac/.hermes/tools/node-26.12.1-linux-x64/bin:/home/mitac/.hermes/tools/npm-12.2.2-linux-x64/bin:/home/mitac/.local/bin:/run/current-system/sw/bin"
          "HERMES_HOME=/home/mitac/.hermes"
          "HERMES_SUPERVISED_CHILD=1"
        ];
        ExecStart = ''"/home/mitac/.hermes/hermes-agent/.hermes/bin/hermes" "gateway" "run"'';
        Restart = "always";
        RestartSec = 5;
        RestartForceExitStatus = 75;
        SuccessExitStatus = 75;
        RestartPreventExitStatus = 78;
        KillMode = "mixed";
        ExecReload = "${pkgs.coreutils}/bin/kill -USR1 $MAINPID";
        ExecStop = ''-"/home/mitac/.hermes/hermes-agent/.hermes/bin/hermes" "--run-module" "gateway.systemd_stop_mark"'';
        ExecStopPost = ''-"/home/mitac/.hermes/hermes-agent/.hermes/bin/hermes" "--run-module" "gateway.cgroup_cleanup"'';
        TimeoutStopSec = 70;
      };
    };

    # TODO: Discord bot token lives under ~/siesta-bot/.env (read by godotenv from WorkingDirectory).
    # The bot is a prebuilt Go binary (github.com/mitac31709/siesta-bot), not the old Python venv.
    # It is dynamically linked against /lib64/ld-linux-x86-64.so.2, so it runs via programs.nix-ld.
    siesta-bot = {
      description = "シエスタ公国 Discord Bot";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionFileIsExecutable = "/home/mitac/siesta-bot/siesta-bot";
      serviceConfig = {
        User = "mitac";
        Group = "users";
        WorkingDirectory = "/home/mitac/siesta-bot";
        Environment = [ "HOME=/home/mitac" ];
        ExecStart = "/home/mitac/siesta-bot/siesta-bot";
        Restart = "on-failure";
        RestartSec = 30;
      };
    };

    # TODO: Gemini API key lives under ~/.config/lecture-asr/gemini.env.
    lecture-asr = {
      description = "Ingest + transcribe lecture audio (~/lectures)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig = {
        StartLimitIntervalSec = 0;
        ConditionPathExists = "/home/mitac/lectures/bin/lecture_asr.py";
      };
      path = lecturePath;
      serviceConfig = {
        Type = "oneshot";
        User = "mitac";
        Group = "users";
        # Wait so sidecar + audio of one upload are processed together.
        ExecStartPre = "${pkgs.coreutils}/bin/sleep 30";
        ExecStart = "${lib.getExe lectureAsr} run";
        Nice = 15;
        CPUWeight = 20;
        IOSchedulingClass = "idle";
        TimeoutStartSec = "12h";
        Environment = [
          "HOME=/home/mitac"
          "HF_HUB_OFFLINE=0"
          "OMP_NUM_THREADS=4"
          "PATH=/home/mitac/.local/bin:/run/current-system/sw/bin"
        ];
      };
    };

    lecture-publish = {
      description = "Push lecture transcripts to Teiki-Test (retry)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      unitConfig.ConditionPathExists = "/home/mitac/lectures/bin/publish-transcripts.sh";
      path = lecturePath;
      serviceConfig = {
        Type = "oneshot";
        User = "mitac";
        Group = "users";
        Environment = [
          "HOME=/home/mitac"
          "PATH=/home/mitac/.local/bin:/run/current-system/sw/bin"
        ];
        # Invoked via pkgs.bash because live script uses #!/bin/bash.
        ExecStart = "${pkgs.bash}/bin/bash /home/mitac/lectures/bin/publish-transcripts.sh";
        Nice = 10;
      };
    };

    # Replaces user cron `17 4 1 * *` UTC (= 13:17 JST).
    znc-tailscale-cert = {
      description = "Renew Tailscale TLS certificate for ZNC";
      after = [
        "network-online.target"
        "tailscaled.service"
        "docker.service"
      ];
      wants = [ "network-online.target" ];
      unitConfig.ConditionPathExists = "/home/mitac/bin/renew-znc-tailscale-cert.sh";
      path = with pkgs; [
        bash
        coreutils
        diffutils # cmp
        util-linux # logger
        docker
        tailscale
      ];
      serviceConfig = {
        Type = "oneshot";
        User = "mitac";
        Group = "users";
        Environment = [ "HOME=/home/mitac" ];
        ExecStart = "${pkgs.bash}/bin/bash /home/mitac/bin/renew-znc-tailscale-cert.sh";
      };
    };

    # Guard OCI containers that bind host paths or Tailscale IPs.
    docker-znc = {
      after = [ "tailscaled.service" ];
      unitConfig.ConditionPathExists = "/home/mitac/znc";
    };
  };

  # lecture_asr.py execs ~/lectures/bin/publish-transcripts.sh directly (shebang #!/bin/bash);
  # NixOS only ships /bin/sh, so provide /bin/bash for restored home scripts.
  systemd.tmpfiles.rules = [ "L+ /bin/bash - - - - ${pkgs.bash}/bin/bash" ];

  systemd.paths.lecture-asr = {
    description = "Start transcription when lecture audio arrives in ~/lectures/inbox";
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "/home/mitac/lectures/inbox";
    pathConfig.PathChanged = "/home/mitac/lectures/inbox";
  };

  systemd.timers = {
    lecture-asr = {
      description = "Fallback: check for untranscribed lectures every 30 minutes";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitInactiveSec = "30min";
      };
    };

    lecture-publish = {
      description = "Hourly retry of lecture transcript push";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        RandomizedDelaySec = 300;
        Persistent = true;
      };
    };

    znc-tailscale-cert = {
      description = "Monthly ZNC Tailscale certificate renewal";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-01 13:17:00";
        Persistent = true;
      };
    };
  };

  environment.systemPackages = with pkgs; [
    jdk21_headless
    screen
    btop
    bat
    neovim
    aria2
    gh
    sqlite
    cifs-utils
    wakeonlan
    uv
    python3
    unzip
    lsof
    psmisc
    docker-compose
    rsync
    e2fsprogs # chattr/lsattr (nodatacow check for ~/immich-app/postgres on btrfs)
    chromium # Hermes browser_exec fallback
    tilionFortress # Hermes browser_exec stealth Chromium engine (`fortress-browser` / `tilion`)
    bitwarden-cli # Hermes browser_vault (Bitwarden EU)
    lectureAsr
  ];
}
