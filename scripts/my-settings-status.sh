#!/usr/bin/env bash
# Compare the live MySettings checkout with the source the running system was
# built from. The system embeds its own flake narHash/revision at build time
# (environment.etc."mySettings/build.json" in flake.nix), so dirty worktrees are
# compared by content, not just by commit. Writes
# $XDG_RUNTIME_DIR/my-settings-status.json for Colorshell (does not mutate the
# flake, the checkout, or the system).
set -u

# Packaged command passes the checkout. A direct ./scripts run uses this tree.
if [[ $# -ge 1 && -f "${1}/flake.nix" ]]; then
  root=$1
  shift
else
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
if [[ ! -f "$root/flake.nix" ]]; then
  echo "my-settings-status: checkout not found: $root" >&2
  exit 1
fi
cd "$root" || exit 1

status_file="${XDG_RUNTIME_DIR:-/tmp}/my-settings-status.json"
# Written by flake.nix at build time; absent on systems older than this check.
build_info="${MY_SETTINGS_BUILD_INFO:-/run/current-system/etc/mySettings/build.json}"

sys_hash=""
sys_rev=""
if [[ -r "$build_info" ]]; then
  sys_hash="$(jq -r '.narHash // empty' "$build_info" 2>/dev/null || true)"
  sys_rev="$(jq -r '.shortRevision // .revision // empty' "$build_info" 2>/dev/null || true)"
fi

repo_rev="$(git rev-parse --short HEAD 2>/dev/null || true)"
dirty=0
if [[ -n "$(git status --porcelain 2>/dev/null)" ]]; then
  dirty=1
fi
dirty_label=""
((dirty == 1)) && dirty_label=" (dirty)"

# Ask Nix for the narHash it would use for the current checkout (tracked files
# only, exactly like nixos-rebuild). --no-write-lock-file keeps this read-only.
repo_hash=""
if meta="$(timeout 90 nix flake metadata --json --no-write-lock-file "$root" 2>/dev/null)"; then
  repo_hash="$(printf '%s\n' "$meta" | jq -r '.locked.narHash // empty' 2>/dev/null || true)"
fi

state="unknown"
tooltip=""
human=""
if [[ -z "$sys_hash" ]]; then
  printf -v tooltip 'MySettings: 適用状態を判定できません\nこのシステムは比較用のビルド情報を持っていません\n作業ツリー: %s%s\nrebuild すると次回から判定できます' "${repo_rev:-?}" "$dirty_label"
  printf -v human 'MySettings: 判定不能（システムにビルド情報なし）\n  このシステムは比較用のビルド情報を持ちません。rebuild 後に判定できます。\n  作業ツリー: %s%s' "${repo_rev:-?}" "$dirty_label"
elif [[ -z "$repo_hash" ]]; then
  printf -v tooltip 'MySettings: 作業ツリーを取得できません\nnix flake metadata に失敗しました\nシステム: %s' "${sys_rev:-?}"
  printf -v human 'MySettings: 判定不能（nix flake metadata 失敗）\n  システム: %s' "${sys_rev:-?}"
elif [[ "$sys_hash" == "$repo_hash" ]]; then
  state="applied"
  printf -v tooltip 'MySettings: 適用済み\nシステムと作業ツリーは同じ（%s）\n左クリックで rebuild / 右クリックで再確認' "${sys_rev:-?}"
  printf -v human 'MySettings: 適用済み（システム = 作業ツリー: %s）' "${sys_rev:-?}"
else
  state="pending"
  printf -v tooltip 'MySettings: 未適用（要 rebuild）\nシステム: %s\n作業ツリー: %s%s\n左クリックで rebuild / 右クリックで再確認' "${sys_rev:-?}" "${repo_rev:-?}" "$dirty_label"
  printf -v human 'MySettings: 未適用 — システム %s / 作業ツリー %s%s\n  rebuild でこのツリーを適用できます。' "${sys_rev:-?}" "${repo_rev:-?}" "$dirty_label"
fi

printf '%s\n' "$human"

dirty_json=false
((dirty == 1)) && dirty_json=true
json_out="$(
  jq -cn \
    --arg state "$state" \
    --arg tooltip "$tooltip" \
    --arg sys_rev "$sys_rev" \
    --arg repo_rev "$repo_rev" \
    --arg sys_hash "$sys_hash" \
    --arg repo_hash "$repo_hash" \
    --argjson dirty "$dirty_json" \
    --argjson checked_at "$(date +%s)" \
    '{
      state: $state,
      same: ($state == "applied"),
      systemRevision: $sys_rev,
      repoRevision: $repo_rev,
      dirty: $dirty,
      systemNarHash: $sys_hash,
      repoNarHash: $repo_hash,
      checkedAt: $checked_at,
      tooltip: $tooltip
    }'
)"

tmp="${status_file}.tmp.$$"
printf '%s\n' "$json_out" >"$tmp" && mv -f "$tmp" "$status_file"
exit 0
