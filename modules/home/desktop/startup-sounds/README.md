# Startup sounds

ランダム起動音（`modules/home/desktop/startup-sound.nix` / `startup-sound` コマンド）に追加する音声ファイルの置き場です。

## 2つの追加方法（どちらも対象になります）

1. **ローカルフォルダ（再ビルド不要・即反映）**
   `~/.local/share/startup-sounds/` に音声ファイルを置いてください。
   （`~/.local/share/startup-sounds/nix` は Nix プリセットへの読み取り専用リンクです）
2. **このディレクトリ（宣言管理・両端末自動同期）**
   この `modules/home/desktop/startup-sounds/` に音声ファイルを置いて `git add` し、`rebuild` してください。

対応拡張子: `.wav`, `.mp3`, `.ogg`, `.oga`, `.opus`, `.flac`, `.m4a`, `.aac`, `.wma`, `.aiff`, `.aif`, `.webm`, `.mka`

## お風呂が沸きましたチャイム

`bath-*.ogg` は [お風呂のメロディー集【新新版】](https://youtu.be/alRIEBuUcKk)（AotonTV）から各メーカーのチャイム部分を切り出し、音量を揃えたものです。動画の表示順に 1 回分ずつ抽出し、旧／古（旧型）のメロディーは含めていません。

- `bath-noritz-new.ogg` — ノーリツ「人形の夢と目覚め」（新）
- `bath-rinnai-canon-new.ogg` — リンナイ「カノン」（新）
- `bath-paloma-new.ogg` — パロマ（新）
- `bath-panasonic-new.ogg` — パナソニック（新）
- `bath-corona.ogg` / `bath-corona-voice.ogg` — コロナ（ふろauto／音声案内）

## 回転寿司 到着音

- `sushiro-arrival.ogg` — スシロー 注文品到着音（[【高音質】スシロー到着放送(到着音)](https://youtu.be/1GxG5WGymKE) から抽出し、前後無音トリミング・音量正規化）
- `hamazushi-arrival.ogg` — はま寿司 お寿司到着メロディー（[【高音質】はま寿司到着メロディー](https://youtu.be/y5SOsa2cZtQ) から抽出し、前後無音トリミング・音量正規化）

## ゲーム起動音

- `genshin-impact-main-theme.ogg` — 原神「Genshin Impact Main Theme」（ログイン画面のメインテーマ）。[Internet Archive の OST コレクション](https://archive.org/details/genshin-impact-music-collection) の音源から、静かな導入のあとにメロディーが入る約30秒を切り出して音量を揃えたもの

## 駅の発車メロディー

JR東日本の定番発車メロディーを前後無音トリミング・音量正規化（-16 LUFS）して収録しています。

- `train-jr-sh1-3.ogg` — JR-SH1-3（[発車メロディーJR-SH1-3](https://youtu.be/5snLQMOpdYQ)）
- `train-jr-sh2-3.ogg` — JR-SH2-3（[発車メロディーJR-SH2-3](https://youtu.be/PbDb8XCppRo)）
- `train-jr-sh3-3.ogg` — JR-SH3-3（[発車メロディーJR-SH3-3](https://youtu.be/UdGjwRUH0s4)）
- `train-seseragi.ogg` — せせらぎ（[山手線 発車メロディー せせらぎ 高音質](https://youtu.be/hlDbtezeBxM)）
- `train-haru.ogg` — 春（[春 new version](https://youtu.be/grs61zBjg9s)）
- `train-water-crown.ogg` — Water Crown（[Water Crown](https://youtu.be/VNLsVVGyhew)）
- `train-gota-del-vient.ogg` — Gota del Vient（[Gota del Vient](https://youtu.be/NX7LKayAhnE)）
