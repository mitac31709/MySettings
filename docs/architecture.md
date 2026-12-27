# 構成と設計方針

このリポジトリには 2 つの flake があります。

- ルートの `flake.nix`: デスクトップのホスト（vaio、chromebook）。Home Manager を含む。
- `servers/flake.nix`: ヘッドレスのサーバー（gmktek、raspberrypi）。

## ツリー

```
flake.nix                    デスクトップ用 flake。hosts/ の下のディレクトリを自動でホストにする
overlays/default.nix         pkgs/ の自作パッケージ、.deb、nixpkgs の上書き
hosts/<name>/                ホスト 1 台 = default.nix + hardware-configuration.nix
modules/
  nixos/
    core/                    どのデスクトップにも入る土台（nix 設定、secrets、backup、remote-builder、nix-ld、release、features）
    desktop/                 Hyprland・COSMIC・greetd・console-gui・portal
    laptop/                  電源、入力、グラフィック、capsomnia
    hardware/<機種>/         vaio、chromebook それぞれの固有設定
    profiles/workstation.nix core + desktop + laptop + backup などをまとめたプロファイル
  home/                      Home Manager（mitac）
    default.nix              読み込みの一覧（順番は変えない）
    core/                    シェル、CLI、Neovim、secrets、flake-tools
    desktop/                 Hyprland のセッション、壁紙、起動音、クリップボード、端末間共有
    apps/                    個別の GUI アプリ（Meltype、JQuake、Vivaldi、活動記録）
    agents/                  AI エージェントのツール（Cursor、Grok Bot、T3 Code、OpenClaw、local LLM、skills）
pkgs/                        自作パッケージ
lib/                         テーマ、マシンごとのパス、lan-mouse の定義
secrets/                     デスクトップ用の agenix の暗号文
scripts/                     flake-update、my-settings-status、restore、secrets-tool、eval-hosts
servers/
  flake.nix                  サーバー用 flake
  hosts/{gmktek,raspberrypi}/
  modules/
    common.nix               両サーバー共通（タイムゾーン、nix の GC と最適化、zram、rebuild の別名）
    features.nix             サーバーの機能スイッチ（mitac.server.features.*）
    gmktek/                  default.nix（サービス）、base.nix、network.nix、containers.nix、backup.nix、secrets.nix、release.nix
    raspberrypi/             freeap、lecture、campus-apload、monitoring、shimesaba、backup、network、users、secrets
  secrets/                   サーバー用の agenix の暗号文
```

## 層の考え方

1. **ホスト**（`hosts/<name>/`）は、ハードウェア設定、プロファイル、機種のモジュールを読むだけにする。
2. **プロファイル**（`modules/nixos/profiles/`）は、役割（ノート PC のワークステーションなど）の組み合わせ。
3. **役割のモジュール**（`core`、`desktop`、`laptop`）は、そのまま全ホストで同じ中身になる。
4. **機能スイッチ**（`mitac.features.*`、`mitac.server.features.*`）は、ホストごとに外したい部分を切り替える。既定はすべて true。

## 足し方

- **デスクトップのホストを足す**: `hosts/<name>/default.nix` と `hardware-configuration.nix` を作り、
  `../../modules/nixos/profiles/workstation.nix` と（あれば）`../../modules/nixos/hardware/<name>` を読む。
  flake.nix は書き換えなくてよい（`hosts/` を自動で見つける）。
- **機種固有の設定を足す**: `modules/nixos/hardware/<name>/default.nix`。
- **任意の機能を足す**: モジュールの本体を `lib.mkIf config.mitac.features.<名前> { ... }` で包み、
  `modules/nixos/core/features.nix` にスイッチを 1 行足す（Home Manager 側は `osConfig.mitac.features.<名前>`）。
- **サーバーのサービスを足す**: `servers/modules/<host>/<service>.nix` を作って、その host の `default.nix` の imports に足す。
  外せるようにするなら `servers/modules/features.nix` にスイッチを足す。

## 確認のしかた

`scripts/eval-hosts.sh` は、ビルドせずに全ホストの toplevel の `.drv` を出します。
変更の前後で出力を比べ、同じなら生成されるシステムは同じです。違うホストは
`nix run nixpkgs#nix-diff -- 前.drv 後.drv` で理由を確かめます。

## 決めたこと

- **サーバーの flake は分けたまま安定版を追う。** ルートの nixpkgs（`nixos-unstable`）と、サーバーの nixpkgs
  （gmktek は安定版 `nixos-26.11`、Pi は `nixos-raspberrypi` が固定する安定版系）は役割と更新頻度が違う。
  分けておけば、サーバーはデスクトップの更新に巻き込まれず安定運用できる。
  rebuild のコマンドも今のまま（`servers#gmktek`、`servers#raspberrypi`）。
- **Home Manager の読み込み順は変えない。** リスト型のオプションは読み込み順に並ぶので、順番を変えると生成物が変わる。
- **デスクトップの自動アップグレード（`my-settings-auto-upgrade`）を有効化する（`mitac.features.autoUpgrade`）。**
  AC 電源接続時・`main` ブランチがクリーンなときのみ低優先度で `mitac` として `flake-update` を実行し、
  差分があればローカルコミット（`chore(flake): auto-update`、push なし）したうえで `nixos-rebuild boot` を実行する。
  作業中のセッションは切らず次回起動時に反映し、ビルド失敗時は自動コミットを巻き戻す。
- **raspberrypi（2026-12-05 の判断）:**
  - `mitac.server.features.shimesaba = false;` で開発環境（code-server、PostgreSQL、Drogon）を止める。
    ユーザーと `/home/shimesaba` は残す。バックアップは、PostgreSQL が動いているときは `pg_dumpall`、
    止まっているときは `/var/lib/postgresql` を対象にする。
  - ntopng のフロー記録（`-d=/var/lib/ntopng`）は上限 1G の tmpfs。再起動でフロー履歴は消える。
    設定とユーザーは Redis（`/var/lib/redis`、ディスク）に残る。
  - ModemManager と povo の WWAN（UX302NC）経路は外す。FreeAP の上流はこれまでどおり usque0（WARP）。
    vaio の LTE（`modules/nixos/hardware/vaio/lte.nix`）は残す。
- **デスクトップ（2026-12-05 の判断）:**
  - vaio の `services.pipewire.jack.enable` を外す（nixpkgs で非推奨。JACK のアプリは使っていない）。
  - `nixpkgs-cursor` 入力をやめ、`code-cursor` / `cursor-cli` は通常の nixpkgs から取る。
    `flake-update-cursor` も外す。Cursor の更新は `flake-update`（nixpkgs 全体）に含まれる。
