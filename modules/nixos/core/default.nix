{
  config,
  pkgs,
  lib,
  flakeTarget ? "chromebook",
  ...
}:
let
  machine = import ../../../lib/machine.nix;
  theme = import ../../../lib/theme.nix;
  p = theme.palette;
  inherit (machine) hiraginoDir;
  # Pure eval cannot read an absolute path outside the flake: pathExists is
  # false, so `nix flake check` and machines without the fonts still evaluate.
  # rebuild adds --impure when the directory exists. pathExists is then real,
  # and builtins.path copies the OTFs into the store.
  hiraginoEnabled = builtins.pathExists hiraginoDir;
  hasBtrfs = lib.any (fs: (fs.fsType or null) == "btrfs") (lib.attrValues config.fileSystems);

  # Dark candidate panel matching Nocturne Slate theme and Meltype vertical UI.
  meltypeFcitx5Theme = pkgs.runCommand "meltype-fcitx5-theme" { } ''
        dir="$out/share/fcitx5/themes/meltype-dark"
        mkdir -p "$dir"
        for svg in arrow.svg next.svg prev.svg radio.svg; do
          cp -L "${pkgs.fcitx5}/share/fcitx5/themes/default-dark/$svg" "$dir/$svg"
        done
        cat > "$dir/theme.conf" << 'EOF'
    [Metadata]
    Name=Meltype Nocturne
    Version=2
    Author=MySettings
    Description=Nocturne Slate dark vertical candidate & meaning pane theme for Meltype
    ScaleWithDPI=True

    [InputPanel]
    NormalColor=${p.fg}
    HighlightCandidateColor=${p.fg}
    HighlightColor=${p.fg}
    HighlightBackgroundColor=${p.accentSoft}
    CandidateLabelColor=${p.fgMuted}
    HighlightCandidateLabelColor=${p.accent}
    LabelTextSizeFactor=85
    CandidateCommentColor=${p.accentAlt}
    HighlightCandidateCommentColor=${p.accent}
    CommentTextSizeFactor=80
    FullWidthHighlight=True
    PageButtonAlignment=Bottom

    [InputPanel/TextMargin]
    Left=10
    Right=10
    Top=6
    Bottom=6

    [InputPanel/ContentMargin]
    Left=6
    Right=6
    Top=6
    Bottom=6

    [InputPanel/Background]
    Color=${p.surface}
    BorderColor=${p.border}
    BorderWidth=1

    [InputPanel/Background/Margin]
    Left=2
    Right=2
    Top=2
    Bottom=2

    [InputPanel/Highlight]
    Color=${p.accentSoft}

    [InputPanel/Highlight/Margin]
    Left=6
    Right=6
    Top=4
    Bottom=4

    [InputPanel/PrevPage]
    Image=prev.svg

    [InputPanel/PrevPage/ClickMargin]
    Left=5
    Right=5
    Top=5
    Bottom=5

    [InputPanel/NextPage]
    Image=next.svg

    [InputPanel/NextPage/ClickMargin]
    Left=5
    Right=5
    Top=5
    Bottom=5

    [Menu]
    NormalColor=${p.fg}
    HighlightCandidateColor=${p.accent}
    Spacing=2

    [Menu/Background]
    Color=${p.surface}
    BorderColor=${p.border}
    BorderWidth=1

    [Menu/Background/Margin]
    Left=2
    Right=2
    Top=2
    Bottom=2

    [Menu/ContentMargin]
    Left=4
    Right=4
    Top=4
    Bottom=4

    [Menu/CheckBox]
    Image=radio.svg

    [Menu/SubMenu]
    Image=arrow.svg

    [Menu/Highlight]
    Color=${p.accentSoft}

    [Menu/Highlight/Margin]
    Left=6
    Right=6
    Top=5
    Bottom=5

    [Menu/Separator]
    Color=${p.border}

    [Menu/TextMargin]
    Left=6
    Right=6
    Top=5
    Bottom=5
    EOF
  '';
