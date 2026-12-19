# aria2c default downloader setup:
# - Shared defaults in ~/.config/aria2/aria2.conf (CLI + RPC daemon)
# - Local-only JSON-RPC daemon (127.0.0.1:6800) for browser extensions (e.g. Vivaldi + Aria2 Explorer)
# - `aria2-open` helper + XDG default handler for .torrent and magnet: links
{
  config,
  pkgs,
  ...
}:

let
  rpcUrl = "http://127.0.0.1:6800/jsonrpc";
  stateDir = "${config.xdg.stateHome}/aria2";
  sessionFile = "${stateDir}/aria2.session";

  prepareSession = pkgs.writeShellScript "aria2-prepare-session" ''
    ${pkgs.coreutils}/bin/mkdir -p "${stateDir}"
    ${pkgs.coreutils}/bin/touch "${sessionFile}"
  '';

  aria2Open = pkgs.writeShellApplication {
    name = "aria2-open";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.libnotify
    ];
    text = ''
      if [ "$#" -lt 1 ]; then
        echo "Usage: aria2-open <url|magnet|file.torrent> [...]" >&2
        exit 1
      fi

      rpc_url="${rpcUrl}"
      status=0

      for target in "$@"; do
        path=""
        if [[ "$target" == file://* ]]; then
          raw="''${target#file://}"
          # Strip optional localhost prefix (file://localhost/...)
          raw="''${raw#localhost}"
          # Percent-decode UTF-8 paths passed by desktop launchers (%U)
          printf -v path '%b' "''${raw//%/\\x}"
        elif [ -f "$target" ]; then
          path="$target"
        fi

        if [ -n "$path" ] && [ -f "$path" ]; then
          label="$(basename "$path")"
          b64="$(base64 -w 0 "$path")"
          payload="$(jq -nc --arg t "$b64" '{jsonrpc:"2.0", id:"open", method:"aria2.addTorrent", params:[$t]}')"
        else
          label="$target"
          payload="$(jq -nc --arg u "$target" '{jsonrpc:"2.0", id:"open", method:"aria2.addUri", params:[[$u]]}')"
        fi

        if resp="$(curl -fsS --max-time 5 -H 'Content-Type: application/json' -d "$payload" "$rpc_url" 2>&1)"; then
          if err="$(jq -r '.error.message // empty' <<<"$resp")" && [ -n "$err" ]; then
            notify-send -u critical -a "aria2c" "aria2c RPC エラー" "$err" || true
            echo "aria2-open: RPC error: $err" >&2
            status=1
          else
            notify-send -a "aria2c" "ダウンロードを追加しました" "$label" || true
          fi
        else
          notify-send -u critical -a "aria2c" "aria2c RPC に接続できません" "systemctl --user status aria2 を確認してください" || true
          echo "aria2-open: failed to reach $rpc_url: $resp" >&2
          status=1
        fi
      done

      exit "$status"
    '';
  };
in
{
  home.packages = [ aria2Open ];

  # Shared defaults for both CLI `aria2c` and the systemd RPC daemon.
  # RPC-specific flags live on the systemd service so CLI invocations do not
  # collide on port 6800.
  xdg.configFile."aria2/aria2.conf".text = ''
    dir=${config.home.homeDirectory}/Downloads
    continue=true
    max-connection-per-server=16
    split=16
    min-split-size=1M
    max-concurrent-downloads=5
    file-allocation=falloc
    disk-cache=64M
    auto-file-renaming=true
    content-disposition-default-utf8=true

    # BitTorrent / Magnet defaults (avoid indefinite background seeding on laptops).
    enable-dht=true
    enable-peer-exchange=true
    bt-enable-lpd=false
    seed-time=0
  '';

  systemd.user.services.aria2 = {
    Unit = {
      Description = "aria2c JSON-RPC download daemon";
      After = [ "network-online.target" ];
    };
    Service = {
      Type = "simple";
      ExecStartPre = "${prepareSession}";
      ExecStart = "${pkgs.aria2}/bin/aria2c --enable-rpc=true --rpc-listen-all=false --rpc-listen-port=6800 --rpc-allow-origin-all=true --input-file=${sessionFile} --save-session=${sessionFile} --save-session-interval=60 --force-save=false";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install = {
      WantedBy = [ "default.target" ];
    };
  };

  xdg.dataFile."applications/aria2-open.desktop".text = ''
    [Desktop Entry]
    Type=Application
    Name=aria2c
    Comment=Send Torrent/Magnet/URL to aria2c RPC daemon
    Exec=${aria2Open}/bin/aria2-open %U
    Icon=folder-download
    Terminal=false
    NoDisplay=true
    Categories=Network;FileTransfer;
    MimeType=application/x-bittorrent;x-scheme-handler/magnet;
  '';

  xdg.mimeApps.defaultApplications = {
    "application/x-bittorrent" = [ "aria2-open.desktop" ];
    "x-scheme-handler/magnet" = [ "aria2-open.desktop" ];
  };
}
