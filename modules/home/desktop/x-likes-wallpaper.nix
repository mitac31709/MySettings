# vaio only: X (Twitter) でいいねしたイラストを Hyprland の壁紙に自動で出す。
#
#   gallery-dl (いいね一覧 + cookies.txt) → ~/Pictures/x-likes/        元画像（残す）
#   ImageMagick                          → ~/.cache/x-likes-wallpaper/   加工済み壁紙
#   hyprctl hyprpaper wallpaper          → 画面（Colorshell と同じ hyprpaper を使う）
#
# 自動入れ替えの ON/OFF は ~/.local/state/x-likes-wallpaper/disabled で持つ。
# off はこのフラグを作り、rotate タイマーを止め、既定の壁紙（nocturne-slate）に戻す。
# ログインや rebuild で timers.target がタイマーを戻しても、next がフラグを見て何もしない。
# 取得タイマーは止めない。Colorshell のバーボタンは COLORSHELL_X_LIKES_CMD があるときだけ出る。
#
# 壁紙の設定は Colorshell (Super+W) と同じ hyprpaper + ~/.config/hypr/hyprpaper.conf
# 経由にして、別のデーモン（swww など）と背景レイヤーを取り合わないようにしている。
# cookies.txt は agenix（secrets/x-likes-cookies.txt.age → /run/agenix/x-likes-cookies.txt）。
# 暗号化ファイルが無い間は、取得だけをメッセージ付きでスキップする（エラーにはしない）。
{
  config,
  lib,
  pkgs,
  osConfig ? null,
  flakeTarget ? "chromebook",
  ...
}:

let
  cfg = config.mitac.xLikesWallpaper;
  ageSecrets = if osConfig != null then (osConfig.age.secrets or { }) else { };
  cookiesPath =
    if ageSecrets ? "x-likes-cookies.txt" then
      ageSecrets."x-likes-cookies.txt".path
    else
      "/run/agenix/x-likes-cookies.txt";

  # 静的な gallery-dl 設定。保存先・archive・取得件数は実行時に CLI で渡す。
  galleryDlConfig = pkgs.writeText "x-likes-gallery-dl.json" (
    builtins.toJSON {
      extractor = {
        sleep-request = [
          1.0
          3.0
        ];
        directory = [ ];
        twitter = {
          # 動画・GIF は取らない（画像だけ）
          videos = false;
          text-tweets = false;
          cards = false;
          quoted = false;
          retweets = false;
          filename = "{tweet_id}_{num}.{extension}";
          # agenix の cookies は読み取り専用。書き戻しはしない。
          cookies-update = false;
        };
      };
    }
  );

  filterCfg = cfg.illustrationFilter;

  # 軽量な MobileNetV3 ONNX モデル（各 ~17 MB・CPU のみ）でイラスト以外を除外する。
  # 1) anime_real_cls: 実写写真を弾く
  # 2) anime_classification: 漫画・3D・アニメスクショ・告知/画面スクショ (not_painting) を弾き、illustration のみ残す
  animeRealModel = pkgs.fetchurl {
    url = "https://huggingface.co/deepghs/anime_real_cls/resolve/main/mobilenetv3_v1.4_dist/model.onnx";
    hash = "sha256-wC1ozH9W28vNT0GhDfGQOFwflj8ixO77jRYoaYAO07A=";
  };
  animeClsModel = pkgs.fetchurl {
    url = "https://huggingface.co/deepghs/anime_classification/resolve/main/mobilenetv3_v1.5_dist/model.onnx";
    hash = "sha256-6o9El7Dj7ob0O2pv04iE4l+WCXmh3rtcTh7moi6A0RE=";
  };
  xLikesClassify = pkgs.writers.writePython3Bin "x-likes-classify" {
    libraries = [
      pkgs.python3Packages.onnxruntime
      pkgs.python3Packages.pillow
      pkgs.python3Packages.numpy
    ];
    doCheck = false;
  } (builtins.readFile ./x-likes-classify.py);

  xLikesWallpaper = pkgs.writeShellApplication {
    name = "x-likes-wallpaper";
    runtimeInputs = [
      pkgs.gallery-dl
      pkgs.imagemagick
      pkgs.hyprland
      pkgs.jq
      pkgs.curl
      pkgs.gawk
      pkgs.findutils
      pkgs.coreutils
      pkgs.util-linux
      pkgs.libnotify
    ]
    ++ lib.optional filterCfg.enable xLikesClassify;
    runtimeEnv = {
      X_LIKES_USER = cfg.user;
      X_LIKES_COOKIES = cookiesPath;
      X_LIKES_PER_RUN = toString cfg.perRun;
      X_LIKES_MIN_LONG_SIDE = toString cfg.minLongSide;
      X_LIKES_FALLBACK_SIZE = cfg.fallbackSize;
      X_LIKES_GALLERY_DL_CONFIG = toString galleryDlConfig;
      X_LIKES_DEFAULT_WALLPAPER = "${config.home.homeDirectory}/wallpapers/nocturne-slate.png";
      X_LIKES_FILTER_ENABLE = if filterCfg.enable then "1" else "0";
    }
    // lib.optionalAttrs filterCfg.enable {
      X_LIKES_ANIME_REAL_MODEL = toString animeRealModel;
      X_LIKES_ANIME_CLS_MODEL = toString animeClsModel;
      X_LIKES_MIN_ANIME_SCORE = toString filterCfg.minAnimeScore;
      X_LIKES_MIN_ILLUSTRATION_SCORE = toString filterCfg.minIllustrationScore;
    };
    text = builtins.readFile ./x-likes-wallpaper.sh;
  };

  exe = lib.getExe xLikesWallpaper;
