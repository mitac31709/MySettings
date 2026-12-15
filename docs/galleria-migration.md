# GALLERIA_MITAC の NixOS 移行・システム再現ガイド（`#galleria`）

Windows 11 デスクトップ **`GALLERIA_MITAC`** を、新しい NixOS ホスト **`#galleria`**（ASUS PRIME B760M-AJ D4 / Core i5-14400F / RTX 4070 SUPER の自作デスクトップ）としてこの flake に再現するための手順書です。

対象ホストの導入は [README の「USB からの新規インストールと初回設定」](../README.md) が土台で、本書は **GALLERIA 固有のハードウェア対応、手順の差分、Windows アプリの置き換え表、再ログイン／シークレットの棚卸し** を補います。一般手順（Graphical ISO の日本語 LXQt 経由／CLI から `nixos-install --flake`）は README 側を参照し、ここでは繰り返しません。

> **最重要の警告（先に読む）**
>
> 1. **Disk 3（SUNEAST SE800 128GB NVMe）はフォーマット前に必ず中身を確認すること。** 実測では 200 MiB の空 ESP と約 119 GiB の Apple APFS 孤児パーティションがあり（UEFI OpenCore エントリはなし）、フォーマット時にすべて消去されます（詳細は [1.4](#14-ストレージ全-5-台の物理ディスク)）。
> 2. **NTFS のデータディスク（D: / E: / F:）は、Windows の「高速スタートアップ」を無効にしてから Linux 側で読み書きすること。** 有効なままマウントすると、次回 Windows 起動時にファイルシステムの不整合を起こすおそれがあります。
> 3. **初回導入時は UEFI Secure Boot を Disabled（または Setup Mode）にすること。** 本構成は Limine ネイティブ Secure Boot（`sbctl`）を有効化済みですが、工場出荷の `Enabled + User Mode`（Microsoft PK のみ）では未登録の自署名 `BOOTX64.EFI` が拒否されます。初回起動後に [3.2.1](#321-uefi-セキュアブートの鍵登録windows-11--vanguard-共存) で鍵を登録して有効化します。

---

## 目次

- [1. ハードウェア構成と Linux / NixOS 対応状況](#1-ハードウェア構成と-linux--nixos-対応状況)
  - [1.1 マザーボード・CPU・メモリ](#11-マザーボードcpuメモリ)
  - [1.2 GPU（NVIDIA RTX 4070 SUPER）](#12-gpu-nvidia-geforce-rtx-4070-super)
  - [1.3 モニタ（3画面）](#13-モニタ3画面)
  - [1.4 ストレージ（全 5 台の物理ディスク）](#14-ストレージ全-5-台の物理ディスク)
  - [1.5 ネットワーク / Bluetooth / 周辺機器](#15-ネットワーク--bluetooth--周辺機器)
- [2. Windows → NixOS 完全マッピング表](#2-windows--nixos-完全マッピング表)
- [3. 実機インストール & 初期セットアップ手順](#3-実機インストール--初期セットアップ手順)
- [4. シークレット（agenix）＆再ログインチェックリスト](#4-シークレットagenix再ログインチェックリスト)
- [5. 導入後の検証チェックリスト](#5-導入後の検証チェックリスト)

---

## 1. ハードウェア構成と Linux / NixOS 対応状況

### 1.1 マザーボード・CPU・メモリ

| 項目 | 内容 | Linux / NixOS 対応 |
|------|------|-------------------|
| マザーボード | ASUS `PRIME B760M-AJ D4`（SMBIOS 1836、UEFI、Secure Boot ON、TPM 2.0） | 標準ドライバで動作。初回導入時は Secure Boot を Disabled/Setup Mode にし、起動確認後に `sbctl` で登録する（[3.1](#31-bios-設定)・[3.2.1](#321-uefi-セキュアブートの鍵登録windows-11--vanguard-共存)）。NixOS 側では TPM 2.0 を使わないが、Windows 側で BitLocker が有効な場合は鍵変更が TPM PCR に影響する |
| CPU | Intel Core i5-14400F（10C/16T、6P+4E ハイブリッド、**iGPU なし**） | `intel_pstate` 等で標準動作。**iGPU が無いため VA-API / Quick Sync のホスト側エンコードは使えない**。Parsec / Sunshine のホスト配信は NVIDIA GPU の NVENC を使うこと |
| RAM | 32 GiB DDR4-3200（2×16 GiB Samsung） | 問題なし。ローカル LLM の KV キャッシュやコンテナに十分な容量 |

- ハイブリッド CPU（P/E コア）は Linux カーネルが自動でスケジューリングします。特別な設定は不要ですが、`lscpu` と `cat /proc/cpuinfo` で 10C/16T が見えることだけ初回に確認してください。
- iGPU なしの前提は、VA-API を前提にした他ホスト（vaio / chromebook）の手順をそのまま持ち込まない、という意味で重要です。動画のハードウェアエンコードはすべて RTX 4070 SUPER の NVENC / NVDEC に寄せます。

### 1.2 GPU: NVIDIA GeForce RTX 4070 SUPER

| 項目 | 内容 |
|------|------|
| 製品 | GeForce RTX 4070 SUPER（12 GiB VRAM、AD104） |
| PCI ID | `10DE:2783` |
| NixOS 側の方針 | `hardware.nvidia.open = true`（オープンカーネルモジュール）、CUDA、NVENC、コンテナから GPU を使えるよう `nvidia-container-toolkit` |

RTX 4070 SUPER（Ada 世代）はオープンカーネルモジュールに正式対応しています。ホストモジュール側の宣言は次の形が目安です（実機の `hardware-configuration.nix` と合わせて確認）。

```nix
hardware.graphics.enable = true;
hardware.nvidia = {
  open = true;            # AD104 はオープンカーネルモジュール対応
  modesetting.enable = true;
  # powerManagement.* はデスクトップ常駐機のため既定で可（スリープ復帰で問題が出たら調整）
};
# コンテナ（Docker / Podman）から CUDA / NVENC を使う場合
hardware.nvidia-container-toolkit.enable = true;
```

- **CUDA / ローカル LLM**: LM Studio 相当・TabbyAPI・ComfyUI 等は CUDA で VRAM 12 GiB を使う前提です。同時起動の制約は [3.7](#37-ローカル-llm--生成-ai-モデルの配置) を参照。
- **NVENC**: Sunshine のホスト配信、OBS / 録画系のエンコードに使います。Parsec / AnyDesk の Linux 版でも NVENC 経路が使えます。
- 確認コマンド: `nvidia-smi`、`nvidia-smi -L`、`lsmod | grep nvidia`。初回起動直後に `nvidia-smi` が VRAM 12 GiB を表示し、エラーが出ないことを確認してください（出ない場合は Secure Boot の状態とオープン／プロプライエタリの切り替え、ファームウェア側のドライバ競合を疑う）。

### 1.3 モニタ（3画面）

Windows 側の表示構成は次のとおりです。スケールは Windows の表示スケールで、Hyprland 側の `scale` に読み替えます。

| 配置 | モデル | 接続 | 解像度・リフレッシュ | スケール | 論理位置（Windows の配置） |
|------|--------|------|---------------------|---------|--------------------------|
| Primary（中央・主） | `P275MV-A`（LHC） | DisplayPort | `3840x2160@144` | 150%（論理 `2560x1440`） | `0x0` |
| 右 | `VG258`（ASUS） | DisplayPort | `1920x1080@144` | 100% | 論理位置 `2560x0` |
| 右上 | `P24FBA-RAGL`（Xiaomi） | HDMI | `1920x1080@60` | 100% | 論理位置 `1916x-1080` |

右上モニタの論理位置 `1916x-1080` は、主画面（論理幅 2560）の右端より左に寄った配置です。Windows の配置は「右モニタの上半分に重なる」形だったため、Hyprland の `monitor` ルールでも同じ相対位置を再現するのが目安です。

> **初回起動後に必ず確認すること**
>
> 出力名（`DP-1` 等）と EDID の `desc:` は実機でしか確定しません。初回ログイン直後に次を実行し、出力名・リフレッシュレートの実測値を控えてから `monitor` ルールを確定させてください。
>
> ```bash
> hyprctl monitors          # 出力名、desc:（EDID）、解像度、scale、位置を確認
> hyprctl monitors all      # 無効・未接続の出力も含めて確認
> ```
>
> 確認した出力名に置き換えた `monitor` ルールの例（数値は Windows 側の論理配置から逆算した目安。**出力名は実測値に差し替えること**）:
>
> ```ini
> # メイン 4K144 を 150% スケール（論理 2560x1440）で原点に
> monitor = DP-1, 3840x2160@144, 0x0, 1.5
> # 右の 1080p144 を論理幅 2560 の右に
> monitor = DP-2, 1920x1080@144, 2560x0, 1
> # 右上の 1080p60 を右モニタ寄りの上段に（論理位置 1916x-1080 相当）
> monitor = HDMI-A-1, 1920x1080@60, 1916x-1080, 1
> ```
>
> - 144 Hz が選択肢に出ない場合は、ケーブル（DP 1.2 以上）か EDID の問題か、Hyprland 側のモード指定（`@144` の切り捨て）かを切り分けてください。
> - スケールの異なる混在構成では、ドラッグ中のポインタ座標のズレが起きやすいです。初回はメインの 1.5 倍だけを確定し、残り 2 台は等倍のまま様子を見てください。

### 1.4 ストレージ（全 5 台の物理ディスク）

| Disk | デバイス | 用途（Windows 側） | Linux / NixOS での扱い |
|------|----------|-------------------|------------------------|
| Disk 0 | SOLIDIGM 1TB NVMe | Windows 11 の `C:` | **そのまま残す（デュアルブート用）**。NixOS 側は触れない |
| Disk 1 | TOSHIBA DT02ABA400 4TB SATA HDD | `D:`（NTFS、データ用） | NTFS のままマウントしてデータ置き場に。20 分スピンダウン（`hdparm -S 240`）は Linux 側でも維持する |
| Disk 2 | WD_BLACK SN770 2TB NVMe | `E:`（NTFS、ゲーム & AI モデル） | NTFS のままマウント。ゲームライブラリと AI モデル置き場（128 GB SSD を圧迫させない） |
| **Disk 3** | **SUNEAST SE800 128GB NVMe**（NVMe シリアル `HG202308201615` / WWN `eui.2c3ebffff000064f` / Windows `iaStorVD`: `2C3E_BFFF_F000_064F.`） | **NixOS 専用に増設した SSD** | **NixOS インストール先**。**1 GiB ESP (`NIXOS-ESP`) + 残り約 118 GiB Btrfs (`compress=zstd:1,noatime`)** で構成（[3.2](#32-インストール先ディスクdisk-3-suneast-se800-128gbの作成)） |
| Disk 4 | BUFFALO HD-LCU3 3TB USB HDD | `F:`（NTFS、バックアップ） | USB 接続の NTFS としてマウント。バックアップの受け渡し用。常時マウントではなく必要時マウントでも可 |

#### Disk 3（SUNEAST SE800 128GB NVMe）への導入ポイント

- **既存 200 MiB ESP は 1 GiB へ作り直す**: 初期状態の 200 MiB ESP では、NVIDIA ドライバ込みの initrd と Limine の複数世代（4 世代程度）で `/boot` が満杯になります。新規導入時に **1 GiB (`1024 MiB`) の FAT32 ESP** を切り直すのが安全です。
- **ルートは Btrfs (`compress=zstd,noatime`) を推奨**: 128 GB SSD に対して CUDA / DaVinci Resolve / Blender / Android Studio 等を含む構成では、zstd 圧縮により `/nix/store` の実使用量を約 30〜40% 削減できます。`fileSystems` に `btrfs` が含まれると `modules/nixos/core/default.nix` が自動で `services.btrfs.autoScrub` と `compsize` を有効にします。
- **128 GB 向けの世代・GC 上限**: `hosts/galleria/default.nix` で `boot.loader.limine.maxGenerations = 8`、`nix.gc.options = "--delete-older-than 3d"`、`min-free = 16 GiB` / `max-free = 24 GiB` を設定済みです（NVIDIA 12 GiB VRAM の `/var/tmp` S3 ダンプ余白込み）。実測試算では 1 世代あたり Btrfs 圧縮後 約 36〜49 GiB のため、常用は 2〜3 世代想定とし、ゲーム・AI モデル（`E:\lmstudio` / `E:\exl3-models` / `E:\ComfyUIRes`）・Android SDK・17.5 GiB のモリサワフォント一式・大規模 Docker イメージは 128 GB SSD に丸ごと置かない運用が前提です。
- **Windows 11（Disk 0）との安全なデュアルブート**: Limine は `efiInstallAsRemovable = true` / `canTouchEfiVariables = false` で Disk 3 自身の ESP（`/EFI/BOOT/BOOTX64.EFI`）に入り、Disk 0 の Windows Boot Manager を一切書き換えません。一方で NVRAM ブートエントリも自動作成しないため、インストール直後に `efibootmgr` で Disk 3 向けのエントリを 1 回作成し、ASUS の起動メニュー（`F8`）または UEFI ブート順序で Windows と切り替えます（Limine の `extraEntries` による Windows チェインロードは未設定）。

#### Intel RST VMD について

このマザーボードは Intel VMD（Volume Management Device、`8086:A77F` / `09AB`）経由で NVMe を見せる構成です。Linux の initrd で NVMe が見えない場合の原因になりやすいため、**initrd に `vmd` モジュールを宣言済み**として扱います。実機の `hardware-configuration.nix` 生成時に `boot.initrd.availableKernelModules` に `vmd` が含まれるか確認し、無ければ追加してください。

- BIOS で SATA コントローラを AHCI に切り替えられる機種なら、VMD を無効化する選択肢もあります（NVMe は PCIe ダイレクトで見えるようになります）。ただし Windows 側の構成が変わるため、デュアルブートを残す場合は Windows 側のブートディスク認識に影響しないか先に確認してください。まずは VMD のまま `vmd` モジュールで読めるかを確認するのが無難です。

#### NTFS データディスクの扱い

`D:`（HDD）/`E:`（NVMe）/`F:`（USB HDD）は NTFS のまま Linux から読み書きする方針です。マウント手順は [3.4](#34-ntfs-データディスク-dmef-のマウント) を参照。

### 1.5 ネットワーク / Bluetooth / 周辺機器

| 種別 | 機器 | Linux / NixOS 対応 |
|------|------|-------------------|
| 有線 LAN | Realtek Gaming 2.5GbE（`10EC:8125`、MAC `e8:9c:25:7c:8f:e6`） | `r8169` ドライバで標準動作。WoL は `wol g` を自動有効にする（S5 でも起動可能に） |
| 無線 LAN | Intel Wi-Fi 6 AX201（`8086:7A70`） | `iwlwifi` ドライバで標準動作。デスクトップは有線が主で、無線は予備 |
| Bluetooth | Intel 内蔵（`8087:0026`）＋ USB TP-Link UB500（`2357:0604`） | **両方が見えると接続先が競合する**。使う側を決めてもう一方を無効化／切り離すこと（下記参照） |
| オーディオ | Realtek ALC897（`10EC:0897`）＋ NVIDIA HDMI Audio | PipeWire で両方を認識。RNNoise による仮想マイクと仮想ケーブル（Line 1 相当）の再現は [2章](#2-windows--nixos-完全マッピング表) のオーディオ項を参照 |
| キーボード | REALFORCE R4H（`0853:031E`） | USB キーボードとして標準動作。USB wakeup を有効にする（スリープ／電源断からのキーボード起こし） |
| マウス | Logitech Wireless Receiver（`046D:C542`） | Solaar 対応。設定・ペアリング管理は Solaar で行う |
| RGB LED | ASUS AURA LED（`0B05:19AF`） | OpenRGB 対応。Armoury Crate の代替（[2章](#2-windows--nixos-完全マッピング表)） |
| プリンタ / スキャナ | Brother MFC-J6583CDW | CUPS `brlaser` ドライバ + SANE `sane-airscan`（eSCL）で印刷・スキャン |

- **Bluetooth の競合注意**: 内蔵 Intel と USB TP-Link UB500 が両方挿さっていると、デバイスによっては接続先アダプタが毎回変わり、ペアリングが安定しません。普段使うコントローラ／ヘッドセットをどちらに繋ぐか先に決め、もう一方は（BIOS / `bluetoothctl` の powered off / USB の抜き差しで）切り離してください。`lsusb` と `bluetoothctl list` で両方見えているか初回に確認するのが目安です。
- **WoL**: Realtek 2.5GbE は `ethtool` で wake-on を確認できます（`sudo ethtool enp… | grep Wake-on`）。BIOS 側の S5 での WoL 有効化と合わせて、シャットダウン状態から `wake-pc`（このリポジトリの wol-pc）で起動できることを導入後に1回確認してください。

---

## 2. Windows → NixOS 完全マッピング表

分類の凡例:

- **◎ ネイティブ再現済み**: NixOS / Home Manager でそのまま入る（または入っている）もの
- **○ Linux 等価置換**: 機能は Linux の別ツールで再現するもの
- **✕ 移行不可**: Windows 専用のため Linux では動かない。代替ツールかデュアルブート運用を検討するもの

### 2.1 システム・ドライバ

| Windows 側 | NixOS 側 | 分類 | 備考 |
|------------|----------|------|------|
| NVIDIA ドライバ / GeForce Experience | `hardware.nvidia.open` + CUDA + NVENC（[1.2](#12-gpu-nvidia-geforce-rtx-4070-super)） | ○ | GeForce Experience の最適化機能は無し。設定は `nvidia-settings` / 環境変数で代替 |
| Armoury Crate（ファン・LED・監視） | OpenRGB（LED）+ `lm_sensors`（温度・ファン監視） | ○ | ファンカーブの細かい制御は UEFI 側に寄せる場合もある |
| Intel RST / VMD | initrd の `vmd` モジュール（[1.4](#14-ストレージ全-5-台の物理ディスク)） | ◎ | 見えない場合は BIOS の AHCI 切り替えも検討 |
| Windows Update / ドライバ更新 | `rebuild`（この flake の宣言的更新） | ◎ | 自動アップグレードは入れない方針（[architecture.md](architecture.md)） |
| セキュリティ（Defender 等） | 不要（NixOS の再現性が担保） | ○ | 監視が必要なら `fail2ban` 等を用途に応じて |

### 2.2 リモート / VPN / 同期

| Windows 側 | NixOS 側 | 分類 | 備考 |
|------------|----------|------|------|
| Parsec | Parsec（共通 `modules/home/core/programs.nix` の `parsec-bin`）+ Sunshine（ホスト）+ AnyDesk | ◎/○ | ホスト配信は Sunshine、ゲストは Parsec / AnyDesk の Linux 版。Tailscale 経由の接続先 IP 強制は [README の Parsec 節](../README.md) を参照 |
| spacedesk | Sunshine（仮想ディスプレイ代わり） | ○ | サブモニタ化の用途は Sunshine + 任意のタブレット／端末で代替 |
| AnyDesk | AnyDesk（Linux 版） | ◎ | |
| Tailscale | Tailscale（exit node として `galleria-mitac` を再登録） | ◎ | 再ログイン手順は [4.2](#42-再ログイン再ペアリングが必要なもの) |
| Cloudflare WARP | Cloudflare WARP（`warp-cli`） | ◎ | 再登録が必要（[4.2](#42-再ログイン再ペアリングが必要なもの)） |
| Syncthing | Syncthing（フォルダ ID `dosei-aw-galleria` / デバイス名 `galleria-mitac`） | ◎ | 新デバイス ID の承認が必要（[4.2](#42-再ログイン再ペアリングが必要なもの)） |
| SMB `photos` 共有（`//192.168.1.33/photos`） | `services.samba` `[photos]` 共有（SMB2+、LAN/Tailscale 限定、`mitac` 認証） | ◎ | `gmktek` の `/mnt/windows-hdd` マウント互換。初回のみ `sudo smbpasswd -a mitac`（[4.2](#42-再ログイン再ペアリングが必要なもの)） |
| WebMirror（`server.py` / `fetch-new.ps1`） | `pkgs/webmirror` + `webmirror.service`（TCP 8080, LAN 限定）+ `webmirror-resume.timer` | ◎ | 認証は `~/.config/webmirror/basic_auth`（0600, fail-closed）。`url-records.tsv` の Windows パスも自動読み替え |
| Acronis（バックアップ） | Restic + rclone（この flake の `backup`） | ○ | 暗号化バックアップの詳細は README の該当節 |

### 2.3 ブラウザ

| Windows 側 | NixOS 側 | 分類 | 備考 |
|------------|----------|------|------|
| Vivaldi | Vivaldi（`vivaldi`） | ◎ | 拡張 24 件（同梱 1 件含む、`~/.config/galleria/vivaldi-extensions.txt` 参照）と縦タブ・ワークスペースの設定移行は [3.6](#36-vivaldi-の拡張と表示設定の移行) |
| （その他 Chromium 系） | Chromium / Firefox 等 | ◎ | 用途に応じて |

### 2.4 エディタ / 開発ツールチェーン

| Windows 側 | NixOS 側 | 分類 | 備考 |
|------------|----------|------|------|
| VS Code | VS Code（`vscode`）+ 拡張一括導入 | ◎ | 拡張 39 個の差し込みは [3.5](#35-エディタ拡張の一括導入) |
| Cursor | Cursor（`code-cursor` / `cursor-cli`）+ 拡張一括導入 | ◎ | 拡張 41 個。[3.5](#35-エディタ拡張の一括導入) |
| WSL2 / Hyper-V | ネイティブ Docker + Podman + libvirtd / KVM + VirtualBox | ◎/○ | 本来の仮想化は KVM（libvirtd）、コンテナは Docker / Podman。GUI の仮想マシンは VirtualBox で代替可能 |
| Git / Node / Python 等の開発ツール | Nix で宣言的に導入（`home.packages` / `nix-shell`） | ◎ | ツールチェーンは nixpkgs 側で揃う |
| PowerShell | bash / fish（この flake のシェル） | ○ | スクリプトの移植は手作業 |

### 2.5 AI / ローカル LLM

| Windows 側 | NixOS 側 | 分類 | 備考 |
|------------|----------|------|------|
| LM Studio | LM Studio（`pkgs.lmstudio` + `galleria-ai-stack lmstudio`、非秘密設定を自動同期） | ◎ | `/mnt/games-ai/lmstudio` が存在すれば `downloadsFolder` を自動設定。VRAM 12 GiB 制約は [3.7](#37-ローカル-llm--生成-ai-モデルの配置) |
| PLaMo 翻訳（Electron 常駐） | `galleria-plamo-translate`（`Super+Shift+Y`）+ Vivaldi 拡張 | ○ | Windows 版 Electron（0.6.5）は Linux 版なし。LM Studio の `mmnga/plamo-2-translate-gguf` 経由で選択/クリップボードを即翻訳・コピー |
| `local-sec-agent`（`start-dsh.ps1`） | `galleria-ai-stack local-sec-agent`（`dsh` + `cursor_agent` プラグイン、`127.0.0.1:3080`） | ◎ | Windows の `start-dsh.ps1` を Linux 化（`0.0.0.0` 拒否・`--trusted-host` 対応） |
| TabbyAPI | TabbyAPI（Linux 版） | ◎ | LM Studio と同時起動しない |
| ComfyUI | ComfyUI（Linux 版、CUDA） | ◎ | 実測で `E:\ComfyUIRes\models` は空（0 ファイル）のため必要時モデルを新規取得 |
| NVIDIA Broadcast / ASUS AI Noise Cancelling | PipeWire + RNNoise 仮想マイク | ○ | マイク入力に RNNoise フィルタを挿す。仮想ケーブル（Line 1 相当）は PipeWire の null-sink で再現 |
| VB-CABLE / AMM 仮想オーディオ | PipeWire null-sink（`virtual-cable-line1`） | ○ | AMM は 2019 年 AnvSoft 残骸のため個別移植不要。AudioRelay は nixpkgs 未収録のため必要時別途導入 |

### 2.6 メディア / クリエイティブ

| Windows 側 | NixOS 側 | 分類 | 備考 |
|------------|----------|------|------|
| Adobe Acrobat / Creative Cloud | 代替ツールのみ（PDF は汎用ビューア、画像・動画は Linux 版の各種） | ✕ | 本体は移行不可。必須作業があればデュアルブートを検討 |
| Cakewalk / Sonar（DAW） | 代替 DAW のみ | ✕ | プロジェクト資産の互換性に注意 |
| YukkuriMovieMaker v4 | 代替なし | ✕ | Windows 専用。動画編集の代替は別途検討 |
| Lively Wallpaper | 代替なし（静止画・動画壁紙は Hyprland 側の仕組みで） | ✕ | 動的壁紙は再現しない方針 |
| Spotify / Discord 等の一般アプリ | Linux 版 | ◎ | 再ログインは [4.2](#42-再ログイン再ペアリングが必要なもの) |

### 2.7 ゲーム

| Windows 側 | NixOS 側 | 分類 | 備考 |
|------------|----------|------|------|
| Steam | Steam（`programs.steam.enable` + `proton-ge-bin`） | ◎ | `E:` のライブラリをそのまま参照できる場合がある（[3.4](#34-ntfs-データディスク-dmef-のマウント)）。ただし Wine Prefix（`compatdata`）は Linux 側（Btrfs）に置くこと |
| Heroic Games Launcher（Epic / GOG） | Heroic（Linux 版） | ◎ | |
| Modrinth（Minecraft ランチャー） | Modrinth App（Linux 版） | ◎ | |
| 原神 / ゼンゼロ / エンドフィールド / ブルアカ JP PC 版 / Wargaming | Lutris / Heroic + `umu-launcher` + `protonplus`（GE-Proton / DW-Proton）+ `winetricks` | ○ | 公式サポート外だが動作報告あり（本体データは `E:` 参照可、Wine Prefix は必ず Linux 側へ配置）。アプデで一時的に起動不可になる場合やスタレ等は Disk 0 Windows 11 または `phone game` を併用 |
| Riot Vanguard 系（LoL 等）、EAC v2 採用作（Fortnite 等）、DMM ランチャー | **標準 NixOS では非対応** | ✕ | カーネル AC / EAC v2（Epic 信頼 CA 署名必須）のため Disk 0 の Windows 11 デュアルブートで運用する |
| iTunes / AltServer | 代替なし | ✕ | iOS 機器の管理は別手段（ファイル転送等） |
| Parsec / Sunshine（ゲーム配信） | Sunshine（ホスト）+ Parsec（ゲスト） | ○ | [2.2](#22-リモート--vpn--同期) を参照 |

### 2.8 ユーティリティ

| Windows 側 | NixOS 側 | 分類 | 備考 |
|------------|----------|------|------|
| PowerToys | Hyprland + Capsomnia（Awake）+ `hyprpicker`（`Super+Shift+P`）+ `galleria-text-extractor`（OCR、`Super+Shift+T`）+ `krename` + Rofi + Satty | ○ | 22 有効モジュールの実用機能を網羅。ショートカット表は `Super+/` |
| Windrecorder（画面履歴 OCR 検索） | `screenpipe.service`（`pkgs.screenpipe` 自動起動） | ○ | `/mnt/data-d` マウント時は `/mnt/data-d/screenpipe` へ保存し 128 GB SSD を圧迫しない。無効化は `~/.config/galleria/disable-screenpipe` |
| NaiNai（任意ウィンドウのトレイ格納） | Hyprland スクラッチパッド（`Super+Alt+S` / `Super+S`） | ○ | 2010 年 Windows 専用フリーウェア。Wayland では `special:magic` ワークスペースで代替 |
| Discord 自動起動（`Discord.lnk`） | `discord.service`（`Discord --start-minimized`） | ◎ | 無効化は `~/.config/galleria/disable-discord-autostart` |
| OBS Studio（`無題/basic.ini`） | `programs.obs-studio` + 初回自動シード（NVENC p5 / 2500kbps / 160kbps AAC / mkv / 1080p60 / `~/Videos`） | ◎ | 既存ファイルがある場合は上書きしない |
| CPU-Z / HWiNFO64 | `cpu-x` / `hardinfo2` / `lm_sensors`（`nct6775`） | ○ | |
| Everything（高速ファイル検索） | FSearch / `fd` | ○ | `fd` はターミナル、`fzf` と合わせると近い体験 |
| WizTree（ディスク使用量） | QDirStat / `ncdu` | ○ | |
| CrystalDiskInfo | `smartd` / QDiskInfo | ○ | SMART 監視は `smartd`、GUI 確認は QDiskInfo |
| ASUS AI NC / NVIDIA Broadcast | PipeWire RNNoise（[2.5](#25-ai--ローカル-llm)） | ○ | |
| Brother PC-Fax | 代替なし（`brlaser` + airscan は印刷・スキャンのみ） | ✕ | FAX 送信が必要なら Windows 側に残す |
| ATOK 35（IME） | Meltype（Fcitx5） | ○ | 日本語入力はこの flake の Meltype に一本化（[README の日本語入力節](../README.md)） |
| Microsoft 365（Office） | ONLYOFFICE + ibisOffice | ○ | `.docx` / `.xlsx` の編集は ONLYOFFICE で代替。互換性の細部は使う文書次第 |
| WhatPulse | WhatPulse（Linux 版、`whatpulse.service`） | ◎ | `input` グループへの追加が前提（README の同梱ソフトウェア節） |
| LocalSend | LocalSend（`programs.localsend`） | ◎ | エイリアス `Fantastic Cherry` で再登録（[4.2](#42-再ログイン再ペアリングが必要なもの)） |
| Obsidian | Obsidian（Linux 版） | ◎ | |

### 2.9 移行不可の一覧（要点のみ）

以下は Windows 専用のため NixOS では動きません。**必須の作業が残っているものは、Windows を消さずデュアルブートで残す**判断をインストール前にしておいてください。

- **SolidWorks 2025**（3D CAD）
- **Cypress PSoC Creator 4.4**（組み込み開発）
- **ATOK 35**（IME。本体は不可。入力自体は Meltype で代替）
- **Cakewalk / Sonar**（DAW）
- **Adobe Acrobat / Creative Cloud**
- **Brother PC-Fax**（FAX 送信機能のみ。印刷・スキャンは可）
- **カーネル AC / EAC v2 系ゲーム**: Riot Vanguard（League of Legends 等）、EAC v2 必須タイトル（Fortnite 等）、DMM ランチャー（原神・ゼンゼロ・エンドフィールド・ブルアカ JP PC 版は `umu-launcher` + `protonplus` 経由で Linux 側起動も可だが公式サポート外）
- **iTunes / AltServer**
- **YukkuriMovieMaker v4**
- **Lively Wallpaper**

---

## 3. 実機インストール & 初期セットアップ手順

### 3.1 BIOS 設定

インストール前に UEFI（BIOS）で次を確認・設定します。

1. **Secure Boot の状態を確認する（初回導入時は Disabled または Setup Mode にする）。** 本構成では `hosts/galleria/default.nix` で `boot.loader.limine.secureBoot = { enable = true; autoGenerateKeys = true; }` および `boot.loader.limine` 直下の `enrollConfig = true` / `panicOnChecksumMismatch = true` / `validateChecksums = true` を有効化済みです。初回インストール時に `/var/lib/sbctl/keys` が自動生成され Limine と `limine.conf` の BLAKE2B チェックサムが署名されますが、鍵の UEFI 登録（enroll）は自動で行いません。

   | BIOS の Secure Boot 状態 | 自署名 Limine (`BOOTX64.EFI`) の起動 | 用途 |
   |---|---|---|
   | **Disabled**（一時 OFF） | 起動可 | 初回インストール・初回動作確認 |
   | **Setup Mode**（Clear Secure Boot Keys 直後、PK なし） | 起動可 | `sbctl enroll-keys` の実行時 |
   | **Enabled + User Mode**（工場出荷の Microsoft PK のみ） | **起動不可（Security Violation）** | `sbctl enroll-keys` 完了前には使えない |
   | **Enabled + User Mode**（`sbctl` で鍵登録済み） | 起動可（Windows 11 も起動可） | 本番運用状態（[3.2.1](#321-uefi-セキュアブートの鍵登録windows-11--vanguard-共存) 完了後） |
2. **VMD の状態を確認する。** NVMe が `vmd` モジュール込みで見えるかは Live USB の `lsblk` で確認します（[1.4](#14-ストレージ全-5-台の物理ディスク)）。見えない場合は BIOS で AHCI 切り替えを検討しますが、Windows を残す場合は影響を確認してください。
3. **WoL（S5 でも起動）を維持する。** Realtek 2.5GbE の Wake-on-LAN を有効にしておき、シャットダウン状態から起動できることを導入後に確認します（[1.5](#15-ネットワーク--bluetooth--周辺機器)）。
4. **起動順序**: インストール用 USB を最優先にし、完了後に NixOS の入ったディスクへ戻します。Windows を残す場合は Windows Boot Manager も起動順序に残しておきます。

### 3.2 インストール先ディスク（Disk 3: SUNEAST SE800 128GB）の作成

NixOS は増設した **Disk 3（`SUNEAST SE800 NVME 128GB`、NVMe シリアル `HG202308201615` / WWN `eui.2c3ebffff000064f` / Windows `iaStorVD` 表記 `2C3E_BFFF_F000_064F.`）** にインストールします。他ディスク（Disk 0 Windows / Disk 1 D: / Disk 2 E: / Disk 4 F:）を誤ってフォーマットしないよう、必ず **MODEL と SERIAL/WWN** で対象デバイスを特定してください。

#### 推奨: 専用インストーラスクリプトを使う（`scripts/install-galleria-nixos.sh`）

NixOS Live USB（UEFI 起動）からこのリポジトリを取得し、専用スクリプトを実行すると、`lsblk --json` + `jq` でシリアル/WWN（`HG202308201615` / `eui.2c3ebffff000064f` / `2C3E_BFFF_F000_064F`）+ モデル (`SUNEAST`) + 容量 (100〜140 GiB) の厳密チェックを行ったうえで以下を一括実行します。

- GPT 初期化: 1 GiB FAT32 ESP (`NIXOS-ESP`) + 残り Btrfs (`nixos`)
- Btrfs サブボリューム作成: `@` (`/`)、`@home` (`/home`)、`@nix` (`/nix`)、`@var-log` (`/var/log`)、すべて `compress=zstd:1,noatime,discard=async,space_cache=v2`
- `/var/lib/docker` と `/var/lib/libvirt/images` への `chattr +C`（Btrfs NOCOW）事前付与
- 実 UUID と `vmd` モジュール入りの `hosts/galleria/hardware-configuration.nix` 生成
- `nixos-install --flake .#galleria`（Limine Secure Boot 鍵の自動生成・署名・`limine.conf` チェックサム登録込み）

```bash
# NixOS Live USB 上で実行（まず --dry-run で対象ディスク検出だけ確認可能）
git clone -b host-galleria https://github.com/Mitac31709/MySettings.git
cd MySettings
sudo bash scripts/install-galleria-nixos.sh --dry-run
sudo bash scripts/install-galleria-nixos.sh
```

#### 手動でパーティション・サブボリュームを作る場合

```bash
# 1) 全ディスクのモデル・シリアルを確認し、SUNEAST SE800 のデバイス名を特定する
lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN

# 確認できたら環境変数に入れる（例: /dev/nvme2n1 — 必ず実測値に置き換えること！）
export TARGET_DISK=/dev/nvmeXn1

# 2) GPT 初期化 + 1 GiB ESP (NIXOS-ESP) + 残り Btrfs (nixos)（swap は zramSwap を使用）
sudo parted -s "$TARGET_DISK" -- mklabel gpt
sudo parted -s "$TARGET_DISK" -- mkpart ESP fat32 1MiB 1025MiB
sudo parted -s "$TARGET_DISK" -- set 1 esp on
sudo parted -s "$TARGET_DISK" -- mkpart nixos btrfs 1025MiB 100%

sudo mkfs.fat -F 32 -n NIXOS-ESP "${TARGET_DISK}p1"
sudo mkfs.btrfs -f -L nixos "${TARGET_DISK}p2"

# 3) サブボリューム作成 (@, @home, @nix, @var-log) とマウント
sudo mount /dev/disk/by-label/nixos /mnt
sudo btrfs subvolume create /mnt/@
sudo btrfs subvolume create /mnt/@home
sudo btrfs subvolume create /mnt/@nix
sudo btrfs subvolume create /mnt/@var-log
sudo umount /mnt

BTRFS_OPTS="compress=zstd:1,noatime,discard=async,space_cache=v2"
sudo mount -o "subvol=@,${BTRFS_OPTS}" /dev/disk/by-label/nixos /mnt
sudo mkdir -p /mnt/home /mnt/nix /mnt/var/log /mnt/boot
sudo mount -o "subvol=@home,${BTRFS_OPTS}" /dev/disk/by-label/nixos /mnt/home
sudo mount -o "subvol=@nix,${BTRFS_OPTS}" /dev/disk/by-label/nixos /mnt/nix
sudo mount -o "subvol=@var-log,${BTRFS_OPTS}" /dev/disk/by-label/nixos /mnt/var/log
sudo mount -o umask=0077 /dev/disk/by-label/NIXOS-ESP /mnt/boot

# 4) Docker / libvirt イメージ領域は Btrfs NOCOW にして断片化・書き込み増幅を防ぐ
sudo mkdir -p /mnt/var/lib/docker /mnt/var/lib/libvirt/images
sudo chattr +C /mnt/var/lib/docker /mnt/var/lib/libvirt/images
```

### 3.2.1 UEFI ブート登録とセキュアブートの鍵登録（Windows 11 共存）

NixOS インストール直後の UEFI エントリ登録と、初回起動後の Secure Boot 有効化手順です（Disk 0 の Windows 11 や RTX 4070 SUPER Option ROM を壊さないよう、`--microsoft --firmware-builtin` を指定します）。

0. **（事前必須・Windows 側確認）BitLocker 状態の確認**:
   - Windows 管理者 PowerShell で `manage-bde -status` を実行します（2026-12-15 実測時点では全ドライブ無効 / 0% でした）。
   - もし今後 BitLocker / デバイス暗号化が有効になっていた場合は、Secure Boot 鍵変更で TPM PCR[4]/PCR[7] が変化し回復キー入力を求められるため、事前に回復キーを控えたうえで `manage-bde -protectors -disable C:` で一時停止し、両 OS 起動確認後に再開してください。
1. **（Live USB 上）UEFI NVRAM ブートエントリの作成**:
   `efiInstallAsRemovable = true` は NVRAM にエントリを自動登録しないため、Disk 3 のデバイス名を確認して 1 回だけ登録します:
   ```bash
   sudo efibootmgr -c -d /dev/nvmeXn1 -p 1 -L "NixOS (Limine)" -l '\EFI\BOOT\BOOTX64.EFI'
   ```
2. **初回起動直後の鍵生成確認（Secure Boot = Disabled または Setup Mode で起動）**:
   ```bash
   sudo sbctl status
   sudo sbctl verify
   ```
   `/var/lib/sbctl/keys` が作成され、`/boot/EFI/BOOT/BOOTX64.EFI` 等が署名済みであることを確認します。
3. **ASUS BIOS で Setup Mode へ移行**:
   - 再起動して UEFI BIOS（`Del` / `F2`）を開く
   - `Boot` → `Secure Boot` → `OS Type` を `Windows UEFI mode` に設定
   - `Key Management` → `Clear Secure Boot Keys` を実行（UEFI が **Setup Mode** になる）
   - 保存して再起動し、NixOS を起動する
4. **鍵の登録と Secure Boot 有効化**:
   ```bash
   sudo sbctl enroll-keys --microsoft --firmware-builtin
   rebuild galleria
   sudo sbctl verify
   ```
   再起動して BIOS で Secure Boot が `Enabled / User Mode` になっていることを確認し、NixOS と Windows 11 の両方が起動することを確かめます。最後に NixOS 側で `sudo sbctl status` が `Secure Boot: Enabled` / `Setup Mode: Disabled` になっていれば完了です。
5. **（復旧メモ）`panicOnChecksumMismatch` で Limine が停止した場合**:
   カーネル更新の途中中断などで `limine.conf` と `BOOTX64.EFI` 内のチェックサムが食い違った場合は、NixOS Live USB（Secure Boot 一時 Disabled）から Disk 3 のサブボリュームと `/boot` を `/mnt` へマウントし、`nixos-enter --root /mnt` または再インストール手順で `nixos-rebuild boot --flake .#galleria` を実行して再署名・再 enroll してください。

### 3.3 `hardware-configuration.nix` の反映と初回ビルド

- **専用インストーラ (`scripts/install-galleria-nixos.sh`) を使った場合**:
  Btrfs サブボリュームオプション（`compress=zstd:1,noatime,discard=async,space_cache=v2`）・実 UUID・`vmd` をマージ済みの `hosts/galleria/hardware-configuration.nix` が生成され、`nixos-install` まで完了しています。**ここで `nixos-generate-config` を素で上書きしないでください。** 初回ログイン後、`~/MySettings` で生成済み `hosts/galleria/hardware-configuration.nix` の差分を確認して Git にコミットしておきます。
- **手動パーティション作成（インストーラ未使用）時の代替手順**:
  Live USB 上で `/mnt` にマウントした状態から `nixos-generate-config --root /mnt --show-hardware-config` を参照し、既存の `hosts/galleria/hardware-configuration.nix` の UUID と `boot.initrd.availableKernelModules`（`vmd` を必ず残す）だけを更新したうえで `nixos-install --root /mnt --flake .#galleria` を実行します。

```bash
# NixOS 初回起動後（通常運用時）の再適用コマンド:
rebuild galleria
```

- `hosts/<name>/` を作れば flake は自動でホストを見つけます（[architecture.md](architecture.md)）。`flake.nix` の書き換えは不要です。
- 適用後は再起動し、greetd（tuigreet）+ Hyprland でログインできることを確認してください。ログインできない場合は `mitac` のパスワード設定（README のパターン B の手順）を先に行ってください。
- 初回ログイン直後に `hyprctl monitors` で出力名・EDID（`desc:`）・リフレッシュレートを確認し、[1.3](#13-モニタ3画面) の `monitor` ルールを実測値で確定させてください。

### 3.4 NTFS データディスク（D: / E: / F:）のマウント

NTFS は Linux の `ntfs3` ドライバで読み書きできます。マウント前に、Windows 側で次が済んでいることを必ず確認してください。

1. **Windows の「高速スタートアップ」を無効にする。** 有効なまま NTFS を Linux から読み書きすると、次回 Windows 起動時のファイルチェックやデータ不整合の原因になります。（コントロールパネル → 電源オプション →「高速スタートアップを有効にする」のチェックを外す。あわせて `powercfg /hibernate off` で休止を無効にしておくと確実です。）
2. Windows 側で一度正常にシャットダウン（再起動ではなくシャットダウン）してから、ディスクを取り外す／電源を切ること。

マウントは UUID で宣言します（デバイス名は変わりやすいため使わない）。

```bash
# UUID を確認（対象のパーティションを指定）
sudo blkid /dev/nvmeXn1p1   # E:（SN770）など、デバイス名は lsblk -f で特定する
lsblk -f
```

```nix
# hosts/galleria/hardware-configuration.nix の宣言例
# （NTFS の UUID はハイフン無しの 16 桁 hex — 必ず `sudo blkid` の実測値に差し替え）
fileSystems."/mnt/data-d" = {
  device = "/dev/disk/by-uuid/<D-NTFS-UUID>"; # D:（DT02ABA400 4TB）
  fsType = "ntfs3";
  options = [ "uid=1000" "gid=100" "umask=022" "noatime" "nofail" "windows_names" "iocharset=utf8" "prealloc" ];
};
fileSystems."/mnt/games-ai" = {
  device = "/dev/disk/by-uuid/<E-NTFS-UUID>"; # E:（SN770 2TB）
  fsType = "ntfs3";
  options = [ "uid=1000" "gid=100" "umask=022" "noatime" "nofail" "windows_names" "iocharset=utf8" ];
};
fileSystems."/mnt/backup-f" = {
  device = "/dev/disk/by-uuid/<F-NTFS-UUID>"; # F:（BUFFALO HD-LCU3 3TB USB）
  fsType = "ntfs3";
  options = [
    "uid=1000" "gid=100" "umask=022" "noatime" "nofail" "windows_names" "iocharset=utf8"
    "x-systemd.automount" "x-systemd.idle-timeout=5min" "x-systemd.device-timeout=10s"
  ];
};
```

- `uid` / `gid` は `mitac` ユーザーのものに合わせてください（`id mitac` で確認）。
- **Disk 1（D: HDD）のスピンダウン**: 20 分アイドルで止める設定（`hdparm -S 240`）は Linux 側でも維持します。systemd のサービスや udev ルールで対象 SATA ディスクに適用してください（USB HDD の F: には `hdparm` が効かない場合があるため、適用は SATA の D: のみに限定する）。
- **Steam / Heroic のライブラリ**: `E:` を NTFS のまま Steam ライブラリにすると、所有権・記号リンク周りで問題が出やすいです。まず読み取りと起動確認をし、ゲームごとに都合を見て、常用するタイトルは Linux 側のディスクへコピーする判断も視野に入れてください。

### 3.5 エディタ拡張の一括導入

VS Code（39 個）/ Cursor（41 個）の拡張は、Windows 側のプロファイルを持ち込む代わりに一括導入コマンドで揃えます。

```bash
galleria-install-editor-extensions   # VS Code 39個 / Cursor 41個 を一括導入
```

- 実行前に対象エディタのバージョンと拡張ストアへの接続を確認してください。オフライン環境では拡張の取得に失敗します。
- 導入後は拡張の一覧（個数）と、主要拡張（テーマ・LSP・Git 系）が実際に有効化されていることを目視確認してください。個数だけ合っていて有効化されていない場合は、各エディタの再起動で解消することが多いです。
- Windows 側の Cursor `settings.json` に平文で残っていたキーの扱いは [4.3](#43-セキュリティ推奨事項) を参照。**キーの値を NixOS 側に持ち込む手順はここには含めません。**

### 3.6 Vivaldi の拡張と表示設定の移行

| 項目 | 移行方法 |
|------|----------|
| 拡張機能 24 件（同梱 1 件含む） | Vivaldi Sync で同期するか、`~/.config/galleria/vivaldi-extensions.txt` を参照して Linux 版で手動再導入する |
| 縦タブ（幅 250px） | 新規プロファイルでタブの表示位置を「縦（左）」にし、幅を 250px に設定し直す |
| ワークスペース | Vivaldi Sync で同期される場合は Sync 経由、されない場合は手動で作り直す |

- Vivaldi のプロファイルは Linux では `~/.config/vivaldi/` 配下になります。Windows 側のプロファイルフォルダをそのままコピーしても拡張のネイティブ部分や内部パスが合わず壊れやすいため、**Sync か手動再導入を基本**にしてください。
- 縦タブ幅 250px とワークスペースの構成は、3 画面のうちメイン（論理 2560x1440）に Vivaldi を置く前提で再現するのが目安です。拡張は `~/.config/galleria/vivaldi-extensions.txt` の一覧と照合し、未導入が無いことを確認してください。

### 3.7 ローカル LLM / 生成 AI モデルの配置

AI モデルは容量が大きいため、配置場所を先に決めてからパスを合わせます。

| Windows 側 | NixOS 側の受け皿 |
|------------|-------------------|
| `E:\lmstudio`（LM Studio のモデル） | NTFS マウント（`/mnt/games-ai`）経由で参照するか、Linux ディスクへコピー |
| `E:\exl3-models`（ExLlamaV3 系モデル） | 同上。頻繁に読むモデルは Linux ディスク側コピーが高速 |
| `E:\ComfyUIRes`（ComfyUI の生成リソース） | 同上 |

- 実行系は `galleria-ai-stack` を使います（llama.cpp / TabbyAPI 系の Linux 版）。モデルパスの設定はマウント先（`/mnt/games-ai/...`）かコピー先に合わせて書き換えてください。
- **VRAM 12 GiB の制約（重要）**: LM Studio 相当のランタイムと TabbyAPI は **同時に起動しないでください**。どちらか一方だけを起動し、切り替えるときは先に止める運用にします。ComfyUI をGPU で動かすときも、LLM 側を止めてからにしてください。VRAM が足りないまま無理に同時起動すると OOM で落ちます。
- NTFS 経由は読み込みがやや遅くなる場合がありますが、Disk 0 は Windows 専用、Disk 3（128 GB）は OS/Nix store で容量が限られるため、原則として `E:`（`/mnt/games-ai`）から直接参照し、常用する小型モデルだけ容量に余裕を見て Linux 側へコピーしてください。

### 3.8 商用フォントのローカル配置

商用フォントはライセンス上 Git に含めません。すべて実機への手動配置です。

| フォント | 配置先 | 備考 |
|----------|--------|------|
| ヒラギノ OTF（Hiragino） | `~/.local/share/fonts/hiragino-otf/` | ディレクトリが存在すると `rebuild` が自動で `--impure` を付ける（`lib/machine.nix` の `hiraginoDir`） |
| モリサワ / LETS（実測 5,507 ファイル / 17.46 GiB、うち `_0` 重複 3.0 GiB） | ライセンス条件を確認のうえ必要書体のみ `~/.local/share/fonts/` へ配置（128 GB SSD の `@home` に丸ごとコピーすると容量を圧迫するため選別推奨） | Git 追跡禁止。`~/MySettings` 配下に置かないこと |

```bash
# 補助スクリプトで Windows C: のユーザーフォントを安全に取り込む（まずは --dry-run 推奨）
galleria-import-windows-fonts --dry-run /mnt/windows-c/Users/Mitac/AppData/Local/Microsoft/Windows/Fonts
galleria-import-windows-fonts /mnt/windows-c/Users/Mitac/AppData/Local/Microsoft/Windows/Fonts           # Hiragino OTF のみ抽出
# ライセンス確認済みの場合のみ `_0` 重複（約 3.0 GiB）を除外して一括コピー:
# galleria-import-windows-fonts --all-dedup /mnt/windows-c/Users/Mitac/AppData/Local/Microsoft/Windows/Fonts

# 配置後の確認
fc-list | grep -i hiragino
fc-list | grep -i morisawa
```

- Hiragino が未配置の初回ビルドは Noto CJK でビルドされます。配置後に `rebuild` すると同梱されるため、フォントの見た目が変わるのは配置後です。
- モリサワ / LETS は容量が大きいため、コピー元（Windows 側のフォントフォルダ）とコピー先を間違えないでください。**Git の管理下（`~/MySettings` 配下）には絶対に置かない**でください。

### 3.9 `vaio` / `chromebook` からの Nix リモートビルド

これまで Windows の WSL2（`galleria-mitac`）をビルダーにしていた向きとは逆に、今度は **vaio / chromebook 側から galleria（NixOS）をビルダーとして使う** 形になります。galleria はデスクトップ本体として常駐するため、重いビルドの逃がし先として使えます。

- galleria 側: `sshd` を **ポート 22 と 2222 の両方** で待ち受けます（22 は通常の SSH、2222 は従来の WSL ビルダー向けポートを引き継ぐ形）。`id-wsl-builder.pub`（このリポジトリで既に使っているビルダー用公開鍵）を `authorized_keys` に許可済みの状態にしておきます（配布手順は README のリモートビルダー節）。
- vaio / chromebook 側: ビルダー定義の `hostName` と SSH ポート、`publicHostKey`（ホスト鍵のピン留め）を galleria（NixOS）のものに更新します。
- **ホスト鍵の更新に注意**: 旧 Windows / WSL 時代のホスト鍵が `known_hosts` やビルダー定義にピン留めされていると、NixOS 化後に接続が「鍵が一致しない」で弾かれます。ホスト鍵は必ず galleria 実機から取得し直し（`ssh-keyscan`）、古いエントリを置き換えてからビルドを試してください。取得は信頼できる経路（LAN 内の同一ネットワーク、または Tailscale 経由）で行い、取得した鍵が実機の表示と一致するか確認してください。
- galleria 自身がビルド機としてのロールを持つため、通常の `rebuild` はローカルビルドで完結します。vaio / chromebook から `rebuild --remote` 相当で逃がすのは「vaio が重いビルドで止まる」場面用、と割り切ってください。

---

## 4. シークレット（agenix）＆再ログインチェックリスト

この節は **キー名と手順のみ** を挙げます。秘密値は本書にもリポジトリにも書きません。

### 4.1 agenix で暗号化・同期すべきもの

既存ホスト（vaio / chromebook）と共有するマスター鍵体系のまま、galleria 用のファイルを追加／同期します。新規ファイルは `secrets/agenix-rules.nix` の公開鍵ルールへの追加と、秘密の読み込み側（`modules/nixos/core/secrets.nix` 等）への配線が必要です。

| ファイル | 用途 | 状態 |
|----------|------|------|
| `secrets/lan-mouse-galleria.pem.age` | Lan Mouse の galleria 用証明書（greetd の受信側） | **新規作成**。`lib/lan-mouse.nix` にピン留め済みの `galleria-mitac` フィンガープリントと一致する秘密鍵を暗号化する（新規鍵を作る場合は `lib/lan-mouse.nix` 側のフィンガープリントも更新すること） |
| `secrets/opencode-service.json.age` | OpenCode のサービス設定 | 既存ファイルを共有（要 galleria での再ログインは [4.2](#42-再ログイン再ペアリングが必要なもの)） |
| `secrets/rclone-conf.age` | Restic バックアップ先（Google Drive）の OAuth 設定 | 既存ファイルを共有 |
| `secrets/restic-home-password.age` | Restic の暗号化パスワード | 既存ファイルを共有（**新しいパスワードを作らない**。既存バックアップを読める鍵を維持する） |
| `secrets/tailscale-authkey.age` | Tailscale の認証鍵 | 既存ファイルを共有。ただし galleria のデバイスとしての登録は [4.2](#42-再ログイン再ペアリングが必要なもの) |
| `secrets/gh-hosts.yml.age` | GitHub CLI の認証情報 | 既存ファイルを共有 |
| `secrets/user-env.age` | ユーザー環境変数（下記キー名） | 既存ファイルを共有。中身のキーは galleria でも同じ名前で読む |

`secrets/user-env.age` に含めるキーの名前（値は書かない）:

- `LMSTUDIO_API_KEY`
- `TABBYAPI_API_KEY`
- `OPENCODE_API_KEY`
- `GOOGLE_API_KEY`
- Hugging Face トークン類

手順の骨子:

1. galleria 用の新規ファイル（`lan-mouse-galleria.pem.age`）を既存マスター鍵で暗号化し、`secrets/agenix-rules.nix` にルールを追加する。
2. 既存の `.age` ファイルはそのまま共有し、新しいマスター鍵は作らない（Bitwarden の `agenix-master-key` → `/etc/agenix/master.key` の既存経路を使う。手順は README の「宣言的シークレットの展開」）。
3. 配線（秘密の読み込み定義）を追加して `rebuild` し、`/run/agenix/*` に各秘密が複号されることを確認する（中身は見ない。存在とパーミッションだけ確認）。

### 4.2 再ログイン・再ペアリングが必要なもの

設定ファイルで自動展開されるものと異なり、こちらは **デバイス単位のセッション** なので galleria でもう一度ログイン／ペアリングが必要です。

| 対象 | 手順・注意点 |
|------|--------------|
| Tailscale | デバイス名 `galleria-mitac` として再登録し、exit node として使えるようにする（サブネット広告の要否も合わせて確認） |
| Cloudflare WARP | `warp-cli registration new` → `warp-cli connect` で再登録 |
| Syncthing | フォルダ ID `dosei-aw-galleria`（デバイス名 `galleria-mitac`）として登録し、**接続先（`gmktek` 側）で新しいデバイス ID を承認する**。承認が無いと同期が始まらない |
| Sunshine（ホスト配信） | Web UI（`https://localhost:47990`）にログインしてペアリングし直す。Parsec / AnyDesk 側のホスト登録も更新する |
| T3 Code / Codex / Claude / Antigravity / Cursor / Grok Bot | 各ツールの初回認証（ブラウザ OAuth 等）を行い直す。T3 Code の Antigravity バイナリ設定はこの flake が同期する |
| Steam / Heroic / Modrinth | 各ランチャーに再ログイン。Steam のライブラリは `E:`（NTFS）参照の可否を確認（[3.4](#34-ntfs-データディスク-dmef-のマウント)） |
| Bitwarden | `rbw login` で再ログイン（agenix マスター鍵の取得経路） |
| Discord | 再ログイン |
| Obsidian | 再ログイン（Vault の同期設定も確認） |
| Spotify | 再ログイン |
| Vivaldi Sync | 再ログインして拡張・設定を同期（[3.6](#36-vivaldi-の拡張と表示設定の移行)） |
| WhatPulse | 再ログイン（Linux 版のプロファイルで） |
| LocalSend | alias `Fantastic Cherry` で再登録し、ファイアウォール（53317）を開く |
| Samba `photos` 共有 | `sudo smbpasswd -a mitac` で `gmktek` 側 `/etc/win-credentials` と一致するパスワードを設定し、ルータで `galleria` の DHCP IP を `192.168.1.33` に固定する |
| WebMirror Basic 認証 | `~/.config/webmirror/basic_auth`（`chmod 600`、1 行 `user:password`）を配置し、`systemctl --user restart webmirror` で起動確認する |

Bluetooth のペアリングもデバイスごとに必要です。[1.5](#15-ネットワーク--bluetooth--周辺機器) のとおり、内蔵と USB のどちらを使うかを先に決めてからペアリングし直してください。

### 4.3 セキュリティ推奨事項

Windows 側の監査で、次が平文で保存されていたことが分かっています。**これらの値は NixOS 側には持ち込んでいません。**

- Windows 側の Cursor `settings.json` に平文で保存されていた **`animoApiKey`** と、`~/.agi/.env` に平文で保存されていた **`ANIMO_API_KEY`**
- `~/.ssh/config` のコメント内に書かれていたパスワード類

推奨対応:

1. **`animoApiKey` / `ANIMO_API_KEY` はローテーション（再発行）してください。** 平文で残っていた期間があるため、移行を機に古いキーは無効化し、新しいキーは agenix（`user-env.age` 等）経由でのみ galleria に渡してください。値を本書やチャット、Git に書かないでください。
2. **`~/.ssh/config` のコメント内のパスワードもローテーションし、コメントから削除してください。** SSH 設定ファイルにパスワードを書く運用は今後もしないでください（鍵認証に切り替える）。
3. Windows 側に平文のまま残したファイル（Cursor の `settings.json`、`~/.agi/.env`、SSH 設定）は、移行完了後の早い段階で削除／無効化してください。Windows をデュアルブートで残す場合も同様です。
4. NixOS 側の秘密はすべて agenix 経由に統一し、平文ファイルを新規に作らないでください。新規に秘密を扱う場合は [4.1](#41-agenix-で暗号化同期すべきもの) の手順で `.age` 化してから配線します。

---

## 5. 導入後の検証チェックリスト

初回ログイン後に次を順に確認します。失敗した項目は原因を切り分けてから先へ進んでください。

```bash
# ハードウェア認識
lsblk -f                                  # 全ディスクとファイルシステムを確認（Disk 3 の状態含む）
lspci -nn | grep -i -E 'vga|3d|network'   # GPU / NIC / 無線が Linux から見えること
nvidia-smi -L                             # RTX 4070 SUPER と VRAM 12GB を確認
smartctl -a /dev/nvmeXn1                  # SMART（Disk 3 のデバイス名に読み替え）

# モニタ（[1.3](#13-モニタ3画面)）
hyprctl monitors -j                       # 出力名・desc:・144Hz・VRR を確認

# Secure Boot / センサー / ネットワーク / 電源
sudo sbctl status                         # Secure Boot: Enabled, Setup Mode: Disabled
sudo sbctl verify                         # すべての EFI バイナリが署名済みであること
sensors                                   # nct6775 (B760M-AJ D4 ファン・温度) が出ること
ip link                                   # Realtek 2.5GbE と AX201 の両方
sudo ethtool enpXsY | grep -E 'Wake-on|EEE' # WoL が g、EEE が disabled であること
backup audit 40                           # バックアップ対象に巨大キャッシュ/モデルが漏れていないこと

# オーディオ / 周辺機器
wpctl status                              # PipeWire の入力・出力（RNNoise 仮想マイク含む）
lpstat -p                                 # MFC-J6583CDW が CUPS に登録されていること
sane-find-scanners                        # airscan（eSCL）でスキャナが見えること
bluetoothctl list                         # Bluetooth アダプタが1つに絞れていること
lsusb | grep -E '046d|2357|0b05|0853'      # Logitech / TP-Link / ASUS LED / REALFORCE
```

- [ ] `nvidia-smi` でエラーなく認識し、CUDA のサンプル（または `galleria-ai-stack` の起動確認）が通る
- [ ] 3 画面がすべて正しい解像度・リフレッシュレートで表示され、メインの 150% スケールが崩れていない
- [ ] NTFS の D: / E: / F: が読み書きでき、Windows 側の高速スタートアップが無効であることを確認済み
- [ ] Disk 3（SUNEAST SE800 128GB）が 1 GiB ESP + Btrfs サブボリューム (`@`/`@home`/`@nix`/`@var-log`, `compress=zstd:1`) で構成され、`compsize /nix/store` で圧縮が効いている
- [ ] Limine Secure Boot の鍵登録（`sudo sbctl enroll-keys --microsoft --firmware-builtin`）を完了し、`sudo sbctl status` で `Secure Boot: Enabled` かつ Windows 11 とのデュアルブートが両方起動する
- [ ] `backup audit 40` で LLM モデル・ゲーム・VM・SDK キャッシュが Restic 対象外であることを確認済み
- [ ] Disk 1（HDD）のスピンダウン（`hdparm -S 240` 相当）が効いている
- [ ] VS Code 39 個 / Cursor 41 個の拡張が導入され、有効化されている
- [ ] Vivaldi の拡張 24 件（`~/.config/galleria/vivaldi-extensions.txt`）が揃い、縦タブ幅 250px とワークスペースが再現されている
- [ ] Hiragino とモリサワ / LETS が `fc-list` で見え、Git 管理下にフォントが無い
- [ ] ローカル LLM が起動し、LM Studio 相当と TabbyAPI を同時起動しない運用が守られている
- [ ] Tailscale（`galleria-mitac`、exit node）/ WARP / Syncthing（フォルダ `dosei-aw-galleria` / デバイス `galleria-mitac` の承認）がつながる
- [ ] Sunshine の Web UI（`https://localhost:47990`）にログインでき、配信のペアリングが直っている
- [ ] 4.2 の再ログイン項目（Steam / Heroic / Modrinth / Bitwarden `rbw login` / Discord / Obsidian / Spotify / Vivaldi Sync / WhatPulse / LocalSend `Fantastic Cherry` / 各種 AI エージェント）を実施済み
- [ ] 4.3 のローテーション（`animoApiKey` / `ANIMO_API_KEY`、SSH コメント内パスワード）を実施し、平文ファイルの削除を済ませた
- [ ] vaio / chromebook から galleria への Nix リモートビルドが通り、ホスト鍵のピン留めを実機のものに更新済み
- [ ] WoL（Realtek 2.5GbE、`wol g`）でシャットダウン状態から起動できる

問題が起きたときは、まず端末のログ（`journalctl`）と `hyprctl monitors` / `nvidia-smi` の出力を確認し、README の該当節と本書の該当項を突き合わせてから判断してください。推測で設定を変えず、ログの裏付けを取ることを優先します。
