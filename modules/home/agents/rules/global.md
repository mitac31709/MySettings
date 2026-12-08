# Global Rules

## GitHub 外部リポジトリへの Issue / PR 作成前の確認

- GitHub において、ユーザー自身のアカウント（`mitac31709`）およびユーザーが所属する Organization 以外の**他人のリポジトリ**に対して Issue や Pull Request を作成・投稿する場合は、**必ず投稿前にタイトル・本文・ラベル・対象リポジトリ等の内容をユーザーに提示し、明示的な確認（承認）を得てから実行すること**。
- 対象リポジトリがユーザー自身または所属 Organization のものか不明な場合は、投稿前に `gh api user` および `gh api user/orgs` で確認すること。
- 確認を得る前に `gh issue create` / `gh pr create` や同等の GitHub API / MCP ツールで外部リポジトリへ直接作成・投稿してはならない。