in
{
  options.mitac.xLikesWallpaper = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = flakeTarget == "vaio";
      description = "X のいいねを壁紙にする（既定は vaio のみ）。";
    };
    user = lib.mkOption {
      type = lib.types.str;
      # TODO: みたっくの X ハンドルと違うならここを書き換える（@ なし）。
      default = "Mitac31709";
      description = "いいねを取得する X のユーザー名（@ なし）。自分のいいね一覧は本人の cookies でしか見えない。";
    };
    perRun = lib.mkOption {
      type = lib.types.ints.positive;
      default = 200;
      description = "1 回の取得で見る、新しい順の画像数の上限。";
    };
    minLongSide = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1000;
      description = "長辺がこのピクセル数より小さい画像は壁紙にしない。";
    };
    fallbackSize = lib.mkOption {
      type = lib.types.strMatching "[0-9]+x[0-9]+";
      default = "1920x1080";
      description = "Hyprland からモニタ解像度が取れないときの出力サイズ。";
    };
    syncInterval = lib.mkOption {
      type = lib.types.str;
      default = "hourly";
      description = "取得＋加工の間隔（systemd OnCalendar 形式）。";
    };
    rotateInterval = lib.mkOption {
      type = lib.types.str;
      default = "15min";
      description = "壁紙を入れ替える間隔（systemd 時間表記）。";
    };
    illustrationFilter = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "ローカル ONNX モデル（MobileNetV3）で実写・スクショ・漫画等を除外し、2D イラストのみ壁紙にする。";
      };
      minAnimeScore = lib.mkOption {
        type = lib.types.float;
        default = 0.5;
        description = "anime_real_cls の anime スコア下限（これ未満は実写等として除外）。";
      };
      minIllustrationScore = lib.mkOption {
        type = lib.types.float;
        default = 0.5;
        description = "anime_classification の illustration スコア下限（トップクラスが illustration かつこれ以上のみ採用）。";
      };
    };
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = xLikesWallpaper;
      description = "ビルド済みの x-likes-wallpaper コマンド。";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ xLikesWallpaper ];

    systemd.user.services.x-likes-wallpaper-sync = {
      Unit = {
        Description = "Fetch liked illustrations from X and prepare wallpapers";
        # 自動入れ替えが OFF の間は取得・加工をスキップして CPU/RAM を消費しない。
        ConditionPathExists = "!%h/.local/state/x-likes-wallpaper/disabled";
        # user unit は system の network-online.target を待てないので、
        # スクリプト側が x.com への疎通を最大 1 分待つ。
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${exe} sync";
        Environment = [ "MAGICK_THREAD_LIMIT=2" ];
        Nice = 15;
        IOSchedulingClass = "idle";
        # 75 (EX_TEMPFAIL) = 一時オフラインで x.com に到達できなかった場合
        SuccessExitStatus = [ 75 ];
        # 失敗しても cookies 切れ等で毎回落ちるだけなので、リトライは次のタイマーに任せる
      };
    };

    systemd.user.timers.x-likes-wallpaper-sync = {
      Unit.Description = "Hourly sync of liked X illustrations";
      Timer = {
        OnCalendar = cfg.syncInterval;
        Persistent = true;
        RandomizedDelaySec = "5min";
      };
      Install.WantedBy = [ "timers.target" ];
    };

    systemd.user.services.x-likes-wallpaper-rotate = {
      Unit = {
        Description = "Rotate wallpaper to a random processed X-liked illustration";
        After = [ "graphical-session.target" ];
        ConditionPathExists = "!%h/.local/state/x-likes-wallpaper/disabled";
      };
      Service = {
        Type = "oneshot";
        # 無効フラグがあるときはスクリプトが何もせず終了する。
        # タイマー自体はログインで timers.target から戻るので、停止だけでは OFF を保てない。
        ExecStart = "${exe} next";
      };
    };

    systemd.user.timers.x-likes-wallpaper-rotate = {
      Unit = {
        Description = "Rotate wallpaper from liked X illustrations";
        # ON/OFF トグルを短時間に繰り返しても start-limit-hit にしない
        StartLimitIntervalSec = 0;
      };
      Timer = {
        OnStartupSec = "1min";
        OnUnitActiveSec = cfg.rotateInterval;
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
