# Global Rules

## GitHub 外部リポジトリへの Issue / PR 作成前の確認

- GitHub において、ユーザー自身のアカウント（`mitac31709`）およびユーザーが所属する Organization 以外の**他人のリポジトリ**に対して Issue や Pull Request を作成・投稿する場合は、**必ず投稿前にタイトル・本文・ラベル・対象リポジトリ等の内容をユーザーに提示し、明示的な確認（承認）を得てから実行すること**。
- 対象リポジトリがユーザー自身または所属 Organization のものか不明な場合は、投稿前に `gh api user` および `gh api user/orgs` で確認すること。
- 確認を得る前に `gh issue create` / `gh pr create` や同等の GitHub API / MCP ツールで外部リポジトリへ直接作成・投稿してはならない。

## サブエージェントのコスト最適化（Antigravity / T3 Code）

- 広範囲なコードベース探索、複数ファイルにまたがる調査、ログ確認、独立した定型サブタスクは、メインモデルのコスト削減のため積極的にサブエージェントへ委譲すること。1ステップの単純な確認や小さな編集は直接行う。
- T3 Code 上の Antigravity から委譲する場合は、ネイティブの `invoke_subagent` ではなく `delegate_task` を使い、`target: { providerInstanceId: "opencode", model: "<free-model>" }` を指定すること。
- スレッド内の最初の `delegate_task` の前に一度 `orchestrator_capabilities`（例: `search: "free"`）を呼び、単一モデルに固定せず、利用可能な OpenCode 無料枠モデル（`opencode/*-free`）からタスク内容に適したモデルを選ぶこと。