in
{
  imports = [
    ./features.nix
    ./secrets.nix
  ];

  boot.loader.limine = {
    enable = true;
    efiSupport = true;
    # Install to /EFI/BOOT/BOOTX64.EFI and avoid touching UEFI NVRAM so
    # firmware boot order (e.g. USB Drive -> NixOS) is preserved on rebuilds.
    efiInstallAsRemovable = true;
    # Keep the latest 20 generations in the boot menu (and cap ESP usage).
    # Limine renders its own framebuffer menu instead of relying on UEFI
    # SimpleTextOutput/SimpleTextInputEx, avoiding the multi-second arrow-key
    # stalls seen with systemd-boot on Phoenix UEFI (VAIO).
    maxGenerations = 20;
  };
  boot.loader.efi.canTouchEfiVariables = false;

  # Enable monthly scrub automatically once a host's hardware-configuration uses btrfs.
  services.btrfs.autoScrub = lib.mkIf hasBtrfs {
    enable = true;
    interval = "monthly";
  };

  # Live systemd job tree on the boot console (flake input `bootvine`).
  # This nixpkgs pin is NixOS 26.11, where the initrd is systemd-only, so the
  # module covers the initrd without boot.initrd.systemd.enable (removed).
  services.bootvine.enable = true;

  # Distinct per-host hostname (chromebook / vaio) avoids Avahi/mDNS, Tailscale,
  # and Chromium SingletonLock collisions across machines.
  networking.hostName = lib.mkDefault flakeTarget;
  # Use NetworkManager's default wpa_supplicant backend: wifi.backend = "iwd"
  # caused NM/iwd activation races, duplicate runtime profiles, and stuck
  # autoconnect_quick states during 802.1X (eduroam) roaming.
  networking.networkmanager.enable = true;
  # Avoid blocking graphical.target for ~6s waiting for network-online at boot.
  systemd.services.NetworkManager-wait-online.enable = false;
  # Use systemd-resolved so NetworkManager, Tailscale, and Cloudflare WARP
  # coordinate per-interface DNS instead of fighting over /etc/resolv.conf.
  # NixOS's default nsswitch order (`resolve [!UNAVAIL=return]` before `dns`)
  # routes Tailscale MagicDNS (`tailscale0`: short hostnames, `*.ts.net`, CGNAT
  # PTR — including Funnel-enabled hosts) to 100.100.100.100 while
  # `tailscale-warp-coexist.service` registers `CloudflareWARP` (`127.0.2.2` /
  # `127.0.2.3`, `~.`) in systemd-resolved whenever WARP connects.
  services.resolved.enable = true;

  # Avoid leaving networking down if activation stops NM then fails mid-switch
  # (seen with switch-to-configuration exit 101).
  systemd.services.NetworkManager = {
    wantedBy = [ "multi-user.target" ];
    stopIfChanged = false;
  };

  # Prefer reclaiming user/session memory under pressure before the whole machine
  # thrashing (8 GiB Chromebook + browsers).
  systemd.oomd = {
    enable = true;
    enableRootSlice = true;
    enableSystemSlice = true;
    enableUserSlices = true;
  };

  # Cap journald disk use so logs cannot grow without bound.
  services.journald.settings.Journal = {
    SystemMaxUse = "1G";
    RuntimeMaxUse = "100M";
  };

  # Cap coredump storage (systemd's default allows up to 10% of the filesystem).
  systemd.coredump.settings.Coredump = {
    MaxUse = "256M";
    KeepFree = "2G";
  };

  # Clear /tmp on reboot (it lives on the root filesystem, not tmpfs).
  boot.tmp.cleanOnBoot = true;

  time.timeZone = "Asia/Tokyo";
  # Chromebook RTC can wake in the past (seen as 2024-01-24) until NTP lands;
  # TLS then fails with "certificate is not yet valid". Keep timesyncd on.
  services.timesyncd.enable = true;

  # Enable the setuid `pkexec` wrapper (`/run/wrappers/bin/pkexec`) so GUI/TUI
  # tools that elevate via polkit (e.g. QDiskInfo, disktui) can authenticate.
  security.polkit.enablePkexecWrapper = true;

  # Allow wheel users to trigger an immediate NTP resync (via `ntp-sync` /
  # cheatsheet) without granting broader unit control.
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (action.id == "org.freedesktop.systemd1.manage-units" &&
          action.lookup("unit") == "systemd-timesyncd.service" &&
          action.lookup("verb") == "restart" &&
          subject.isInGroup("wheel")) {
        return polkit.Result.YES;
      }
    });
  '';

  i18n.defaultLocale = "ja_JP.UTF-8";
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "ja_JP.UTF-8";
    LC_IDENTIFICATION = "ja_JP.UTF-8";
    LC_MEASUREMENT = "ja_JP.UTF-8";
    LC_MONETARY = "ja_JP.UTF-8";
    LC_NAME = "ja_JP.UTF-8";
    LC_NUMERIC = "ja_JP.UTF-8";
    LC_PAPER = "ja_JP.UTF-8";
    LC_TELEPHONE = "ja_JP.UTF-8";
    LC_TIME = "ja_JP.UTF-8";
  };

  # Fcitx5 + Meltype only — Hyprland Wayland
  i18n.inputMethod = {
    enable = true;
    type = "fcitx5";
    fcitx5.waylandFrontend = true;
    fcitx5.addons = with pkgs; [
      meltype
      meltypeFcitx5Theme
      fcitx5-gtk
      kdePackages.fcitx5-qt
      kdePackages.fcitx5-configtool
    ];
    fcitx5.settings.addons = {
      classicui.globalSection = {
        "Vertical Candidate List" = true;
        Font = "Sans 11";
        Theme = "meltype-dark";
        DarkTheme = "meltype-dark";
        UseDarkTheme = true;
      };
      # Keep zwp_virtual_keyboard_v1 alive across deactivate/activate instead of
      # destroying it on every focus switch (avoids transient NULL virtual keyboard state).
      waylandim.globalSection = {
        PersistentVirtualKeyboard = true;
      };
    };
    fcitx5.settings.inputMethod = {
      GroupOrder."0" = "Default";
      "Groups/0" = {
        Name = "Default";
        "Default Layout" = "jp";
        DefaultIM = "meltype";
      };
      # Items/0 = inactive (IME OFF: keyboard-jp), Items/1 = active (IME ON: Meltype).
      # ActiveByDefault = true starts with Meltype ON; Super+Space toggles ON ⇔ OFF.
      "Groups/0/Items/0".Name = "keyboard-jp";
      "Groups/0/Items/1".Name = "meltype";
    };
    # Avoid Super+Shift / lone-Shift hotkeys that steal compositor chords
    # (Win+Shift+q, etc.) on the same seat as Hyprland.
    fcitx5.settings.globalOptions = {
      # Electron + text-input-v3: per-IC active/inactive desyncs; share globally
      # so ChatGPT can leave "English" and return to Meltype.
      Behavior.ShareInputState = "All";
      Behavior.ActiveByDefault = true;
      # Super+Space (and Ctrl+Super+Space) = Fcitx Trigger (IME ON: Meltype ⇔
      # OFF: keyboard-jp). Do NOT bind Zenkaku_Hankaku here — that key belongs
      # to Meltype's internal 英数⇔日本語 toggle.
      "Hotkey/TriggerKeys"."0" = "Super+space";
      "Hotkey/TriggerKeys"."1" = "Control+Super+space";
      "Hotkey/AltTriggerKeys" = { };
      "Hotkey/EnumerateForwardKeys" = { };
      "Hotkey/EnumerateBackwardKeys" = { };
      "Hotkey/EnumerateGroupForwardKeys"."0" = "Control+Shift+space";
      "Hotkey/EnumerateGroupBackwardKeys" = { };
    };
  };

  # Electron (Cursor, etc.): nixpkgs wrappers only pass --enable-wayland-ime
  # when this is set. Without it Cursor still picks Wayland but does not wire
  # text-input to fcitx5, so Meltype cannot compose. Restart Cursor fully
  # after changing this (single-instance ignores flags on --new-window).
  environment.sessionVariables.NIXOS_OZONE_WL = lib.mkDefault "1";

  fonts.packages =
    with pkgs;
    [
      nerd-fonts.jetbrains-mono
      noto-fonts-color-emoji
      # Typst / docs often request "Noto Sans CJK JP" by name.
      # Also the sans / mono fallback when Hiragino is not installed.
      noto-fonts-cjk-sans
      # Serif fallback (Hiragino Mincho ProN) when the local OTFs are absent.
      noto-fonts-cjk-serif
      # Cursor's bespoke geometric sans-serif typeface ("Cursor Gothic").
      cursor-gothic
      # Adwaita Sans / Mono (used by Colorshell & Colorshell's Hyprlock config).
      adwaita-fonts
    ]
    ++ lib.optionals hiraginoEnabled [
      (pkgs.callPackage ../../../pkgs/hiragino {
        src = builtins.path {
          path = hiraginoDir;
          name = "hiragino-otf";
          filter = path: type: type == "directory" || lib.hasSuffix ".otf" (lib.toLower path);
        };
      })
    ];
  # First family wins when it is installed. Missing families are skipped,
  # so Noto CJK is the default whenever Hiragino is not in fonts.packages.
  fonts.fontconfig.defaultFonts = {
    sansSerif = [
      "Hiragino Kaku Gothic ProN"
      "Noto Sans CJK JP"
    ];
    serif = [
      "Hiragino Mincho ProN"
      "Noto Serif CJK JP"
    ];
    monospace = [
      "JetBrainsMono Nerd Font"
      "Hiragino Kaku Gothic ProN"
      "Noto Sans CJK JP"
    ];
    emoji = [ "Noto Color Emoji" ];
  };

  # Userspace KMS/DRM console for TTY2-TTY6 with Japanese font rendering
  # (TTY1 stays owned by greetd while services.displayManager.enable is true).
  services.kmscon = {
    enable = true;
    useXkbConfig = true;
    config = {
      font-engine = "pango";
      font-name = theme.font.mono;
      font-size = 16;
      hwaccel = true;
    };
  };

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # Trigger automatic GC during builds if free space drops below 2 GiB,
    # freeing up to 8 GiB so rebuilds don't fail mid-way on smaller SSDs.
    min-free = 2 * 1024 * 1024 * 1024;
    max-free = 8 * 1024 * 1024 * 1024;
  };

  # Automatically prune generations older than 7 days and collect unreferenced
  # store paths weekly (active/booted generations are always kept).
  nix.gc = {
    automatic = true;
    dates = "weekly";
    persistent = true;
    options = "--delete-older-than 7d";
  };

  # Deduplicate identical files in /nix/store via hard links on a weekly schedule
  # (avoids slowing down every build like auto-optimise-store = true).
  nix.optimise = {
    automatic = true;
    dates = [ "weekly" ];
  };

  # nh: rebuild / `nh os switch` show a build tree and ETA (rom in nh 4.5).
  # Leave programs.nh.clean off; nix.gc.automatic already prunes weekly.
  programs.nh = {
    enable = true;
    flake = machine.repoPath;
  };

  # Daily background upgrade on AC power: run `flake-update` as `mitac`,
  # commit clean updates locally (no push), then `nixos-rebuild boot` so the
  # new generation activates on the next reboot with an exact commit revision.
  # If the build fails, roll back the auto-commit so the tree stays clean.
  systemd.services.my-settings-auto-upgrade = lib.mkIf config.mitac.features.autoUpgrade {
    description = "Daily flake-update + nixos-rebuild boot for MySettings";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.ConditionACPower = true;
    path = with pkgs; [
      config.system.build.nixos-rebuild
      coreutils
      git
      nix
      util-linux
    ];
    serviceConfig = {
      Type = "oneshot";
      Nice = 19;
      IOSchedulingClass = "idle";
      ExecStart = pkgs.writeShellScript "my-settings-auto-upgrade" ''
        set -euo pipefail
        repo=${lib.escapeShellArg machine.repoPath}
        host=${lib.escapeShellArg flakeTarget}
        flake_update=${lib.escapeShellArg (lib.getExe config.home-manager.users.mitac.mitac.scripts.flakeUpdate)}
        hiragino_dir=${lib.escapeShellArg machine.hiraginoDir}
        lolifox_archive=${lib.escapeShellArg machine.lolifoxArchive}

        if [ ! -d "$repo/.git" ]; then
          echo "auto-upgrade: repo not found at $repo; skipping"
          exit 0
        fi

        as_mitac() {
          runuser -u mitac -- env HOME=/home/mitac USER=mitac "$@"
        }

        branch="$(as_mitac git -C "$repo" branch --show-current)"
        if [ "$branch" != "main" ]; then
          echo "auto-upgrade: checkout is on '$branch' (expected main); skipping"
          exit 0
        fi

        if ! as_mitac git -C "$repo" diff --quiet || ! as_mitac git -C "$repo" diff --cached --quiet; then
          echo "auto-upgrade: working tree has uncommitted changes; skipping"
          exit 0
        fi

        # Run flake-update non-interactively as mitac (preserves ownership and GH token access).
        if ! as_mitac "$flake_update" < /dev/null; then
          echo "auto-upgrade: flake-update failed; restoring partial edits" >&2
          as_mitac git -C "$repo" checkout -- flake.nix flake.lock pkgs/ || true
          exit 1
        fi

        created_commit=0
        if ! as_mitac git -C "$repo" diff --quiet -- flake.nix flake.lock pkgs/; then
          as_mitac git -C "$repo" add -- flake.nix flake.lock pkgs/
          as_mitac git -C "$repo" commit -m "chore(flake): auto-update"
          created_commit=1
        fi

        rebuild_args=(boot --flake "''${repo}#''${host}" --no-write-lock-file)
        if [ -d "$hiragino_dir" ] || [ -f "$lolifox_archive" ]; then
          rebuild_args+=(--impure)
        fi

        if ! nixos-rebuild "''${rebuild_args[@]}"; then
          if [ "$created_commit" -eq 1 ]; then
            echo "auto-upgrade: nixos-rebuild boot failed; reverting auto-commit" >&2
            as_mitac git -C "$repo" reset --hard HEAD~1
          fi
          exit 1
        fi
      '';
    };
  };

  systemd.timers.my-settings-auto-upgrade = lib.mkIf config.mitac.features.autoUpgrade {
    description = "Daily timer for MySettings flake-update + nixos-rebuild boot";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "45min";
      Persistent = true;
    };
  };

  users.users.mitac = {
    isNormalUser = true;
    description = "mitac";
    # Keep systemd --user (default.target services) running from boot before graphical login
    linger = true;
    extraGroups = [
      "networkmanager"
      "render"
      "video"
      "wheel"
      "systemd-journal" # restic backup notify reads unit logs for progress/summary
      "dialout" # /dev/ttyUSB* / ttyACM* (ESP32, Arduino, …)
      "input" # /dev/input/event* (WhatPulse keystroke/mouse counting on Wayland)
      "libvirtd" # KVM/QEMU libvirt management
      "kvm" # /dev/kvm direct access
      "gamemode" # GameMode renice / polkit authorization
    ];
    # Set a password after first boot: passwd mitac
  };

  environment.systemPackages =
    with pkgs;
    [
      # git and vim stay on the system profile for root and recovery shells.
      # sudo's secure_path is /run/current-system/sw/bin and does not include
      # the user Home Manager profile. programs.git (modules/home/core/programs.nix) is the
      # user's git, with name and email; this package is the unconfigured one.
      vim
      git
      wget
      curl
      alsa-utils # amixer/alsactl — mute SOF amps if audio wedges
      libva-utils # vainfo — verify VA-API / Parsec hw encode
      iperf3 # LAN / WAN bandwidth test (server: -s, client: -c HOST)
      podman-compose # Multi-container labs (YAML) on top of Podman
      distrobox # Seamless host-integrated Linux containers (e.g. Kali) on Podman
      (callPackage ../../../pkgs/disktui { }) # TUI disk & partition manager (wrapped with parted/cryptsetup/mkfs/smartctl)
      # nom stays available for the manual JSON pipeline; nh is added by programs.nh.
      nix-output-monitor
    ]
    ++ lib.optionals hasBtrfs [ compsize ];

  # Cloudflare WARP (1.1.1.1): daemon + CLI, plus official GUI (warp-taskbar tray).
  # Runs normally on boot; `power-save` pauses `warp-taskbar` and idle
  # `cloudflare-warp.service` only while power-save mode is active.
  services.cloudflare-warp.enable = true;
  # Upstream unit provides BindReadOnlyPaths=…:/usr: so warp-taskbar finds
  # /usr/share/warp/images. It also ships warp-svc — disable that duplicate;
  # NixOS owns cloudflare-warp.service.
  systemd.packages = [ pkgs.cloudflare-warp ];
  systemd.services.warp-svc.enable = false;
  # Tray needs a StatusNotifier host (colorshell). Start in every graphical
  # session (manual launch without /usr bind dies).
  systemd.user.services.warp-taskbar = {
    wantedBy = [ "graphical-session.target" ];
    after = [ "graphical-session-pre.target" ];
    # Logout: tray dies then Restart (upstream unit) storms without a limit.
    unitConfig = {
      ConditionUser = "!@system";
      PartOf = [ "graphical-session.target" ];
      BindsTo = [ "graphical-session.target" ];
      StartLimitIntervalSec = "30";
      StartLimitBurst = "3";
    };
  };

  # Auto-connect Cloudflare WARP over MASQUE (HTTP/3 QUIC) when the active
  # default route switches to a mobile link (built-in WWAN/LTE, Bluetooth PAN,
  # metered Wi-Fi hotspot, or Android/iPhone USB tethering), and disconnect on
  # return to non-mobile links only if this hook initiated the connection.
  networking.networkmanager.dispatcherScripts = [
    {
      source = pkgs.writeShellScript "90-warp-mobile" ''
        set -euo pipefail
        export LC_ALL=C
        export PATH="${
          lib.makeBinPath [
            pkgs.cloudflare-warp
            pkgs.coreutils
            pkgs.iproute2
            pkgs.jq
            pkgs.networkmanager
            pkgs.systemd
            pkgs.util-linux
          ]
        }:$PATH"

        iface="''${1:-}"
        action="''${2:-}"

        case "$action" in
          up | down | dhcp4-change | dhcp6-change | connectivity-change | reapply) ;;
          *) exit 0 ;;
        esac

        case "$iface" in
          lo | CloudflareWARP | tailscale* | docker* | podman* | veth* | br-* | virbr* | tun* | tap*)
            exit 0
            ;;
        esac

        STATE_DIR="/run/warp-mobile-auto"
        PERSIST_DIR="/var/lib/warp-mobile-auto"
        MODE_FILE="$STATE_DIR/mode"
        AUTO_FILE="$PERSIST_DIR/auto-connected"
        mkdir -p "$STATE_DIR" "$PERSIST_DIR"

        exec 9>"$STATE_DIR/lock"
        flock -w 10 9 || exit 0

        log() {
          logger -t warp-mobile-auto "$*"
        }

        pick_default_iface() {
          local family="$1"
          ip -j -"$family" route show default 2>/dev/null \
            | jq -r '
                map(select(
                  .dev != null and
                  (.dev | test("^(lo|CloudflareWARP|tailscale|docker|podman|veth|br-|virbr|tun|tap)") | not)
                ))
                | sort_by(.metric // 0)
                | .[0].dev // empty
              '
        }

        is_mobile_iface() {
          local target="$1"
          local dev="" ip_iface="" dev_type="" metered=""
          local matched_type="" matched_metered=""

          while IFS=: read -r key val; do
            if [ -z "$key" ]; then
              if [ "$ip_iface" = "$target" ] || [ "$dev" = "$target" ]; then
                matched_type="$dev_type"
                matched_metered="$metered"
                break
              fi
              dev=""
              ip_iface=""
              dev_type=""
              metered=""
              continue
            fi
            case "$key" in
              GENERAL.DEVICE) dev="$val" ;;
              GENERAL.IP-IFACE) ip_iface="$val" ;;
              GENERAL.TYPE) dev_type="$val" ;;
              GENERAL.METERED) metered="$val" ;;
            esac
          done < <(nmcli -t -f GENERAL.DEVICE,GENERAL.IP-IFACE,GENERAL.TYPE,GENERAL.METERED device show 2>/dev/null; printf '\n')

          case "$matched_type" in
            gsm | cdma | bt) return 0 ;;
          esac

          case "$matched_metered" in
            yes*) return 0 ;;
          esac

          # Smartphone USB tethering (Android rndis_host / iPhone ipheth)
          if [ -L "/sys/class/net/$target/device/driver" ]; then
            local drv
            drv="$(basename "$(readlink -f "/sys/class/net/$target/device/driver")")"
            case "$drv" in
              rndis_host | ipheth) return 0 ;;
            esac
          fi

          return 1
        }

        primary_iface="$(pick_default_iface 4)"
        if [ -z "$primary_iface" ]; then
          primary_iface="$(pick_default_iface 6)"
        fi

        # Offline / mid-handover: keep state until a physical default route exists.
        if [ -z "$primary_iface" ]; then
          exit 0
        fi

        if is_mobile_iface "$primary_iface"; then
          new_mode="mobile"
        else
          new_mode="non-mobile"
        fi

        prev_mode=""
        if [ -f "$MODE_FILE" ]; then
          prev_mode="$(cat "$MODE_FILE")"
        fi

        if [ "$new_mode" = "$prev_mode" ]; then
          exit 0
        fi

        if [ "$new_mode" = "mobile" ]; then
          if [ ! -S /run/cloudflare-warp/warp_service ]; then
            systemctl start cloudflare-warp.service >/dev/null 2>&1 || true
            for _ in 1 2 3 4 5 6 7 8 9 10; do
              [ -S /run/cloudflare-warp/warp_service ] && break
              sleep 0.5
            done
          fi
          if [ ! -S /run/cloudflare-warp/warp_service ]; then
            log "cloudflare-warp.service socket unavailable on $primary_iface"
            exit 0
          fi

          warp_status="$(warp-cli --accept-tos --no-ansi --json status 2>/dev/null | jq -r '.status // empty' 2>/dev/null || true)"
          case "$warp_status" in
            Connected | Connecting)
              printf '%s\n' "$new_mode" > "$MODE_FILE"
              log "switched to mobile ($primary_iface); WARP already $warp_status"
              ;;
            *)
              log "switched to mobile ($primary_iface); connecting WARP (MASQUE/QUIC)"
              warp-cli --accept-tos --no-ansi tunnel protocol set MASQUE >/dev/null 2>&1 || true
              if warp-cli --accept-tos --no-ansi connect >/dev/null 2>&1; then
                printf '%s\n' "$new_mode" > "$MODE_FILE"
                touch "$AUTO_FILE"
              else
                log "failed to connect WARP on $primary_iface"
              fi
              ;;
          esac
        else
          printf '%s\n' "$new_mode" > "$MODE_FILE"
          if [ -f "$AUTO_FILE" ]; then
            rm -f "$AUTO_FILE"
            if [ -S /run/cloudflare-warp/warp_service ]; then
              warp_status="$(warp-cli --accept-tos --no-ansi --json status 2>/dev/null | jq -r '.status // empty' 2>/dev/null || true)"
              case "$warp_status" in
                Disconnected | "") ;;
                *)
                  log "switched to non-mobile ($primary_iface); disconnecting auto-started WARP ($warp_status)"
                  warp-cli --accept-tos --no-ansi disconnect >/dev/null 2>&1 || true
                  ;;
              esac
            fi
          else
            log "switched to non-mobile ($primary_iface); leaving WARP untouched"
          fi
        fi
      '';
    }
  ];

  # Tailscale daemon; Trayscale (GUI) is in home.packages.
  # --operator lets the login user run `tailscale file get` (Taildrop) and
  # `tailscale up/down/set` without sudo. Mirror it in extraUpFlags so
  # `tailscaled-autoconnect.service` (driven by services.tailscale.authKeyFile)
  # does not fail when reconciling non-default flags on `tailscale up`.
  services.tailscale = {
    enable = true;
    openFirewall = true;
    extraSetFlags = [ "--operator=mitac" ];
    extraUpFlags = [ "--operator=mitac" ];
  };

  # Coexistence glue for Tailscale + Cloudflare WARP:
  # 1. WARP installs `pref 5209: not fwmark 0x100cf lookup 65743` (v4/v6),
  #    which shadows Tailscale's `pref 5210: fwmark 0x80000/0xff0000 lookup main`
  #    and hijacks Tailscale's own WireGuard/DERP/control packets into WARP.
  #    Adding `pref 5200` for Tailscale's fwmark keeps underlay traffic on `main`.
  # 2. `warp-svc` fails to parse NixOS's hyphen-less systemd version (`262.2`)
  #    and skips systemd-resolved D-Bus setup. Registering `CloudflareWARP`
  #    (`127.0.2.2` / `127.0.2.3`, `~.`) in systemd-resolved whenever the TUN
  #    device appears lets WARP DoH + `connectivity-check.warp-svc.` work while
  #    `tailscale0` keeps higher-priority MagicDNS for `*.ts.net` and short names.
  systemd.services.tailscale-warp-coexist = {
    description = "Configure routing and systemd-resolved for Tailscale + Cloudflare WARP coexistence";
    after = [ "systemd-resolved.service" ];
    wantedBy = [
      "multi-user.target"
      "systemd-resolved.service"
    ];
    path = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.iproute2
      pkgs.systemd
    ];
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      set -euo pipefail
      for fam in -4 -6; do
        if ! ip "$fam" rule show pref 5200 | grep -q 'fwmark 0x80000/0xff0000 lookup main'; then
          ip "$fam" rule add pref 5200 fwmark 0x80000/0xff0000 lookup main
        fi
      done

      if ip link show dev CloudflareWARP >/dev/null 2>&1; then
        for _ in $(seq 1 25); do
          if ip -o link show dev CloudflareWARP 2>/dev/null | grep -q 'UP'; then
            break
          fi
          sleep 0.2
        done
        if ip link show dev CloudflareWARP >/dev/null 2>&1; then
          resolvectl dns CloudflareWARP 127.0.2.2 127.0.2.3
          resolvectl domain CloudflareWARP '~.'
          resolvectl default-route CloudflareWARP yes
          resolvectl flush-caches
        fi
      fi
    '';
  };

  # During heavy `switch-to-configuration` runs, PID 1 can stall >5s and cause
  # `systemd-notify --ready` in upstream `tailscaled-autoconnect-start` to fail
  # with `Failed to invoke barrier: Connection timed out` even though Tailscale
  # is already Running. Retry on failure so transient stalls don't abort rebuild.
  systemd.services.tailscaled-autoconnect.serviceConfig = {
    Restart = "on-failure";
    RestartSec = "2s";
  };

  # KVM/QEMU virtualization via libvirt + virt-manager (OVMF UEFI firmware is
  # bundled with qemu_kvm; swtpm for TPM 2.0 / Windows 11 guests; virtiofsd for
  # host<->guest directory sharing; SPICE USB redirection for unprivileged USB passthrough).
  virtualisation.libvirtd = {
    enable = true;
    qemu = {
      package = pkgs.qemu_kvm;
      runAsRoot = true;
      swtpm.enable = true;
      vhostUserPackages = [ pkgs.virtiofsd ];
    };
  };
  virtualisation.spiceUSBRedirection.enable = true;
  programs.virt-manager.enable = true;

  # Rootless OCI containers (Podman) + Compose + Distrobox.
  virtualisation.containers.enable = true;
  virtualisation.podman = {
    enable = true;
    # Enable container DNS on user-defined networks (required for podman-compose).
    defaultNetwork.settings.dns_enabled = true;
    # Prune unused images/containers/networks weekly so container state doesn't accumulate.
    autoPrune = {
      enable = true;
      dates = "weekly";
    };
  };

  # LocalSend (LAN file transfer); opens TCP/UDP 53317 by default.
  programs.localsend.enable = true;

  # Trust Tailscale so Lan Mouse (UDP 4242) and UniClipboard iroh QUIC
  # (ephemeral UDP ports) traverse tailscale0 without per-port rules.
  networking.firewall.trustedInterfaces = [ "tailscale0" ];

  # Lan Mouse (software KVM); default UDP 4242.
  # UniClipboard mDNS LAN peer discovery; UDP 5353.
  # iperf3 server defaults to TCP/UDP 5201.
  networking.firewall.allowedTCPPorts = [ 5201 ];
  networking.firewall.allowedUDPPorts = [
    4242
    5201
    5353
  ];

  # T3 Code server (`t3code.service`, `t3 serve --lan --port 3773` in modules/home/agents/t3code.nix)
  # listens on 0.0.0.0:3773. Allow the web GUI from the home LAN (Tailscale is
  # already trusted via tailscale0 above), not from the internet at large.
  # Also allow DHCP (UDP 67 on wireless AP interfaces) and DNS (TCP/UDP 53 from
  # 10.42.0.0/24) for NetworkManager mobile hotspot (`ipv4.method = shared`).
  networking.firewall.extraCommands = ''
    iptables -A nixos-fw -p tcp -s 192.168.0.0/18 --dport 3773 -j nixos-fw-accept
    iptables -A nixos-fw -i wl+ -p udp --dport 67 -j nixos-fw-accept
    iptables -A nixos-fw -s 10.42.0.0/24 -p udp --dport 53 -j nixos-fw-accept
    iptables -A nixos-fw -s 10.42.0.0/24 -p tcp --dport 53 -j nixos-fw-accept
  '';

  hardware.enableRedistributableFirmware = true;

  # Allow unprivileged mounting of removable drives (udisksctl) in active sessions.
  services.udisks2.enable = true;

  # Pre-populate verified SSH host public keys in /etc/ssh/ssh_known_hosts
  # so clients don't rely solely on mutable ~/.ssh/known_hosts.
  programs.ssh.knownHosts =
    let
      knownHostSpecs = {
        galleria-mitac-wsl = {
          hostNames = [
            "[galleria-mitac]:2222"
            "[100.102.102.53]:2222"
          ];
          keys = {
            ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID+Dgx7oDIHOa5CPTkDbeGqIjGsCf2evYSI/pRIjz7H0";
            ecdsa = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBFLPfYzIfOIyrYtT8tObRvQO1vb/XMCTkcNUs4PnviQ4iVJ6BRxLScfMAYikqlyeVTcCzNEy+FQ3/kFTBd92LSY=";
            rsa = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQDfpApYB38avxk4++jCX2neAP6Yv4/oKafbO2ROlTVilSXGookWRRv5TM7W2bq0TstgKd0P7Jvg/Q1U9WzssAGNzdgWsCAYKeMItcxsx2V6WRTs/GFaduPCnPSlqovFjLG6gHzXUXAnaWc2eT78tPfFsLPCVscv1s3jrakHcUMOJDcX1IaThlrPsSNVRJ/IZC4SUi2M3JWWNi16y/LX5WHLV9YTFBy9D6pJnf8+/llDK3Q0J/5daOHscTTrVuP/6i1eAK9dlcUJqcGyW0qcnPCH5RfPaY5ezBYjhjHefgjOS8P9nK3lqD0r4dEKX2wupZ2GFF8TDAYAqncAozjx+9LJCo5VMTbcqkSqUFFfIOqybg3wCv8UvIdVjlKQf98v4POPWhPuyijgsHCO0+ICuiLoHs/7P8/yKs3GpEC/W/7jZqbYao0X2jRxmSUjER1YolYiUegR6a/Tye4QwUjSDWxK2DmTSonF1rfyAugY7MyJE+h2Zte49Jb1JYxmdPLJ07k=";
          };
        };
        gmktek = {
          hostNames = [
            "100.124.196.22"
            "gmktek"
            "gmktek.tail60de67.ts.net"
            # Old name (host was called ubuntu until 2026-12); keep for existing scripts.
            "ubuntu"
            "ubuntu.tail60de67.ts.net"
          ];
          keys = {
            ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHSTbPRFFlZw/Lc0o4CPsaSZpFNnP2/+B67QuwcWkSEH";
            ecdsa = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBOy8Dq6p16YoLs701NKMCp3p9vWeWyn+t97uJMTOdcH+K/qIRPxlY5mjCgDJK4Vxt3Fgap6tZZldbRCGECDGfTA=";
            rsa = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCy0KxAon1lH6rjQKYFzPM9eOQ+y9Rd+aNlSiq7JhwrUd9qhxRpl0yRJA1DfC/Vbt9EgpWFAgSlh+NW9hdzYfr80jS8h/xrUUsMwoP4Sxb1FLtdqW3DTt3c/uuMdkNjpG0PDNdomHyfxU5HZUBwRmWU7Kyfx1whYQEF+RPJxI/BiXxmyfbQ97HlOG+oggaufH7Amoeqv3UXgfggA9xLONjmyeo7/TXYZKzvjyEN6yElgjI0zAzigz79OzQsqLHYllMTYsoTlY9v1oDjU8yGACDbUsYOqN08g0tTsPIDRDb4e81HdQJ3T/tNw2JvwcjR+wZJLjK1D9HbzpIIEiIqnDIg2PTuFAQBu9Prlm63QnLFytSbEGBhUWqkFYZv+3HjSuwSJxGVZozaTMG4LpyFGql+Iv2ZJASqMBgMd/U56JXc+yAPdx0pg65coHRYcqfjH9+3RlHYW62V1x/ShLuMTyKx4/BE8Uy9B2+jcqGBfbuYLR+Mk1RBiI4A59JdYvl8tAc=";
          };
        };
        raspberrypi = {
          hostNames = [
            "100.71.240.112"
            "raspberrypi"
            "172.18.46.146"
          ];
          keys = {
            ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJvCFYDYl5bZWqCpJzrjKzrnJSk2mjGQJ/1xHad1PvsN";
            ecdsa = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBBeL6WwcmX4K/r5aY6Lhh2kyj3ri82rqjlWvYEmNTIQq/JZIjE8ra2+0gm38cG99LwdVDAXtBV6tsJb8vhCKJLw=";
            rsa = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCcPNwgD4BRwMxXcBEWxyXMvMH18IQPXhQ1x4xt0mruJYfH7i0ZB0bwWeKXpLL0tvCcfRFtMRV+JJa2ilyLE8W3SVu1WXhpQab1F/uFqa+Ck6pY3XWj+kb42nkpRxXNVmmv3RFYLPQTaWeuq71lD5WXa4RsIvHsM4RxvlxdojNxYz8dxc3HM58onAZLHYZ6JfZxDwAuXV6zM5+m6L+jbZi1jipsLOSa/pDm1/JlZYNwsLlbCavp50r+fGZjSGCexXgfHiR0D5GuLYV7jw+VIewuWzEHff7SwUyyojrUSdThbWpQs1QLMxe9ecUxzBQfTavEHecL19DnpzMRSc21SUUGdfOI56I8rhcIZGmtx14d+th3cesxp6ToM4Ehn8+cAvP21JRlxbkKKI5lOKcwSwsWtYa6XnPf2n9NfMPO/NUknu/12K7eZhrIskTv44YuYhcUCeNE/HQNgQ7r1cgG+thmLxU6s8Jnfs72jIBc7MEPgHnrdWgC7KgjCOwCioeOBG0=";
          };
        };
        lan-172-18-43-172 = {
          hostNames = [ "172.18.43.172" ];
          keys = {
            ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIQYPYm11vnHbWzIx+nVFmOBIgGtuNLdb83dSK7H3j3a";
            ecdsa = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBB0gRCxomoetliuRS12CIoNQE40RdsXKa47Emn4/GCHKRXtdJhmfMbuEGENmbQ9CVIJcDjp+iw8QfUfCwa7adY8=";
            rsa = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQC9cmaJZK/Lj3LhXjX4G5CS4zf7j+fzr4OXrmsCz1ZSmRWPt4TP+aeFC8MWloW0sbj/f4DlkvpDB9prvflsAUkPKVaRowq30HvonTofr+u49RrSwNl5lUp8VXztjwIdWmFCQSPry8rgHtbsooNfM/ebWrggnnr7Wbd791Thn2F8NqtU9v4MkP6XsOIgZBr2tB5muWzJXLUYjzhKJ7htGSNpQOvi3v6+IIV9f7+t+CEg5B+M8yKOM4sTFkLpj0HYmXTwF1r+/ENzalYKAgzYRRSNEOD6kDIad5NIkGz/MQV/84ozFYI5PiKFRRsCFlqUjkaN/zBTQ/1X8+PHAXPR66oWyCZJ5QiRy5M7HwZlOIeZE6bz9zA3wkO56VEbmupIWzhy7LsB9fKhK9W6K4D3RIVHNM72eT2Xzs21tLxuXOK0z+8RGqFl4TjlZf/uwn8Kfs2Wo1Fz/HWgFLfEMWIi2WFU67W0lpCutO5hNgugULaKdYUkX7gM7EkjYeaOlToxQi0=";
          };
        };
      };
    in
    pkgs.lib.concatMapAttrs (
      host: spec:
      pkgs.lib.mapAttrs' (algo: key: {
        name = "${host}-${algo}";
        value = {
          inherit (spec) hostNames;
          publicKey = key;
        };
      }) spec.keys
    ) knownHostSpecs;

  services.openssh.enable = false;

  # Virtual gamepad / input remapping (keyboard+mouse -> virtual Xbox controller via /dev/uinput)
  # for playing controller-enabled Android games (Genshin, Endfield, etc.) over `scrcpy --gamepad=uhid`.
  services.input-remapper.enable = true;

  # Ensure Nubia / RedMagic USB devices (VID 19d2) are accessible to the logged-in user via uaccess.
  # Trigger Tailscale+WARP DNS/routing glue whenever warp-svc creates CloudflareWARP.
  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ATTR{idVendor}=="19d2", MODE="0660", TAG+="uaccess"
    ACTION=="add", SUBSYSTEM=="net", KERNEL=="CloudflareWARP", TAG+="systemd", ENV{SYSTEMD_WANTS}="tailscale-warp-coexist.service"
  '';
}
