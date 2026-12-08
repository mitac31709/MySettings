---
name: math-explainer-video
description: "数学・理論CS（計算複雑性など）の解説動画を Manim CE＋VOICEVOX＋効果音＋ffmpeg で高品質に作る（台本→絵コンテ・フォント選定→シーン実装→音声→合成→品質チェック、2つの確認ゲート付き）"
version: 1.1.0
author: GitHub Star整理 (Grok Bot)
license: MIT
platforms: [linux, macos, windows]
metadata:
  hermes:
    tags: [Creative, Video, Manim, Math, Education, VOICEVOX, Typography]
    related_skills: [manim-video]
---
# 数学・理論系 解説動画づくり（Manim CE ベース）

目的: 3Blue1Brown 風の「直感→図→定義」の流れで、見応えがあって正確な解説動画を作る。各フェーズの成果物をファイルで残し、ゲートでユーザー確認を取る。

## 使うもの（無ければ導入、導入前に確認）
- 絵: [ManimCommunity/manim](https://github.com/ManimCommunity/manim)（Manim CE）。手本コードは [3b1b/videos](https://github.com/3b1b/videos)（ManimGL 製なので API は CE に読み替える）。
- テロップ・章タイトルを凝る場合のみ: [Remotion](https://github.com/remotion-dev/remotion) と公式 [remotion-dev/skills](https://github.com/remotion-dev/skills)。
- ナレーション: [VOICEVOX/voicevox_engine](https://github.com/VOICEVOX/voicevox_engine)（Docker 等で起動し HTTP API の audio_query → synthesis で WAV 生成）。使用キャラのクレジット表記（例「VOICEVOX:〇〇」）と各キャラ規約を守る。
- 効果音: [LuminaBench/lumina-sfx](https://github.com/LuminaBench/lumina-sfx)（オフライン）。
- 仕上げ: [kajisho5/ffmpeg-skill](https://github.com/kajisho5/ffmpeg-skill)（カット・字幕・ラウドネス・書き出し）。無ければ素の ffmpeg。
- 動きの質感: [emilkowalski/skills](https://github.com/emilkowalski/skills) のアニメーション指針（イージング・タイミング）を参照。
各ツールの使い方は推測せず、README / SKILL.md を読んでから使う。

## Phase 0: 企画（成果物 `plan.md`）
- 対象視聴者（前提知識）、尺、ゴール（見終わった人が説明できること 1〜3 個）、トーン。
- 誤解されやすい点・よくある誤り（例: NP=「多項式時間で解けない」ではない）を列挙。

## Phase 1: 台本（成果物 `script.md`）→ **Gate 1: ユーザー確認**
- 構成: フック（具体的な問い・パズル）→ 直感（具体例・図）→ 形式化（定義・定理）→ 驚き/意外な帰結 → まとめと次への問い。
- 1 シーン = 1 アイデア。各シーンに「ナレーション文」「画面で起きること」「秒数目安」を書く。
- ナレーションは話し言葉で短文。専門用語は初出で言い換え。数式は画面、言葉は直感、と役割分担。
- 事実・定理・計算量は出典（教科書・論文・講義ノート）を `sources.md` に記録。未証明の予想（P≠NP 等）は予想と明言。

## Phase 2: 絵コンテ（成果物 `storyboard.md`）
- シーンごとに主要オブジェクト、色の意味（例: 入力=青、証拠/証明書=黄、帰着の変換=緑）、カメラ・変形の流れ。
- 色・フォント・余白・配置ルールを `style.py`（共通定数）に一元化。

### タイポグラフィ（フォントは妥協しない）
- 役割ごとに選ぶ: 日本語本文・キャプション／日本語見出し・タイトル／数式（LaTeX）／欧文・数字（タブラー数字の有無）／必要なら等幅（擬似コード・入力・証明書の表示）。
- 候補探し: まずユーザーの GitHub スターにあるフォント（pick-tools-from-stars）、次に定番でメンテされている OSS フォント（例: Noto Sans/Serif JP、源ノ角ゴシック・明朝、BIZ UDPGothic、IBM Plex Sans JP、LINE Seed JP、Zen Kaku Gothic New、M PLUS、Inter、数式は Latin Modern／New Computer Modern／STIX Two／Libertinus／Fira Math など）。
- ライセンス（OFL 等）と動画での利用・クレジット条件を一次情報で確認する。商用フォントは原則避け、使うなら理由を書く。
- 日本語テキスト（Pango）と MathTex を並べたときの太さ・x ハイト・ベースラインの釣り合い、字間・行間、暗い背景・1080p での可読性を重視する。
- 比較シートを作る: 代表シーン（タイトル、本文キャプション、数式 1 行、字幕）を 3〜4 組のフォント組み合わせで描いて PNG にし、推薦案と理由を添えてユーザーに選んでもらう。決まったら `style.py` に反映。
- 指定したフォントが本当に効いているか（フォールバックしていないか）を `fc-match`・`fc-list` やレンダー結果で必ず確認する。使用フォントとライセンスは `description.md` のクレジットに残す。

## Phase 3: シーン実装（`scenes/*.py`）
- Manim CE で 1 シーン 1 クラス。共通部品（テープ、オートマトン、集合包含図、グラフ）は `components.py` に。
- まず `-ql` で全シーンを低画質レンダーして流れを確認、最後に `-qh`（または `-qk`）。
- 変形は Transform / ReplacementTransform で「同じものが変わる」ことを見せる。出しっぱなし禁止、不要物は消す。
- 各シーンの最後のフレームを PNG で書き出し、文字のはみ出し・重なり・読めない小ささを目視確認。

## Phase 4: 音声（`audio/`）
- シーンごとに VOICEVOX で WAV 生成（話速・抑揚を統一）。読み間違えやすい語はカナでユーザー辞書か台本側で補正。
- WAV の長さに合わせて Manim の `self.wait()` / run_time を調整（音声長をシーンに渡す）。
- 効果音は「出現・強調・転換」だけに絞り、ナレーションより -12dB 程度下げる。BGM を使う場合はライセンスを確認し、ナレーション中はダッキング。

## Phase 5: 合成と仕上げ（`out/`）
- シーン動画と音声を結合 → 字幕（台本から SRT 生成、タイミングは音声長から）→ ラウドネス正規化（YouTube 向け約 -14 LUFS）→ 1080p60 などで書き出し。
- チャプター（タイムスタンプ）と概要欄テキスト（出典・クレジット含む）を `description.md` に。

## Phase 6: 品質チェック → **Gate 2: ユーザー確認**
- 正確性: 定義・定理・計算量が出典と一致、誤解を招く比喩がない。
- 見やすさ: 文字サイズ、色の一貫性、1 画面の情報量、テンポ（5〜8 秒以上動きがない箇所を潰す）。
- 音: 音割れ・無音区間・音量差、読み間違い。
- 文字: 選んだフォントが全シーンで効いている（豆腐・フォールバックなし）、役割ごとの使い分けと太さが一貫している。
- 権利: 素材・音声・フォントのライセンスとクレジット。
- チェック結果を `review.md` にまとめ、ユーザー OK 後に最終書き出し。公開・アップロードはユーザーの指示なしにしない。

依頼用プロンプトの雛形: references/prompt-template.md
