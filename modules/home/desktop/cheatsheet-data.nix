# Cheatsheet entries for the rofi cheatsheet (hyprland.nix cheatsheetEntries).
# Fields: section / label / keys / run / mode (exec | term | show).
{
  lib,
  config,
  pkgs,
  colorshellBin,
  ghosttyBin,
  rofiBin,
  hyprctlBin,
  hyprpickerBin,
  hyprExecBin,
  capsomniaPkg,
  brightnessctl,
  yaziBin,
  nemoBin,
  btopBin,
  nmtuiBin,
  screenshotBin,
  servicesMenu,
  toggleKeepScreenOn,
  ntpSync,
  jquakeOpen,
  jquakeToggle,
  jquakeMenu,
  inputSection,
  powerSection,
  isChromebook,
}:
[
  # 起動・終了
  {
    section = "起動・終了";
    label = "Ghostty";
    keys = "Super+Return / Ctrl+Alt+T";
  }
  {
    section = "起動・終了";
    label = "Colorshell ランナー（アプリ / >履歴 / #壁紙 / 計算 / コマンド）";
    keys = "Super+D / Alt+Space";
    run = "${colorshellBin} runner";
    mode = "exec";
  }
  {
    section = "起動・終了";
    label = "Colorshell アプリ一覧（Apps Drawer）";
    keys = "Win+Shift / Super+Shift+D";
    run = "${colorshellBin} toggle -w apps-drawer";
    mode = "exec";
  }
  {
    section = "起動・終了";
    label = "Colorshell 壁紙切替・動的配色（pywal16）";
    keys = "Super+W";
    run = "${colorshellBin} runner -t '#'";
    mode = "exec";
  }
  {
    section = "起動・終了";
    label = "Colorshell コントロールセンター（Wi-Fi / BT / 音量 / バッテリー詳細）";
    keys = "Super+I";
    run = "${colorshellBin} toggle -w control-center";
    mode = "exec";
  }
  {
    section = "起動・終了";
    label = "Colorshell カレンダー・世界時計・GPST・NTP・メディア";
    keys = "Super+M";
    run = "${colorshellBin} toggle -w center-window";
    mode = "exec";
  }
  {
    section = "起動・終了";
    label = "Colorshell 電源・ログアウトメニュー";
    keys = "Super+X";
    run = "${colorshellBin} toggle -w logout-menu";
    mode = "exec";
  }
  {
    section = "起動・終了";
    label = "Colorshell リロード";
    run = "${colorshellBin} reload";
    mode = "exec";
  }
  {
    section = "起動・終了";
    label = "rofi コマンド実行（Enter / 端末: Shift+Enter）";
    keys = "Super+P";
  }
  {
    section = "起動・終了";
    label = "Zed エディタ";
    run = "zeditor";
    mode = "exec";
  }
  {
    section = "起動・終了";
    label = "ウィンドウを閉じる";
    keys = "Super+Q / Super+Shift+Q";
  }
  {
    section = "起動・終了";
    label = "ウィンドウ切替 (Hyprshell: Alt長押し中にTab/Shift+Tabで選択)";
    keys = "Alt+Tab / Alt+Shift+Tab";
  }
  {
    section = "起動・終了";
    label = "画面ロック (hyprlock)";
    keys = "Super+L";
  }
  {
    section = "起動・終了";
    label = "Hyprland 設定リロード";
    run = "${hyprctlBin} reload config-only";
    mode = "exec";
  }
  {
    section = "起動・終了";
    label = "ログアウト (Hyprland 終了)";
    run = "uwsm stop";
    mode = "show";
  }
  {
    section = "起動・終了";
    label = "再起動";
    run = "systemctl reboot";
    mode = "show";
  }
  {
    section = "起動・終了";
    label = "シャットダウン";
    run = "systemctl poweroff";
    mode = "show";
  }
  {
    section = "起動・終了";
    label = "このシート";
    keys = "Super+/";
  }
  {
    section = "起動・終了";
    label = "注: ELECOM は Win+Shift 同時押しが欠けること有 → Super+Q 等";
  }
  # ウィンドウ・WS
  {
    section = "ウィンドウ・WS";
    label = "フォーカス移動（右は Right、Super+L はロック）";
    keys = "Super+矢印 / Super+H/J/K";
  }
  {
    section = "ウィンドウ・WS";
    label = "ウィンドウ移動";
    keys = "Super+Shift+矢印 / H/J/K/L";
  }
  {
    section = "ウィンドウ・WS";
    label = "フルスクリーン / 最大化（バー維持）";
    keys = "Super+F / Super+Shift+F";
  }
  {
    section = "ウィンドウ・WS";
    label = "リサイズモード（矢印/hjkl, Esc/Enter終了）";
    keys = "Super+R";
  }
  {
    section = "ウィンドウ・WS";
    label = "フローティング切替 / 中央寄せ";
    keys = "Super+Shift+Space / Super+C";
  }
  {
    section = "ウィンドウ・WS";
    label = "背面オーバーレイ切替（全画面背面+作業窓透過・入力中自動くっきり）";
    keys = "Super+O";
  }
  {
    section = "ウィンドウ・WS";
    label = "オーバーレイ一時退避 / 復帰";
    keys = "Super+Shift+O";
  }
  {
    section = "ウィンドウ・WS";
    label = "オーバーレイ Auto-fade（入力中自動くっきり）ON/OFF";
    keys = "Super+Ctrl+O";
  }
  {
    section = "ウィンドウ・WS";
    label = "アクティブウィンドウの半透明トグルのみ（IDE透過など）";
    keys = "Super+Alt+O";
  }
  {
    section = "ウィンドウ・WS";
    label = "半透明の不透明度 ±5%（オーバーレイ中は作業窓、無ければアクティブ窓）";
    keys = "Super+Alt+↑/↓ / Super+Alt+ホイール";
  }
  {
    section = "ウィンドウ・WS";
    label = "分割方向トグル / 疑似タイル (dwindle)";
    keys = "Super+B / Super+Alt+P";
  }
  {
    section = "ウィンドウ・WS";
    label = "グループ（タブ）切替 / タブ移動 / ロック";
    keys = "Super+G / Super+(Alt|Shift)+Tab / Super+Alt+G";
  }
  {
    section = "ウィンドウ・WS";
    label = "スクラッチパッド表示 / 退避 (special:magic)";
    keys = "Super+S / Super+Alt+S";
  }
  {
    section = "ウィンドウ・WS";
    label = "新しい空き WS へ移動 / ウィンドウ移動";
    keys = "Super+N / Super+Shift+N";
  }
  {
    section = "ウィンドウ・WS";
    label = "WS 切替 / ウィンドウ移動（1〜9, 0=10）";
    keys = "Super+1…0 / Super+Shift+1…0";
  }
  {
    section = "ウィンドウ・WS";
    label = "WS 10 TUI/CLI ダッシュボード起動（btop / OS詳細 / サービス / yazi / nmtui / shell）";
    keys = "Super+0";
    run = "ws10-dashboard";
    mode = "exec";
  }
  {
    section = "ウィンドウ・WS";
    label = "WS 10 ダッシュボードをリセット再展開";
    run = "ws10-dashboard --reset";
    mode = "exec";
  }
  {
    section = "ウィンドウ・WS";
    label = "マウス移動・リサイズ / WS スクロール";
    keys = "Super+左・右ドラッグ / Super+ホイール";
  }
  {
    section = "ウィンドウ・WS";
    label = "タッチパッド WS 切替";
    keys = "3本指 水平スワイプ";
  }
  {
    section = "ウィンドウ・WS";
    label = "注: Super+E は Yazi、Super+Shift+E は Nemo、外部リンクは Vivaldi へ自動フォーカス";
  }
  # スクショ・音量・輝度・履歴
  {
    section = "スクショ・音量・輝度";
    label = "スクショオーバーレイ（上部バー / 1:範囲 2:自由 3:窓 4:全画面 E:編集切替）";
    keys = "Super+Shift+S / Print / Shift+Print";
    run = "${lib.getExe screenshotBin} region";
    mode = "exec";
  }
  {
    section = "スクショ・音量・輝度";
    label = "ウィンドウ選択モードでスクショ開始";
    keys = "Super+Print";
    run = "${lib.getExe screenshotBin} window";
    mode = "exec";
  }
  {
    section = "スクショ・音量・輝度";
    label = "全画面 → 即クリップボードコピー";
    keys = "Ctrl+Print";
    run = "${lib.getExe screenshotBin} quick-full";
    mode = "exec";
  }
  {
    section = "スクショ・音量・輝度";
    label = "スクショメニュー（rofi）";
    run = "${lib.getExe screenshotBin} menu";
    mode = "exec";
  }
  {
    section = "スクショ・音量・輝度";
    label = "カラーピッカー（コピー）";
    keys = "Super+Shift+P";
    run = "${hyprpickerBin} -a";
    mode = "exec";
  }
  {
    section = "スクショ・音量・輝度";
    label = "クリップボード履歴（rofi / ランナー `>` でも可）";
    keys = "Super+V";
  }
  {
    section = "スクショ・音量・輝度";
    label = "±5%（音量は最大100%） / ミュート / 輝度";
    keys = "音量 / MicMute / 輝度キー";
  }
  {
    section = "スクショ・音量・輝度";
    label = "起動音メニュー（一覧・編集・ON/OFF・再生）";
    run = "startup-sound --menu";
    mode = "exec";
  }
  {
    section = "スクショ・音量・輝度";
    label = "起動音をランダム再生（テスト）";
    run = "startup-sound";
    mode = "exec";
  }
  {
    section = "スクショ・音量・輝度";
    label = "起動音 ON/OFF 切替";
    run = "startup-sound --toggle-and-notify";
    mode = "exec";
  }
  {
    section = "スクショ・音量・輝度";
    label = "起動音一覧 (CLI)";
    run = "startup-sound --list";
    mode = "term";
  }
  # 入力（Chromebook / VAIO）
  {
    section = inputSection;
    label = "IME オン/オフ（Meltype ⇔ 直接入力）";
    keys = "Win+Space / Ctrl+Super+Space";
  }
  {
    section = inputSection;
    label = "Meltype 内: 英数 ⇔ 日本語";
    keys = "半角/全角";
  }
  {
    section = inputSection;
    label = "注: Cursor=General（AppRules）。Code だと矢印で英数に戻る";
  }
  {
    section = inputSection;
    label = "注: rofi は AppRules _empty=OFF（Wayland program 空）+ wayland-layer=top";
  }
  {
    section = inputSection;
    label = "←↓↑→ ・ … など（Meltype 日本語入力時・ZSymbols）";
    keys = "zh/zj/zk/zl / z/ z.";
  }
  {
    section = inputSection;
    label = "ChatGPT で英語のまま戻らない → 再起動";
    keys = "ShareInputState + Meltype先頭";
  }
  {
    section = inputSection;
    label = "Cursor で Meltype → 終了して開き直す";
    keys = "Wayland IME フラグ";
  }
  {
    section = inputSection;
    label = "~/.local/share/Meltype";
    keys = "学習データ";
  }
  (
    if isChromebook then
      [
        {
          section = inputSection;
          label = "右クリック（Chromebook）";
          keys = "2本指タップ・押下";
        }
        {
          section = inputSection;
          label = "F1–F10（3つ目=セッション）";
          keys = "Search+最上段";
        }
        {
          section = inputSection;
          label = "手動 OOM（内蔵=C-A-Bksp）";
          keys = "Ctrl+Alt+Del";
        }
        {
          section = inputSection;
          label = "suspend / poweroff";
          keys = "電源 短/長押し";
        }
        {
          section = inputSection;
          label = "強制ログアウト / 再起動";
          keys = "電源+Back / +Refresh";
        }
      ]
    else
      [
        {
          section = inputSection;
          label = "右クリック（タッチパッド）";
          keys = "2本指タップ・押下";
        }
        {
          section = inputSection;
          label = "スクロール速度（タッチパッド）";
          keys = "scroll_factor 0.6";
        }
        {
          section = inputSection;
          label = "手動 OOM（C-A-Bksp も可）";
          keys = "Ctrl+Alt+Del";
        }
        {
          section = inputSection;
          label = "suspend / poweroff";
          keys = "電源 短/長押し";
        }
        {
          section = inputSection;
          label = "強制ログアウト / 再起動";
          keys = "電源+F1 / +F2";
        }
      ]
  )
  {
    section = inputSection;
    label = "Windows / Mac モード";
    keys = "ELECOM Fn+Q / Fn+W";
  }
  {
    section = inputSection;
    label = "注: ELECOM を Mac のままにすると Ctrl↔Win が入れ替わる";
  }
  # Yazi / Neovim
  {
    section = "Yazi / Neovim";
    label = "Yazi（Ghostty 内）";
    keys = "Super+E";
    run = yaziBin;
    mode = "term";
  }
  {
    section = "Yazi / Neovim";
    label = "Nemo（GUI ファイラー）";
    keys = "Super+Shift+E";
    run = nemoBin;
    mode = "exec";
  }
  {
    section = "Yazi / Neovim";
    label = "隠し表示 / spot / 開く";
    keys = ". / Tab / Enter";
  }
  {
    section = "Yazi / Neovim";
    label = "移動(カット) / コピー / 貼付 / 解除 / 選択";
    keys = "x / y / p(上書P) / X / Space";
  }
  {
    section = "Yazi / Neovim";
    label = "特定アプリで開く";
    keys = "O";
  }
  {
    section = "Yazi / Neovim";
    label = "パス / 親dir / 名前 コピー";
    keys = "cc / cd / cf";
  }
  {
    section = "Yazi / Neovim";
    label = "シェル / フィルタ / zoxide";
    keys = "; / : / f / z";
  }
  {
    section = "Yazi / Neovim";
    label = "パス指定移動（外部ドライブ: /run/media/$USER）";
    keys = "g Space";
  }
  {
    section = "Yazi / Neovim";
    label = "終了後その dir へ cd";
    keys = "y（bash）";
  }
  {
    section = "Yazi / Neovim";
    label = "nvim リーダー";
    keys = "Space";
  }
  {
    section = "Yazi / Neovim";
    label = "ツリー / ファイル / 全文検索";
    keys = "Space e / ff / sg";
  }
  {
    section = "Yazi / Neovim";
    label = "隠しファイル既定ON（切替: ツリー H / 検索 Alt-h）";
    keys = "H / Alt-h";
  }
  {
    section = "Yazi / Neovim";
    label = "定義 / 参照 / ホバー";
    keys = "gd / gr / K";
  }
  # Colorshell・日常
  {
    section = "Colorshell・日常";
    label = "サービス管理メニュー（T3 Code / UniClipboard / LAN Mouse / Taildrop / Cliphist / Tailscale / Restic）";
    run = lib.getExe servicesMenu;
    mode = "exec";
  }
  {
    section = "Colorshell・日常";
    label = "画面常時オン切替（Caps Lock・蓋閉じ処理継続・自動オフタイマー統合）";
    keys = "CapsLock / バークリック";
    run = lib.getExe toggleKeepScreenOn;
    mode = "exec";
  }
  {
    section = "Colorshell・日常";
    label = "btop";
    run = btopBin;
    mode = "term";
  }
  {
    section = "Colorshell・日常";
    label = "nmtui";
    run = nmtuiBin;
    mode = "term";
  }
  {
    section = "Colorshell・日常";
    label = "Chawan（端末ブラウザ: cha / mancha）";
    run = "cha";
    mode = "term";
  }
  {
    section = "Colorshell・日常";
    label = "日本語 TTY (kmscon) 切替 / GUI へ戻る";
    keys = "Ctrl+Alt+F2-F6 / Ctrl+Alt+F1";
  }
  {
    section = "Colorshell・日常";
    label = "NTP 時刻同期 (ntp-sync)";
    keys = "時計右クリック / Super+M";
    run = lib.getExe ntpSync;
    mode = "exec";
  }
  {
    section = "Colorshell・日常";
    label = "5分暗転 / 10分ロック(5秒猶予) / 15分消灯・ロック中45秒消灯 (hypridle)";
    keys = "無操作 / ロック中 Super+Esc で即消灯";
  }
  {
    section = "Colorshell・日常";
    label = "壁紙追加（即反映 / 同期）→ Super+W 切替";
    keys = "~/wallpapers/ / modules/home/desktop/wallpapers/";
  }
  # vaio only (modules/home/desktop/x-likes-wallpaper.nix). バーの X壁紙 ボタンも同じ toggle。
  (lib.optionals config.mitac.xLikesWallpaper.enable [
    {
      section = "Colorshell・日常";
      label = "X いいね壁紙: 今すぐ取得して反映";
      run = "x-likes-wallpaper sync";
      mode = "term";
    }
    {
      section = "Colorshell・日常";
      label = "X いいね壁紙: 次の 1 枚へ";
      run = "x-likes-wallpaper next";
      mode = "exec";
    }
    {
      section = "Colorshell・日常";
      label = "X いいね壁紙 ON/OFF（バーのボタンも同じ）";
      keys = "Super+Shift+W";
      run = "x-likes-wallpaper toggle";
      mode = "exec";
    }
  ])
  {
    section = "Colorshell・日常";
    label = "カーソル追加・変更（仮テスト: hyprctl setcursor）";
    keys = "modules/home/core/cursors/ + lib/theme.nix";
  }
  {
    section = "Colorshell・日常";
    label = "カーソル未反映 → 実体と hyprcursors/ を確認";
    keys = "hyprctl reload config-only + setcursor";
  }
  {
    section = "Colorshell・日常";
    label = "LAN 送受信 / キー表示";
    keys = "LocalSend / showmethekey";
  }
  {
    section = "Colorshell・日常";
    label = "AI（ランナーから起動）";
    keys = "ChatGPT / Grok";
  }
  {
    section = "Colorshell・日常";
    label = "Teams 等 PWA が開かない";
    keys = "古い /nix/store の Exec → vivaldi-pwa-desktop-fix";
  }
  {
    section = "Colorshell・日常";
    label = "Vivaldi PWA ショートカット修復";
    run = "vivaldi-pwa-desktop-fix";
    mode = "term";
  }
  {
    section = "Colorshell・日常";
    label = "Vivaldi 拡張が全部壊れている";
    keys = "Extensions 欠落 → Vivaldi終了後に vivaldi-extensions-repair";
  }
  {
    section = "Colorshell・日常";
    label = "Vivaldi 拡張を CRX キャッシュから復旧";
    run = "vivaldi-extensions-repair";
    mode = "term";
  }
  {
    section = "Colorshell・日常";
    label = "aria2c RPC 接続先 (Vivaldi 拡張)";
    keys = "http://127.0.0.1:6800/jsonrpc（トークン空）";
  }
  {
    section = "Colorshell・日常";
    label = "aria2c RPC 状態確認";
    run = "systemctl --user status aria2";
    mode = "term";
  }
  # Cursor 進捗（他アプリ使用中）
  {
    section = "Cursor 進捗";
    label = "完了・入力待ち → Colorshell 通知";
    keys = "Settings の通知";
  }
  {
    section = "Cursor 進捗";
    label = "Agents Window";
    keys = "パレット: Open Agents Window";
  }
  {
    section = "Cursor 進捗";
    label = "ブラウザ / スマホ PWA";
    keys = "cursor.com/agents";
  }
  {
    section = "Cursor 進捗";
    label = "実行中一覧（Slack）";
    keys = "@Cursor list my agents";
  }
  # NixOS
  {
    section = "NixOS";
    label = "更新チェック（Colorshell バー更新アイコン右クリック／6h 自動）";
    run = "flake-update-check";
    mode = "term";
  }
  {
    section = "NixOS";
    label = "MySettings 適用状態（稼働システムと現在のツリーを比較）";
    run = "my-settings-status";
    mode = "term";
  }
  {
    section = "NixOS";
    label = "全アプリ＋flake 入力更新（rebuild 選択付き）";
    run = "flake-update";
    mode = "term";
  }
  {
    section = "NixOS";
    label = "適用（sudo 後・nh のビルドツリー）";
    run = "rebuild";
    mode = "term";
  }
  {
    section = "NixOS";
    label = "適用（WSL リモートビルダー有効）";
    run = "rebuild --remote";
    mode = "term";
  }
  {
    section = "NixOS";
    label = "注: hiragino-otf / lolifox があるとき rebuild は --impure";
  }
  {
    section = "NixOS";
    label = "世代一覧";
    run = "generations";
    mode = "term";
  }
  {
    section = "NixOS";
    label = "壊れたとき → --rollback switch";
    run = "sudo nixos-rebuild --rollback switch";
    mode = "show";
  }
  {
    section = "NixOS";
    label = "時刻同期状態";
    run = "timedatectl status";
    mode = "term";
  }
  {
    section = "NixOS";
    label = "NTP 有効化（時計ずれ時）";
    run = "sudo timedatectl set-ntp true";
    mode = "show";
  }
  {
    section = "NixOS";
    label = "前回ブートの err ログ";
    run = "journalctl -b -1 -p err..alert --no-pager";
    mode = "term";
  }
  {
    section = "NixOS";
    label = "前回ブートの coredump";
    run = "coredumpctl -b -1 list";
    mode = "term";
  }
  # 開発
  {
    section = "開発";
    label = "OpenCode";
    run = "opencode";
    mode = "term";
  }
  {
    section = "開発";
    label = "Claude Code";
    run = "claude";
    mode = "term";
  }
  {
    section = "開発";
    label = "T3 Code Web UI / PWA (http://127.0.0.1:3773)";
    run = "t3code-open-web";
    mode = "exec";
  }
  {
    section = "開発";
    label = "T3 Code ペアリング URL / QR 発行 (t3 pair)";
    run = "t3 pair";
    mode = "term";
  }
  {
    section = "開発";
    label = "T3 Code リモート: http://<LAN-IP or Tailscale-IP>:3773（起動時自動起動: t3code.service）";
  }
  {
    section = "開発";
    label = "エージェントカード（実行中の模擬）";
    run = "agent-run-status mock running";
    mode = "exec";
  }
  {
    section = "開発";
    label = "エージェントカード（承認待ちの模擬）";
    run = "agent-run-status mock approval";
    mode = "exec";
  }
  {
    section = "開発";
    label = "エージェントカード（完了の模擬）";
    run = "agent-run-status mock done";
    mode = "exec";
  }
  {
    section = "開発";
    label = "エージェントカード（複数の模擬）";
    run = "agent-run-status mock multi";
    mode = "exec";
  }
  {
    section = "開発";
    label = "模擬カードを消す";
    run = "agent-run-status mock clear";
    mode = "exec";
  }
  {
    section = "開発";
    label = "模擬中に本接続が上書きするときは systemctl --user stop agent-run-status（戻すときは start）";
  }
  {
    section = "開発";
    label = "Hermes";
    run = "hermes";
    mode = "term";
  }
  {
    section = "開発";
    label = "Hermes 初回セットアップ";
    run = "hermes setup";
    mode = "term";
  }
  {
    section = "開発";
    label = "Hermes ACP 確認";
    run = "hermes acp --check";
    mode = "term";
  }
  {
    section = "開発";
    label = "Antigravity";
    run = "agy";
    mode = "term";
  }
  {
    section = "開発";
    label = "Antigravity（全許可）";
    run = "agy --dangerously-skip-permissions";
    mode = "term";
  }
  {
    section = "開発";
    label = "Local LLM WebUI（Qwen3.5-4B）";
    run = "local-llm web";
    mode = "exec";
  }
  {
    section = "開発";
    label = "Local LLM 対話チャット（Qwen3.5-4B）";
    run = "local-llm chat";
    mode = "term";
  }
  {
    section = "開発";
    label = "Local LLM 状態確認（API URL・RSS）";
    run = "local-llm status";
    mode = "term";
  }
  {
    section = "開発";
    label = "Local LLM サーバー停止（RAM解放）";
    run = "local-llm stop";
    mode = "term";
  }
  {
    section = "開発";
    label = "dsh-TUI（dsh-tui / dst）";
    run = "dsh-tui";
    mode = "term";
  }
  {
    section = "開発";
    label = "dsh-TUI 診断（doctor）";
    run = "dsh-tui doctor";
    mode = "term";
  }
  {
    section = "開発";
    label = "dsh-TUI 更新＋日本語化";
    run = "npm i -g @deepseek-ai/dsh @deepseek-harness-tui/dsh-tui && dsh-ja-patch";
    mode = "term";
  }
  {
    section = "開発";
    label = "pnpm / node";
    run = "pnpm --version; node --version";
    mode = "term";
  }
  {
    section = "開発";
    label = "Typst コンパイル（PDF）";
    run = "typst compile main.typ";
    mode = "term";
  }
  {
    section = "開発";
    label = "Typst 監視コンパイル";
    run = "typst watch main.typ";
    mode = "term";
  }
  {
    section = "開発";
    label = "Cursor: Tinymist プレビュー";
    keys = "コマンドパレット → Typst Preview";
  }
  {
    section = "開発";
    label = "一時停止 → バックグラウンド";
    keys = "Ctrl+Z → bg";
  }
  {
    section = "開発";
    label = "ジョブ一覧 / 前面復帰";
    run = "jobs; fg  # または fg %1";
    mode = "show";
  }
  {
    section = "開発";
    label = "ジョブ kill";
    run = "kill %1  # 強制: kill -9 %1";
    mode = "show";
  }
  {
    section = "開発";
    label = "シェル履歴検索（Atuin・連打で絞込切替）";
    keys = "Ctrl+R";
  }
  {
    section = "開発";
    label = "シェル履歴統計（Atuin）";
    run = "atuin stats";
    mode = "term";
  }
  {
    section = "開発";
    label = "直前のコマンドを sudo 付きで再実行（権限エラー時）";
    run = "sudo !!  # bash の履歴展開 !! = 直前のコマンド";
    mode = "show";
  }
  # ディスク容量
  {
    section = "ディスク容量";
    label = "df / lsblk";
    run = "df -hT /; lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "外部ドライブをマウント / 解除（udisksctl）";
    run = "udisksctl mount -b /dev/sdX1  # 解除: udisksctl unmount -b /dev/sdX1";
    mode = "show";
  }
  {
    section = "ディスク容量";
    label = "disktui（パーティション管理 TUI）";
    run = "disktui";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "du home top";
    run = "du -xh --max-depth=1 ~ | sort -hr | head";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "ユーザーGC（sudo不要・死んだパス）";
    run = "nix-collect-garbage";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "旧世代削除＋GC（危険）";
    run = "sudo nix-collect-garbage -d";
    mode = "show";
  }
  {
    section = "ディスク容量";
    label = "ストア重複をハードリンク最適化";
    run = "sudo nix store optimise";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "ログ使用量（上限1G）";
    run = "journalctl --disk-usage";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "journal を 200M に真空";
    run = "sudo journalctl --vacuum-size=200M";
    mode = "show";
  }
  {
    section = "ディスク容量";
    label = "/tmp remotion 残骸削除";
    run = "rm -rf /tmp/remotion-* /tmp/react-motion-render* && df -h /";
    mode = "show";
  }
  {
    section = "ディスク容量";
    label = "Downloads .tmp 残骸確認";
    run = "du -sh ~/Downloads/.tmp_* 2>/dev/null; ls -la ~/Downloads/.tmp_* 2>/dev/null";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "restic-bak 残骸確認（復元済みなら削除可）";
    run = "du -sh ~/restic-bak; du -xh --max-depth=2 ~/restic-bak | sort -hr | head";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "ゴミ箱を空にする";
    run = "find ~/.local/share/Trash/files ~/.local/share/Trash/info -mindepth 1 -delete; rm -rf ~/.local/share/Trash/info && mkdir -p ~/.local/share/Trash/files ~/.local/share/Trash/info; du -sh ~/.local/share/Trash";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "PIO download cache 削除";
    run = "rm -rf ~/.local/share/platformio/.cache && du -sh ~/.local/share/platformio";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "npm npx キャッシュ削除";
    run = "rm -rf ~/.cache/npm/_npx && du -sh ~/.cache/npm";
    mode = "term";
  }
  {
    section = "ディスク容量";
    label = "PIO 版付き toolchain 重複削除";
    run = "rm -rf ~/.local/share/platformio/packages/toolchain-*@* && ls -d ~/.local/share/platformio/packages/toolchain-*";
    mode = "show";
  }
  {
    section = "ディスク容量";
    label = "Cursor agent 旧 versions 削除（最新以外）";
    run = "d=~/.config/Cursor/User/globalStorage/anysphere.cursor-agent-worker/agent-cli/.local/share/cursor-agent/versions; keep=$(ls -1 \"$d\" | sort | tail -1); for x in \"$d\"/*; do [ \"$(basename \"$x\")\" = \"$keep\" ] || rm -rf \"$x\"; done; rm -rf ~/.local/share/cursor-agent/versions/*; ls \"$d\"";
    mode = "show";
  }
  (lib.optionals isChromebook [
    {
      section = "ディスク容量";
      label = "注: ChromeOS残骸(p1/p3/p5)は root の前。拡大は LiveUSB";
    }
  ])
  # ネット・BT・WARP
  {
    section = "ネット・BT・WARP";
    label = "Wi-Fi 設定（nmtui）";
    run = nmtuiBin;
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "SSID一覧";
    run = "nmcli device wifi list";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "SSID接続（保存済み）";
    run = "nmcli connection up id 'SSID'";
    mode = "show";
  }
  {
    section = "ネット・BT・WARP";
    label = "SSID接続（新規・PSK）";
    run = "nmcli device wifi connect 'SSID' password 'PASSWORD'";
    mode = "show";
  }
  {
    section = "ネット・BT・WARP";
    label = "隠しSSID接続（PSK）";
    run = "nmcli connection add type wifi con-name 'SSID' ssid 'SSID' wifi.hidden yes wifi-sec.key-mgmt wpa-psk wifi-sec.psk 'PASSWORD' && nmcli connection up 'SSID'";
    mode = "show";
  }
  {
    section = "ネット・BT・WARP";
    label = "注: 隠しSSIDは nmtui → Edit → Add → Wi-Fi → SSID手入力 → Hidden: Yes";
  }
  {
    section = "ネット・BT・WARP";
    label = "学校Wi-Fi: Hazamaru AP-{E,tr,U,Ryo} / eduroam（PEAP・同一PW）";
  }
  {
    section = "ネット・BT・WARP";
    label = "学校Wi-Fi 再作成（AP-EのPW流用）";
    run = "PASS=$(nmcli -s -g 802-1x.password connection show 'Hazamaru AP-E'); for n in 'Hazamaru AP-tr' 'Hazamaru AP-U' 'Hazamaru AP-Ryo'; do nmcli connection add type wifi con-name \"$n\" ifname '*' ssid \"$n\" wifi-sec.key-mgmt wpa-eap 802-1x.eap peap 802-1x.phase2-auth mschapv2 802-1x.identity s24184 802-1x.password \"$PASS\" || true; done; nmcli connection add type wifi con-name eduroam ifname '*' ssid eduroam wifi-sec.key-mgmt wpa-eap 802-1x.eap peap 802-1x.phase2-auth mschapv2 802-1x.identity s24184@tokyo-ct.ac.jp 802-1x.password \"$PASS\" || true; unset PASS";
    mode = "show";
  }
  {
    section = "ネット・BT・WARP";
    label = "PC を起動（Wake-on-LAN）";
    run = "wake-pc";
    mode = "exec";
  }
  {
    section = "ネット・BT・WARP";
    label = "全 IF の IP";
    run = "ip -br addr";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "モバイルホットスポット ON/OFF 切替";
    run = "${lib.getExe config.mitac.hotspot.package} toggle";
    mode = "exec";
  }
  {
    section = "ネット・BT・WARP";
    label = "モバイルホットスポット状態・接続一覧";
    run = "${lib.getExe config.mitac.hotspot.package} status";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "モバイルホットスポット QRコード表示";
    run = "${lib.getExe config.mitac.hotspot.package} qr";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "モバイルホットスポット SSID/PW 変更";
    run = "hotspot config --ssid 'SSID' --password 'PASSWORD'";
    mode = "show";
  }
  {
    section = "ネット・BT・WARP";
    label = "LTE モデム状態（SIM/電波）";
    run = "mmcli -L && mmcli -m 0";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "povo Data Oasis / データ管理 (UI)";
    run = "povo-oasis web";
    mode = "exec";
  }
  {
    section = "ネット・BT・WARP";
    label = "povo 残データ / Oasis 状態 (CLI)";
    run = "povo-oasis status";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "povo Data Oasis 取得 (保存座標)";
    run = "povo-oasis claim";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "warp-cli connect";
    run = "warp-cli --accept-tos connect";
    mode = "exec";
  }
  {
    section = "ネット・BT・WARP";
    label = "warp-cli disconnect";
    run = "warp-cli --accept-tos disconnect";
    mode = "exec";
  }
  {
    section = "ネット・BT・WARP";
    label = "warp-cli status";
    run = "warp-cli --accept-tos status";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "WARP トンネル統計 (MASQUE/QUIC・ロス)";
    run = "warp-cli --accept-tos tunnel stats";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "WARP モバイル自動切替ログ";
    run = "journalctl -t warp-mobile-auto -n 30 --no-pager";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "LTE 自動切替ログ (vaio)";
    run = "journalctl -t lte-auto-switch -n 30 --no-pager";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "bluetoothctl";
    run = "bluetoothctl";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "注: BT 音声は接続後 出力シンク選択が要ることあり";
  }
  {
    section = "ネット・BT・WARP";
    label = "Parsec（通常）";
    run = "parsec";
    mode = "exec";
  }
  {
    section = "ネット・BT・WARP";
    label = "Parsec via Tailscale（WARP 切＋ping）";
    run = "parsec-ts";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "ts-home-routes on（外出時だけ）";
    run = "ts-home-routes on";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "ts-home-routes off（帰宅後）";
    run = "ts-home-routes off";
    mode = "term";
  }
  {
    section = "ネット・BT・WARP";
    label = "注: Parsec -6023 → ホスト config に app_custom_address=100.102.102.53。自宅では accept-routes 禁止";
  }
  {
    section = "ネット・BT・WARP";
    label = "RTSP 再生（mpv・低遅延+TCP）";
    run = "mpv --profile=low-latency --demuxer-lavf-o=rtsp_transport=tcp 'rtsp://user:pass@host:554/path'";
    mode = "show";
  }
  {
    section = "ネット・BT・WARP";
    label = "RTSP 診断（ffplay・TCP）";
    run = "ffplay -rtsp_transport tcp 'rtsp://user:pass@host:554/path'";
    mode = "show";
  }
  {
    section = "ネット・BT・WARP";
    label = "RTSP 録画 TCP（ffmpeg・copy）";
    run = "ffmpeg -rtsp_transport tcp -i 'rtsp://user:pass@host:554/path' -c copy ~/Videos/rtsp-$(date +%Y%m%d-%H%M%S).mkv";
    mode = "show";
  }
  {
    section = "ネット・BT・WARP";
    label = "IP Webcam 録画 UDP（genpts・copy）";
    run = "ffmpeg -rtsp_transport udp -fflags +genpts -i 'rtsp://172.29.33.7:8080/h264_ulaw.sdp' -c copy -avoid_negative_ts make_zero ~/Videos/ipcam-$(date +%Y%m%d-%H%M%S).mkv";
    mode = "show";
  }
  {
    section = "ネット・BT・WARP";
    label = "IP Webcam 録画 UDP（バッファ大・遅延OK）";
    run = "ffmpeg -rtsp_transport udp -fflags +genpts -max_delay 5000000 -reorder_queue_size 10000 -buffer_size 16M -i 'rtsp://172.29.33.7:8080/h264_ulaw.sdp' -c copy -avoid_negative_ts make_zero ~/Videos/ipcam-$(date +%Y%m%d-%H%M%S).mkv";
    mode = "show";
  }
  {
    section = "ネット・BT・WARP";
    label = "注: バッファは遅延・並べ替え向け。本当に落ちた RTP は復元不可 → 解像度↓/同一LAN/TCP";
  }
  # 3D印刷
  {
    section = "3D印刷";
    label = "Orca Slicer";
    run = "orca-slicer";
    mode = "exec";
  }
  # Windows / Chromebook 連携
  {
    section = "端末連携";
    label = "lan-mouse GUI（先に stop daemon）";
    run = "lan-mouse";
    mode = "exec";
  }
  {
    section = "端末連携";
    label = "lan-mouse クライアント一覧";
    run = "lan-mouse cli list";
    mode = "term";
  }
  {
    section = "端末連携";
    label = "stop lan-mouse";
    run = "systemctl --user stop lan-mouse";
    mode = "exec";
  }
  {
    section = "端末連携";
    label = "start lan-mouse";
    run = "systemctl --user start lan-mouse";
    mode = "exec";
  }
  {
    section = "端末連携";
    label = "uniclipboard GUI";
    run = "uniclipboard";
    mode = "exec";
  }
  {
    section = "端末連携";
    label = "restart uniclipd";
    run = "systemctl --user restart uniclipd";
    mode = "exec";
  }
  {
    section = "端末連携";
    label = "注: vaio 左端 → chromebook (解除 Ctrl+Shift+Super+Alt)";
  }
  {
    section = "端末連携";
    label = "注: uniclip は --user。再起動後は GUI も開き直す";
  }
  {
    section = "端末連携";
    label = "注: 起動失敗(1223)→ seahorse で鍵環解錠。版上げは flake";
  }
  # バックアップ
  {
    section = "バックアップ";
    label = "backup（使い方）";
    run = "backup";
    mode = "term";
  }
  {
    section = "バックアップ";
    label = "backup run";
    run = "backup run";
    mode = "term";
  }
  {
    section = "バックアップ";
    label = "backup log";
    run = "backup log";
    mode = "term";
  }
  {
    section = "バックアップ";
    label = "backup status（状態・容量・直近詳細）";
    run = "backup status";
    mode = "term";
  }
  {
    section = "バックアップ";
    label = "backup status --full（systemd 詳細・ログ）";
    run = "backup status --full";
    mode = "term";
  }
  {
    section = "バックアップ";
    label = "backup forget --prune --dry-run（削除対象の確認）";
    run = "backup forget --keep-last 3 --prune --dry-run";
    mode = "term";
  }
  {
    section = "バックアップ";
    label = "backup forget <ID> --prune（削除・危険）";
    run = "backup forget <ID> --prune";
    mode = "show";
  }
  {
    section = "バックアップ";
    label = "backup prune（未使用データの回収・危険）";
    run = "backup prune";
    mode = "show";
  }
  {
    section = "バックアップ";
    label = "backup snapshots";
    run = "backup snapshots";
    mode = "term";
  }
  {
    section = "バックアップ";
    label = "backup find <名前>（スナップショット内を検索）";
    run = "backup find <名前>";
    mode = "show";
  }
  {
    section = "バックアップ";
    label = "backup dump latest <パス> | less（DL せず標準出力で確認）";
    run = "backup dump latest /home/mitac/<パス> | less";
    mode = "show";
  }
  {
    section = "バックアップ";
    label = "backup mount /tmp/restic-mnt（仮想マウント・Ctrl+C で解除）";
    run = "mkdir -p /tmp/restic-mnt && backup mount /tmp/restic-mnt";
    mode = "show";
  }
  {
    section = "バックアップ";
    label = "backup restore … --target /tmp/restore（必須・危険）";
    run = "backup restore … --target /tmp/restore";
    mode = "show";
  }
  {
    section = "バックアップ";
    label = "次回起動時フル復元を予約（nixos-rebuild boot 込み・--no-rebuild/--reboot 可）";
    run = "backup full-restore";
    mode = "show";
  }
  {
    section = "バックアップ";
    label = "次回起動時フル復元の予約状態確認";
    run = "backup full-restore --status";
    mode = "term";
  }
  {
    section = "バックアップ";
    label = "次回起動時フル復元の予約キャンセル";
    run = "backup full-restore --cancel";
    mode = "show";
  }
  {
    section = "バックアップ";
    label = "全体復元（即時上書き・初回環境用・要注意）";
    run = "cd ~/MySettings && ./scripts/restore-on-nixos.sh";
    mode = "show";
  }
  {
    section = "バックアップ";
    label = "別端末から新端末復元（--from --new-device、nixos-rebuild boot 込み）";
    run = "backup full-restore --from vaio --new-device";
    mode = "show";
  }
  {
    section = "バックアップ";
    label = "backup reconnect";
    run = "backup reconnect";
    mode = "term";
  }
  {
    section = "バックアップ";
    label = "backup about";
    run = "backup about";
    mode = "term";
  }
  {
    section = "バックアップ";
    label = "注: --target なしは /home/mitac を上書き（危険）";
  }
  {
    section = "バックアップ";
    label = "注: 削除はスナップショット単位。forget は --prune で容量回収";
  }
  {
    section = "バックアップ";
    label = "注: リポジトリは端末別 (<host>-home)。他参照は RESTIC_REPOSITORY=…";
  }
  {
    section = "バックアップ";
    label = "注: 素の rclone は設定未読。RCLONE_CONFIG に agenix の一時コピーが必要";
  }
  {
    section = "バックアップ";
    label = "注: --new-device は既存 ~/MySettings 保持＆端末ID/認証を再サインイン化";
  }
  {
    section = "バックアップ";
    label = "注: rclone / restic / Wi-Fi / Tailscale は agenix 一元管理（backup / rebuild とも rbw 解錠不要）";
  }
  # シークレット（Bitwarden × agenix）
  {
    section = "シークレット";
    label = "secrets status（鍵・/run/agenix 状態）";
    run = "secrets status";
    mode = "term";
  }
  {
    section = "シークレット";
    label = "secrets check --decrypt（暗号・復号検証）";
    run = "secrets check --decrypt";
    mode = "term";
  }
  {
    section = "シークレット";
    label = "secrets edit user-env（API キー・環境変数）";
    run = "secrets edit user-env";
    mode = "term";
  }
  {
    section = "シークレット";
    label = "secrets import（既存認証を一括暗号化）";
    run = "secrets import";
    mode = "show";
  }
  {
    section = "シークレット";
    label = "更新: rclone 手動再取込（通常は backup reconnect が自動反映）";
    run = "secrets import-rclone && rebuild";
    mode = "term";
  }
  {
    section = "シークレット";
    label = "更新: Wi-Fi / gh / SSH 再取込";
    run = "secrets import-wifi";
    mode = "term";
  }
  {
    section = "シークレット";
    label = "Wi-Fi を agenix へマージ同期（nmcli 後など）";
    run = "secrets sync-wifi";
    mode = "term";
  }
  {
    section = "シークレット";
    label = "secrets bootstrap（新端末へ Bitwarden 鍵導入）";
    run = "secrets bootstrap";
    mode = "show";
  }
  {
    section = "シークレット";
    label = "注: 日常は nmcli/nmtui の Wi-Fi 変更も自動同期。その他変更時のみ import-* → git add → rebuild";
  }
  {
    section = "シークレット";
    label = "注: 共通鍵は Bitwarden (agenix-master-key) + /etc/agenix/master.key";
  }
  # 電源（Chromebook: 電源・Type-C / VAIO: 電源・省電力）
  {
    section = powerSection;
    label = "画面常時オン (Capsomnia) メニュー（Caps Lock 切替・蓋閉じ処理継続・タイマー）";
    keys = "CapsLock / Super+Alt+C";
    run = "${capsomniaPkg}/bin/capsomnia-menu";
    mode = "exec";
  }
  {
    section = powerSection;
    label = "画面常時オン (Capsomnia) 詳細設定（蓋閉じ維持・自動ロック・テザリング維持・自動オフ）";
    run = "${capsomniaPkg}/bin/capsomnia-settings";
    mode = "exec";
  }
  {
    section = powerSection;
    label = "省電力モード ON/OFF 切替（CPU・描画・輝度・BT・裏方サービス）";
    run = "${lib.getExe config.mitac.scripts.powerSave} toggle";
    mode = "exec";
  }
  {
    section = powerSection;
    label = "パフォーマンスモード ON/OFF 切替（CPU/iGPU RP0/カーネル最適化・描画軽量化・裏方停止）";
    run = "${lib.getExe config.mitac.scripts.powerSave} perf toggle";
    mode = "exec";
  }
  {
    section = powerSection;
    label = "ゲーム最適起動ラッパー（FSR 720p→1080p + GameMode + 自動PERF切替）";
    run = "power-save run --fsr 720p --fps 45 -- <command>";
    mode = "show";
  }
  {
    section = powerSection;
    label = "省電力モード状態確認";
    run = "${lib.getExe config.mitac.scripts.powerSave} status";
    mode = "term";
  }
  {
    section = powerSection;
    label = "輝度 40%（消費の主因を下げる）";
    run = "${brightnessctl} set 40%";
    mode = "exec";
  }
  {
    section = powerSection;
    label = "バッテリー状態（電圧・健康度・W・残り）";
    run = "for b in /sys/class/power_supply/BAT*; do [ -d \"$b\" ] || continue; st=$(cat \"$b/status\"); cap=$(cat \"$b/capacity\"); vn=$(cat \"$b/voltage_now\"); if [ -r \"$b/energy_now\" ]; then en=$(cat \"$b/energy_now\"); ef=$(cat \"$b/energy_full\"); ed=$(cat \"$b/energy_full_design\"); pw=$(cat \"$b/power_now\"); awk -v nm=\"$(basename \"$b\")\" -v st=\"$st\" -v cap=\"$cap\" -v vn=\"$vn\" -v en=\"$en\" -v ef=\"$ef\" -v ed=\"$ed\" -v pw=\"$pw\" 'BEGIN{printf \"%s %s %s%%  V=%.2fV  now=%.2fWh full=%.2fWh design=%.2fWh health=%.0f%%  %.2fW  ETA=%.1fh\\n\", nm,st,cap,vn/1e6,en/1e6,ef/1e6,ed/1e6,(ed>0?100*ef/ed:0),pw/1e6,(pw>0?en/pw:0)}'; elif [ -r \"$b/charge_now\" ]; then cn=$(cat \"$b/charge_now\"); cf=$(cat \"$b/charge_full\"); cd=$(cat \"$b/charge_full_design\"); cw=$(cat \"$b/current_now\"); awk -v nm=\"$(basename \"$b\")\" -v st=\"$st\" -v cap=\"$cap\" -v vn=\"$vn\" -v cn=\"$cn\" -v cf=\"$cf\" -v cd=\"$cd\" -v cw=\"$cw\" 'BEGIN{if(cw<0)cw=-cw; pw=(vn/1e6)*(cw/1e6); en=(vn/1e6)*(cn/1e6); printf \"%s %s %s%%  V=%.2fV  now=%.2fAh full=%.2fAh design=%.2fAh health=%.0f%%  %.2fW  ETA=%.1fh\\n\", nm,st,cap,vn/1e6,cn/1e6,cf/1e6,cd/1e6,(cd>0?100*cf/cd:0),pw,(pw>0?en/pw:0)}'; fi; done";
    mode = "term";
  }
  {
    section = powerSection;
    label = "CPU消費プロセス上位";
    run = "ps -eo pcpu,pmem,rss,comm --sort=-pcpu | head -25";
    mode = "term";
  }
  {
    section = powerSection;
    label = "iowait / 負荷（vmstat）";
    run = "vmstat 1 5";
    mode = "term";
  }
  {
    section = powerSection;
    label = "iowait を CPU 別に見る";
    run = "nix run nixpkgs#sysstat -- mpstat -P ALL 1 5";
    mode = "term";
  }
  {
    section = powerSection;
    label = "NVMe/zram の待ち（iostat）";
    run = "nix run nixpkgs#sysstat -- iostat -xz -p ALL 1 5";
    mode = "term";
  }
  {
    section = powerSection;
    label = "注: 偽 iowait → i915_flip 張り付き。boot: i915.enable_psr=0 enable_dc=0";
  }
  {
    section = powerSection;
    label = "注: BAT capacity=0 なのに稼働＝ゲージ異常。満充電→空→満充電で較正";
  }
  {
    section = powerSection;
    label = "warp disconnect";
    run = "warp-cli --accept-tos disconnect";
    mode = "exec";
  }
  {
    section = powerSection;
    label = "bt power off";
    run = "bluetoothctl power off";
    mode = "exec";
  }
  (lib.optionals isChromebook [
    {
      section = powerSection;
      label = "受電優先を再適用";
      run = "sudo chromebook-typec-prefer-sink";
      mode = "show";
    }
    {
      section = powerSection;
      label = "充電不可時: 抜く→mask→FORCE_SINK→挿す";
    }
  ])
  # 周辺
  {
    section = "周辺";
    label = "RedMagic 接続・温度・LLM 状態 (phone status)";
    run = "phone status";
    mode = "term";
  }
  {
    section = "周辺";
    label = "RedMagic ゲーム起動 (120fps / UHID)";
    run = "phone game";
    mode = "exec";
  }
  {
    section = "周辺";
    label = "RedMagic ゲームパッド専用起動 (仮想/物理パッド)";
    run = "phone game --gamepad-only";
    mode = "exec";
  }
  {
    section = "周辺";
    label = "RedMagic 仮想ディスプレイ (重いブラウザ/アプリ)";
    run = "phone app";
    mode = "exec";
  }
  {
    section = "周辺";
    label = "RedMagic Termux SSH (USB優先/Tailscale)";
    run = "phone ssh";
    mode = "term";
  }
  {
    section = "周辺";
    label = "RedMagic LLM 起動 (local-llm 自動連携)";
    run = "phone llm start";
    mode = "term";
  }
  {
    section = "周辺";
    label = "仮想ゲームパッド設定 (input-remapper)";
    run = "phone remapper";
    mode = "exec";
  }
  {
    section = "周辺";
    label = "QtScrcpy";
    run = "QtScrcpy";
    mode = "exec";
  }
  {
    section = "周辺";
    label = "adb devices";
    run = "adb devices";
    mode = "term";
  }
  {
    section = "周辺";
    label = "ESP32 /dev/ttyUSB0（CH340・dialout 要）";
    keys = "/dev/ttyUSB0";
  }
  {
    section = "周辺";
    label = "arduino-cli compile|upload";
    run = "arduino-cli compile -b esp32:esp32:esp32";
    mode = "show";
  }
  {
    section = "周辺";
    label = "JQuake 表示 (jquake-open)";
    run = "${lib.getExe jquakeOpen}";
    mode = "exec";
  }
  {
    section = "周辺";
    label = "JQuake 表示/非表示トグル (jquake-toggle)";
    run = "${lib.getExe jquakeToggle}";
    mode = "exec";
  }
  {
    section = "周辺";
    label = "JQuake 管理メニュー (jquake-menu)";
    run = "${lib.getExe jquakeMenu}";
    mode = "exec";
  }
  {
    section = "周辺";
    label = "JQuake 状態（systemd）";
    run = "systemctl --user status jquake stalonetray-jquake jquake-hypr-alert";
    mode = "term";
  }
  {
    section = "周辺";
    label = "警報時は hyprlock 解除→全WS追従(pin)で前面化・最大化（緊急）";
  }
  {
    section = "周辺";
    label = "Grok Bot 表示/非表示トグル (special:grokbot)";
    run = "${hyprctlBin} dispatch 'hl.dsp.workspace.toggle_special(\"grokbot\")'";
    mode = "exec";
  }
  {
    section = "周辺";
    label = "Grok Bot サービス状態（systemd）";
    run = "systemctl --user status grok-bot";
    mode = "term";
  }
  {
    section = "周辺";
    label = "Grok Bot サービス停止（常駐ごと終了）";
    run = "systemctl --user stop grok-bot";
    mode = "exec";
  }
  {
    section = "周辺";
    label = "Grok Bot サービス開始/再起動";
    run = "systemctl --user restart grok-bot";
    mode = "exec";
  }
  # コンテナ
  {
    section = "コンテナ";
    label = "Podman コンテナ一覧";
    run = "podman ps -a";
    mode = "term";
  }
  {
    section = "コンテナ";
    label = "Kali 使い捨てコンテナ起動（Podman）";
    run = "podman run --rm -it docker.io/kalilinux/kali-rolling bash";
    mode = "show";
  }
  {
    section = "コンテナ";
    label = "Distrobox 一覧";
    run = "distrobox list";
    mode = "term";
  }
  {
    section = "コンテナ";
    label = "Distrobox Kali 作成";
    run = "distrobox create --name kali --image docker.io/kalilinux/kali-rolling";
    mode = "show";
  }
  {
    section = "コンテナ";
    label = "Distrobox Kali に入る";
    run = "distrobox enter kali";
    mode = "term";
  }
]
