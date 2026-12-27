---
name: nix-config-refactor
description: >-
  NixOS/home-manager の flake 設定リポジトリ（例:
  MySettings）を、ビルド結果を変えずにリファクタリング・掃除するときに使う。orch-refine-code・ponytail・awesome-copilot
  refactor-plan/refactor の手順と、deadnix・statix・nixfmt・nvd を組み合わせる。
---
# Nix設定リポジトリのリファクタリング

目的: 生成されるシステム（toplevel）を変えずに、構造・読みやすさ・重複・デッドコードを改善する。振る舞いを変える変更（パッケージ追加・削除、設定値変更）はこのスキルの対象外。混ぜない。

## 組み合わせるスキル（入っていれば読む。なければ下の要点で代用）
- **ECC `orch-refine-code`**（affaan-m/ECC `skills/orch-refine-code/SKILL.md`）: 全体の流れ。先に安全網が緑か確認 → 計画（Gate 1）→ 小さく変更・毎回確認 → レビュー → `refactor:` コミット（Gate 2）。Nixでは「テスト」の代わりに **nvd差分ゼロ** を安全網にする。
- **awesome-copilot `refactor-plan`**（github/awesome-copilot `skills/refactor-plan/SKILL.md`）: 複数ファイルにまたがるときは、編集前に計画を出し、確認を待つ。
- **awesome-copilot `refactor`**（同 `skills/refactor/SKILL.md`）: 小さな手順、1回に1種類の変更、リファクタと機能変更を混ぜない。
- **ponytail**（DietrichGebert/ponytail `skills/ponytail/SKILL.md`）: 最小の変更。頼まれていない抽象化、mkOption化、ラッパー、「将来用」モジュールを作らない。削除は追加より良い。既存のディレクトリ構成と規約に従う。

## ツール（インストール不要、`nix run nixpkgs#<tool> -- ...` で実行できる）
- `deadnix`: 未使用の引数・let束縛・lambda引数を検出する。`deadnix .` で確認、`deadnix -e .` で削除。モジュール引数（`{ config, pkgs, lib, ... }:`）の削除は `--no-lambda-pattern-names` を検討する。
- `statix`: アンチパターン（`with` の多用、冗長な `if`、`x = x;` の代わりに `inherit` を使える箇所など）。`statix check .` で確認、`statix fix .` で修正。
- `nixfmt`: 公式フォーマッタ。`nixfmt $(git ls-files '*.nix')`、flakeに formatter があれば `nix fmt`。
- `nvd`: 2つのシステムclosureのパッケージ差分を比べる。より細かく見るなら `nix-diff`（derivationの差分）。

## 手順

### 0. 準備（何も編集しない）
1. `git status` がクリーンか確認し、作業ブランチを切る。
2. 対象ホストを `nix flake show` / `nixosConfigurations` から列挙する（home-manager単体構成も）。
3. **ベースライン**を全ホストでビルドする:
   `nix build .#nixosConfigurations.<host>.config.system.build.toplevel -o /tmp/base-<host>`
   ビルドできないホストがあれば、そこで止めて報告する（壊れた状態はリファクタしない）。
4. 現状の指摘を集める: `deadnix .`、`statix check .`、`nixfmt --check`（未整形ファイル）。

### 1. 計画（Gate 1）
`refactor-plan` の形式で出す: 現状、目標、影響ファイル表、フェーズ、各フェーズの確認方法、ロールバック、リスク。おすすめの順番:
1. フォーマットだけ（nixfmt）。**単独コミット**にし、ほかの変更と混ぜない。
2. deadnix による機械的な削除。
3. statix の機械的な修正。
4. 手作業の構造変更（重複の統合、ファイル分割と移動、importの整理）。ponytailの基準で、本当に必要なものだけ。
計画を出したらユーザーの確認を待つ。

### 2. 実施（小さく、毎回確認）
各ステップのあとで:
1. `nix flake check`（あれば）。
2. 影響する全ホストを再ビルドする: `nix build ...toplevel -o /tmp/new-<host>`
3. `nvd diff /tmp/base-<host> /tmp/new-<host>` で差分ゼロを確認する。厳密には `readlink` でstoreパスが同一なら完全一致。パスが違うときは `nix-diff` で原因を見る（コメントや整形だけなら通常は同一パスになる）。
4. 差分が出たら、そのステップを戻すか原因を説明する。意図しない差分はリファクタではない。
5. 1論理変更ごとに `refactor: ...` でコミットする（フォーマットは `style: nixfmt` でもよい）。

注意:
- deadnix/statix の自動修正も鵜呑みにせず、diffを読む。`specialArgs` 経由の引数や、`imports` で暗黙に使われる引数を消していないか確認する。
- `hardware-configuration.nix` など自動生成ファイルは対象外にする。
- ホスト固有の分岐を共通化するときは、全ホストでnvd差分ゼロを確認する。
- 秘密情報（sops/agenixのファイル）には触らない。

### 3. 仕上げ（Gate 2）
1. 最終確認: 全ホストで nvd 差分ゼロ、`deadnix`・`statix check` の残件、`nix flake check` が通ること。
2. コミットまたはPRの前に、要約をユーザーに出して確認を待つ: 変えたこと、消したもの、残した指摘とその理由、確認できなかったホスト。
3. 適用（`nixos-rebuild switch`）はユーザーが判断する。勝手にswitchしない。

## 報告フォーマット
- フェーズごとのコミット一覧
- ホストごとの nvd 結果（差分ゼロか、差分の内容）
- deadnix / statix の 前→後 件数
- 見送ったもの、確認できなかったこと、リスク（ponytail流に1〜2行）
