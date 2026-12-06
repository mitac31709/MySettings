# API-based povo Data Oasis and data management client (`povo-oasis`).
{
  lib,
  pkgs,
  ...
}:

let
  povoOasis = pkgs.writeShellApplication {
    name = "povo-oasis";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.xdg-utils
    ];
    text = ''
      export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
      export POVO_OASIS_BROWSER="''${POVO_OASIS_BROWSER:-${pkgs.vivaldi}/bin/vivaldi}"
      exec ${lib.getExe pkgs.povo-oasis} "$@"
    '';
  };

  povoIconSvg = ''
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
      <defs>
        <linearGradient id="g" x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stop-color="#56d4c8"/>
          <stop offset="100%" stop-color="#4ea8de"/>
        </linearGradient>
      </defs>
      <rect x="4" y="4" width="56" height="56" rx="16" fill="#131922" stroke="url(#g)" stroke-width="4"/>
      <path d="M23 47V17h12c7.2 0 12 4.1 12 10.6S42.2 38 35 38h-5.8v9H23zm6.2-14.4h5.3c3.8 0 6.2-1.8 6.2-5s-2.4-5-6.2-5h-5.3v10z" fill="url(#g)"/>
    </svg>
  '';
in
{
  options.mitac.povoOasis.package = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    default = povoOasis;
    description = "Wrapped povo-oasis CLI & Web UI launcher package.";
  };

  config = {
    home.packages = [
      povoOasis
    ];

    xdg.dataFile."icons/hicolor/scalable/apps/povo-oasis.svg".text = povoIconSvg;

    xdg.desktopEntries.povo-oasis = {
      name = "povo Data Oasis / データ管理";
      genericName = "povo Client";
      comment = "povo 残データ確認・トッピング・Data Oasis チャージ";
      exec = "${lib.getExe povoOasis} web";
      icon = "povo-oasis";
      terminal = false;
      categories = [
        "Network"
        "Utility"
      ];
      settings = {
        Keywords = "povo;oasis;data;lte;mobile;topping;データ管理;データオアシス;";
        StartupNotify = "false";
      };
    };
  };
}
