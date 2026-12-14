# vaio / galleria: ActivityWatch の利用区間を gmktek へ送る（動静用）。
#
#   dosei-aw-export.py  → ~/dosei-aw/out/YYYY-MM-DD.json（15分ごと）
#   Syncthing sendonly  → gmktek（folder id: dosei-aw-vaio / dosei-aw-galleria）
#
# ActivityWatch 本体と awatcher は modules/home/apps/activitywatch.nix（全ホスト共通）。
# 書き出しスクリプトは引数も環境変数も使わず、出力先は ~/dosei-aw/out 固定。
# タイトルは書かず、YouTube / X の区間だけを出す。
{
  config,
  lib,
  pkgs,
  flakeTarget ? "chromebook",
  ...
}:

let
  exportScript = pkgs.writeText "dosei-aw-export.py" (builtins.readFile ./dosei-aw-export.py);
  outDir = "${config.home.homeDirectory}/dosei-aw/out";
  folderId = "dosei-aw-${flakeTarget}";
in
{
  config = lib.mkIf (flakeTarget == "vaio" || flakeTarget == "galleria") {
    # services.syncthing は man ページだけを home.packages に入れるため、
    # 適用後に syncthing --device-id を使えるよう CLI も入れておく。
    home.packages = [ pkgs.syncthing ];

    home.activation.ensureDoseiAwOut = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      run mkdir -p ${lib.escapeShellArg outDir}
    '';

    systemd.user.services.dosei-aw-export = {
      Unit = {
        Description = "Export ActivityWatch YouTube/X intervals for dosei";
        After = [ "activitywatch.service" ];
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${lib.getExe pkgs.python3} ${exportScript}";
      };
    };

    systemd.user.timers.dosei-aw-export = {
      Unit.Description = "Export ActivityWatch intervals for dosei every 15 minutes";
      Timer = {
        OnCalendar = "*:0/15";
        Persistent = true;
      };
      Install.WantedBy = [ "timers.target" ];
    };

    services.syncthing = {
      enable = true;
      overrideDevices = true;
      overrideFolders = true;
      # guiAddress は既定の 127.0.0.1:8384 のまま。
      settings = {
        devices.gmktek = {
          id = "TT25OYB-FA34EKC-22CJABW-AHSOHXG-3L4KBK6-IWLSXBO-A3MVMKO-BTJ7WAR";
          addresses = [ "tcp://100.124.196.22:22000" ];
        };
        folders.${folderId} = {
          path = "~/dosei-aw/out";
          type = "sendonly";
          devices = [ "gmktek" ];
        };
        options = {
          globalAnnounceEnabled = false;
          localAnnounceEnabled = false;
          relaysEnabled = false;
          listenAddresses = [ "tcp://127.0.0.1:22000" ];
        };
      };
    };
  };
}
