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
  zstdvpnEnvPath = config.age.secrets."ubuntu-zstdvpn-env".path or "/run/agenix/ubuntu-zstdvpn-env";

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
in
{
  services.fstrim.enable = true;
  services.thermald.enable = true;

  # DHCP on enp3s0 (MAC e0:51:d8:1e:90:95 -> router reservation 192.168.1.50).
  # ClientIdentifier = "mac" avoids RFC 4361 DUID mismatch with the router reservation.
  networking.useDHCP = false;
  networking.useNetworkd = true;
  systemd.network.wait-online.anyInterface = true;
  systemd.network.networks."10-enp3s0" = {
    matchConfig.MACAddress = "e0:51:d8:1e:90:95";
    networkConfig = {
      DHCP = "yes";
      IPv6AcceptRA = true;
    };
    dhcpV4Config.ClientIdentifier = "mac";
  };

  # Matches Ubuntu today (ufw ENABLED=no); router forwards TCP 22/443/25565, UDP 500/4500/1194.
  networking.firewall.enable = false;

  # Matches live /etc/ssh/sshd_config: key-only globally, password allowed only from
  # LAN/loopback or Tailscale peers arriving on this host's Tailscale LocalAddress.
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
      PubkeyAuthentication = true;
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      AuthenticationMethods = "publickey";
    };
    extraConfig = ''
      Match Address 192.168.1.0/24,127.0.0.1/32,::1/128
        PasswordAuthentication yes
        AuthenticationMethods publickey password

      Match LocalAddress 100.124.196.22,fd7a:115c:a1e0::f101:c484 Address 100.64.0.0/10,fd7a:115c:a1e0::/48
        PasswordAuthentication yes
        AuthenticationMethods publickey password
    '';
  };

  # Pin uid = 1000 to match live ubuntu and znc container user 1000:1000.
  users.users.mitac = {
    uid = 1000;
    extraGroups = [ "docker" ];
    openssh.authorizedKeys = {
      keyFiles = [ ../secrets/id-wsl-builder.pub ];
      keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINA+Viz0A1SfEl0MwqyLjLicGL+8tTGntansBGu/K8RX grokbot-box"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGPC4hGzSF3S6BzLUPeHAO5TGPR3xRWefQpgpmrUYL9J"
        ''command="${lib.getExe pkgs.rrsync} -wo -no-del /home/mitac/lectures/inbox",restrict,from="100.71.240.112" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK2N8cVaSxLCHbwt1k0d7uCsSjGSp9vTUytf4B5z70Eo pi-lecture-upload''
      ];
    };
  };
  users.users.root.openssh.authorizedKeys.keyFiles = [ ../secrets/id-wsl-builder.pub ];

  # Tailscale exit node + home LAN subnet router (/var/lib/tailscale restored).
  services.tailscale = {
    useRoutingFeatures = "server";
    extraSetFlags = [
      "--operator=mitac"
      "--advertise-exit-node"
      "--advertise-routes=192.168.1.0/24"
    ];
  };

  # SoftEther VPN Server (nixpkgs 4.44-9807-rtm; config in /var/lib/softether/vpnserver/).
  services.softether = {
    enable = true;
    vpnserver.enable = true;
  };

  # Docker + standalone `docker run` containers (compose stacks ~/ntopng and
  # ~/FindSenryu4Discord stay on `docker compose`; stopped apps stay backup-only).
  virtualisation.docker.enable = true;
  virtualisation.oci-containers = {
    backend = "docker";
    containers = {
      znc = {
        image = "znc:latest";
        user = "1000:1000";
        ports = [ "100.124.196.22:6697:6697/tcp" ];
        volumes = [ "/home/mitac/znc:/znc-data" ];
      };

      ts-ubuntu-at-exit = {
        image = "tailscale/tailscale:latest";
        capabilities = {
          NET_ADMIN = true;
          NET_RAW = true;
        };
        devices = [ "/dev/net/tun:/dev/net/tun" ];
        entrypoint = "/entrypoint.sh";
        volumes = [
          "/home/mitac/ts-ubuntu-at-exit/entrypoint.sh:/entrypoint.sh:ro"
          "ts-ubuntu-at-exit-state:/var/lib/tailscale"
        ];
      };

      uploaderjp-grab = {
        image = "atdr.meo.ws/archiveteam/uploaderjp-grab:latest";
        cmd = [
          "--concurrent"
          "5"
          "mitac"
        ];
        labels."com.centurylinklabs.watchtower.enable" = "true";
      };

      uploaderjp-grab-pi = {
        image = "atdr.meo.ws/archiveteam/uploaderjp-grab:latest";
        cmd = [
          "--concurrent"
          "5"
          "mitac"
        ];
        labels."com.centurylinklabs.watchtower.enable" = "true";
        extraOptions = [ "--network=container:ts-ubuntu-at-exit" ];
        dependsOn = [ "ts-ubuntu-at-exit" ];
      };

      watchtower = {
        image = "nickfedor/watchtower";
        cmd = [
          "--label-enable"
          "--cleanup"
          "--interval"
          "3600"
          "--include-restarting"
        ];
        volumes = [ "/var/run/docker.sock:/var/run/docker.sock" ];
        labels."com.centurylinklabs.watchtower.enable" = "true";
      };

      # TODO: Encrypt SLOWLINK_PSK=... (from ~/slowflow-vpn/psk) into
      # servers/secrets/ubuntu-zstdvpn-env.age.
      zstdvpn-server = {
        image = "alpine:3.20";
        privileged = true;
        capabilities.NET_ADMIN = true;
        devices = [ "/dev/net/tun:/dev/net/tun" ];
        extraOptions = [ "--network=host" ];
        volumes = [
          "/home/mitac/slowflow-vpn/bin/zstdvpn-server:/usr/local/bin/zstdvpn-server:ro"
          "/home/mitac/slowflow-vpn/scripts/nat-up.sh:/nat-up.sh:ro"
        ];
        environmentFiles = [ zstdvpnEnvPath ];
        cmd = [
          "sh"
          "-c"
          ''
            apk add --no-cache iptables iproute2 >/dev/null && \
              /usr/local/bin/zstdvpn-server -listen 0.0.0.0:44123 -psk "$SLOWLINK_PSK" -tls-auto > /tmp/server.log 2>&1 & \
              sleep 1; sh /nat-up.sh sl0 enp3s0; \
              tail -f /tmp/server.log
          ''
        ];
      };
    };
  };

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
      "x-systemd.device-timeout=15s"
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

    # TODO: Discord bot token lives under ~/siesta-bot/.env.
    siesta-bot = {
      description = "シエスタ公国 Discord Bot";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.ConditionPathExists = "/home/mitac/siesta-bot/.venv/bin/python";
      serviceConfig = {
        User = "mitac";
        Group = "users";
        WorkingDirectory = "/home/mitac/siesta-bot";
        Environment = [
          "HOME=/home/mitac"
          "PYTHONUNBUFFERED=1"
          "PATH=/home/mitac/siesta-bot/.venv/bin:/run/current-system/sw/bin"
        ];
        ExecStart = "/home/mitac/siesta-bot/.venv/bin/python bot.py";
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
        ConditionPathExists = "/home/mitac/.local/share/lecture-asr/venv/bin/python";
      };
      path = lecturePath;
      serviceConfig = {
        Type = "oneshot";
        User = "mitac";
        Group = "users";
        # Wait so sidecar + audio of one upload are processed together.
        ExecStartPre = "${pkgs.coreutils}/bin/sleep 30";
        ExecStart = "/home/mitac/.local/share/lecture-asr/venv/bin/python /home/mitac/lectures/bin/lecture_asr.py run";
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

    # Guard OCI containers that bind host paths, Tailscale IPs, or secret env files.
    docker-znc = {
      after = [ "tailscaled.service" ];
      unitConfig.ConditionPathExists = "/home/mitac/znc";
    };
    docker-ts-ubuntu-at-exit.unitConfig.ConditionPathExists = "/home/mitac/ts-ubuntu-at-exit/entrypoint.sh";
    docker-zstdvpn-server.unitConfig.ConditionPathExists = [
      "/home/mitac/slowflow-vpn/bin/zstdvpn-server"
      zstdvpnEnvPath
    ];
  };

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
  ];
}
