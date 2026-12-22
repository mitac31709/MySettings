#!/usr/bin/env bash
# Update .deb inputs in flake.nix, custom pkgs/* derivations (except jquake
# pinned at 1.8.4), all flake.lock inputs, and
# locally installed dsh-tui npm globals, then offer an interactive rebuild.
#
# Usage: flake-update [checkout]
set -euo pipefail

if [[ $# -ge 1 && -f "${1}/flake.nix" ]]; then
  root=$1
  shift
else
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi
if [[ ! -f "$root/flake.nix" ]]; then
  echo "flake-update: checkout not found: $root" >&2
  exit 1
fi
cd "$root"

# replace_nix_attr tracks { } depth inside an attrset block so ${...}
# interpolations stay balanced and do not close the block early.

read_gh_token() {
  if [[ -n "${GH_TOKEN:-}" ]]; then
    printf '%s' "$GH_TOKEN"
    return
  fi
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    printf '%s' "$GITHUB_TOKEN"
    return
  fi
  local f
  for f in "${HOME}/.config/gh/hosts.yml" "/run/agenix/gh-hosts.yml"; do
    if [[ -r "$f" ]]; then
      awk '
        /^[^ \t#]/ { in_gh = ($1 == "github.com:") }
        in_gh && /^[ \t]+oauth_token:/ {
          gsub(/["'\'']/, "", $2)
          print $2
          exit
        }
      ' "$f"
      return
    fi
  done
}

gh_token="$(read_gh_token || true)"
gh_curl() {
  if [[ -n "$gh_token" ]]; then
    curl -fsSL -H "Authorization: Bearer $gh_token" "$@"
  else
    curl -fsSL "$@"
  fi
}

replace_nix_attr() {
  local file="$1" block_re="$2" key="$3" val="$4" label="$5"
  local tmp
  tmp="$(mktemp "${file}.tmp.XXXXXX")"
  if ! REPLACE_BLOCK_RE="$block_re" \
    REPLACE_KEY="$key" \
    REPLACE_VAL="$val" \
    REPLACE_LABEL="$label" \
    awk '
      BEGIN {
        block_re = ENVIRON["REPLACE_BLOCK_RE"]
        key = ENVIRON["REPLACE_KEY"]
        val = ENVIRON["REPLACE_VAL"]
        label = ENVIRON["REPLACE_LABEL"]
        in_block = (block_re == "") ? 1 : 0
        depth = 0
        count = 0
        key_prefix_re = "^[[:space:]]*" key "[[:space:]]*=[[:space:]]*\""
      }
      {
        line = $0
        if (block_re != "" && !in_block && line ~ block_re) {
          in_block = 1
          depth = 0
        }
        if (in_block) {
          if (match(line, key_prefix_re)) {
            prefix = substr(line, 1, RLENGTH)
            rest = substr(line, RLENGTH + 1)
            q = index(rest, "\"")
            if (q > 0) {
              line = prefix val substr(rest, q)
              count++
            }
          }
          if (block_re != "") {
            raw = $0
            opens = gsub(/\{/, "{", raw)
            closes = gsub(/\}/, "}", raw)
            depth += opens - closes
            if (depth <= 0) {
              in_block = 0
            }
          }
        }
        print line
      }
      END {
        if (count != 1) {
          printf "flake-update: expected one %s (got %d)\n", label, count > "/dev/stderr"
          exit 1
        }
      }
    ' "$file" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$file"
}

pkg_attr() {
  sed -n "s/^[[:space:]]*${2}[[:space:]]*=[[:space:]]*\"\\([^\"]*\\)\";.*/\\1/p" "$root/pkgs/$1/default.nix" | head -n1
}

prefetch_hash() {
  nix store prefetch-file --json "$@" | jq -r '.hash'
}

echo "==> Checking .deb URLs (UniClipboard / Grok Bot / Orca IDE)"
uc_json="$(gh_curl "https://api.github.com/repos/UniClipboard/UniClipboard/releases?per_page=50")"
uc_meta="$(
  printf '%s\n' "$uc_json" | jq -r '
    [
      .[]
      | select(.draft == false and .prerelease == false)
      | . as $rel
      | ($rel.assets // [] | map(select(.name | test("(linux-amd64|_amd64)\\.deb$"))) | first) as $asset
      | select($asset != null)
      | [($rel.tag_name | sub("^desktop/"; "") | sub("^v"; "")), $asset.browser_download_url]
      | @tsv
    ] | first // empty
  '
)"
IFS=$'\t' read -r uc_ver uc_url <<<"$uc_meta"
if [[ -z "$uc_ver" || -z "$uc_url" ]]; then
  echo "flake-update: could not find UniClipboard stable desktop amd64 .deb release" >&2
  exit 1
fi

grok_bot_url="$(
  curl -fsSL https://cursor.com/download/bot |
    sed -n 's/.*\(https:\/\/downloads\.cursor\.com\/grokbot\/stable\/[^"]*linux\/x64\/grok-bot_[^"]*_amd64\.deb\).*/\1/p' |
    head -n1
)"
if [[ -z "$grok_bot_url" ]]; then
  echo "flake-update: could not parse Grok Bot amd64 .deb URL" >&2
  exit 1
fi
grok_bot_ver="$(printf '%s\n' "$grok_bot_url" | sed -n 's/.*grok-bot_\([^_]*\)_amd64\.deb/\1/p')"
if [[ -z "$grok_bot_ver" ]]; then
  echo "flake-update: could not parse Grok Bot version from URL" >&2
  exit 1
fi

orca_json="$(gh_curl https://api.github.com/repos/stablyai/orca/releases/latest)"
orca_tag="$(printf '%s\n' "$orca_json" | jq -r '.tag_name // empty')"
if [[ -z "$orca_tag" ]]; then
  echo "flake-update: could not parse Orca IDE latest tag" >&2
  exit 1
fi
orca_ver="${orca_tag#v}"
orca_url="https://github.com/stablyai/orca/releases/download/v${orca_ver}/orca-ide_${orca_ver}_amd64.deb"

flake_tmp="$(mktemp "$root/.flake.nix.tmp.XXXXXX")"
cp "$root/flake.nix" "$flake_tmp"
if ! (
  replace_nix_attr "$flake_tmp" "" "uniclipboardVersion" "$uc_ver" "uniclipboardVersion"
  replace_nix_attr "$flake_tmp" 'uniclipboard-deb[[:space:]]*=[[:space:]]*\{' "url" "$uc_url" "uniclipboard-deb url"
  replace_nix_attr "$flake_tmp" "" "grokBotVersion" "$grok_bot_ver" "grokBotVersion"
  replace_nix_attr "$flake_tmp" 'grok-bot-deb[[:space:]]*=[[:space:]]*\{' "url" "$grok_bot_url" "grok-bot-deb url"
  replace_nix_attr "$flake_tmp" "" "orcaIdeVersion" "$orca_ver" "orcaIdeVersion"
  replace_nix_attr "$flake_tmp" 'orca-ide-deb[[:space:]]*=[[:space:]]*\{' "url" "$orca_url" "orca-ide-deb url"
); then
  rm -f "$flake_tmp"
  exit 1
fi
if ! cmp -s "$root/flake.nix" "$flake_tmp"; then
  mv "$flake_tmp" "$root/flake.nix"
  printf 'UniClipboard → %s\nGrok Bot → %s\nOrca IDE → %s\n' "$uc_ver" "$grok_bot_ver" "$orca_ver"
else
  rm -f "$flake_tmp"
  printf 'UniClipboard already %s\nGrok Bot already %s\nOrca IDE already %s\n' "$uc_ver" "$grok_bot_ver" "$orca_ver"
fi

echo "==> Checking custom pkgs/ (Meltype / Antigravity / wol-pc / ibis-office / helium / rusty-teams; JQuake pinned at 1.8.4)"

# --- Meltype ---
mel_cur="$(pkg_attr meltype version)"
mel_tag="$(gh_curl https://api.github.com/repos/yksr-melt/Meltype/releases/latest | jq -r '.tag_name // empty')"
mel_ver="${mel_tag#v}"
if [[ -z "$mel_ver" ]]; then
  echo "flake-update: could not parse Meltype latest release" >&2
  exit 1
fi
if [[ "$mel_ver" != "$mel_cur" ]]; then
  echo "Meltype: prefetching ${mel_cur} -> ${mel_ver}..."
  mel_src_hash="$(prefetch_hash --unpack "https://github.com/yksr-melt/Meltype/archive/refs/tags/v${mel_ver}.tar.gz")"
  mel_zip_hash="$(prefetch_hash "https://github.com/yksr-melt/Meltype/releases/download/v${mel_ver}/Meltype-${mel_ver}-linux.zip")"
  if [[ -z "$mel_src_hash" || -z "$mel_zip_hash" ]]; then
    echo "flake-update: failed to prefetch Meltype ${mel_ver}" >&2
    exit 1
  fi
  mel_tmp="$(mktemp "$root/pkgs/meltype/.default.nix.tmp.XXXXXX")"
  cp "$root/pkgs/meltype/default.nix" "$mel_tmp"
  if ! (
    replace_nix_attr "$mel_tmp" "" "version" "$mel_ver" "meltype version"
    replace_nix_attr "$mel_tmp" 'src[[:space:]]*=[[:space:]]*fetchFromGitHub[[:space:]]*\{' "hash" "$mel_src_hash" "meltype src hash"
    replace_nix_attr "$mel_tmp" 'binaryZip[[:space:]]*=[[:space:]]*fetchurl[[:space:]]*\{' "hash" "$mel_zip_hash" "meltype binaryZip hash"
  ); then
    rm -f "$mel_tmp"
    exit 1
  fi
  mv "$mel_tmp" "$root/pkgs/meltype/default.nix"
  printf 'Meltype → %s\n' "$mel_ver"
else
  echo "Meltype already ${mel_ver}"
fi

# --- Antigravity ---
agy_cur="$(pkg_attr antigravity version)"
agy_meta="$(curl -fsSL https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_amd64.json)"
agy_ver="$(printf '%s\n' "$agy_meta" | jq -r '.version // empty')"
agy_url="$(printf '%s\n' "$agy_meta" | jq -r '.url // empty')"
if [[ -z "$agy_ver" || -z "$agy_url" ]]; then
  echo "flake-update: could not parse Antigravity manifest" >&2
  exit 1
fi
if [[ "$agy_ver" != "$agy_cur" ]]; then
  echo "Antigravity: prefetching ${agy_cur} -> ${agy_ver}..."
  agy_hash="$(prefetch_hash "$agy_url")"
  if [[ -z "$agy_hash" ]]; then
    echo "flake-update: failed to prefetch Antigravity ${agy_ver}" >&2
    exit 1
  fi
  agy_tmp="$(mktemp "$root/pkgs/antigravity/.default.nix.tmp.XXXXXX")"
  cp "$root/pkgs/antigravity/default.nix" "$agy_tmp"
  if ! (
    replace_nix_attr "$agy_tmp" "" "version" "$agy_ver" "antigravity version"
    replace_nix_attr "$agy_tmp" 'src[[:space:]]*=[[:space:]]*fetchurl[[:space:]]*\{' "url" "$agy_url" "antigravity url"
    replace_nix_attr "$agy_tmp" 'src[[:space:]]*=[[:space:]]*fetchurl[[:space:]]*\{' "hash" "$agy_hash" "antigravity hash"
  ); then
    rm -f "$agy_tmp"
    exit 1
  fi
  mv "$agy_tmp" "$root/pkgs/antigravity/default.nix"
  printf 'Antigravity → %s\n' "$agy_ver"
else
  echo "Antigravity already ${agy_ver}"
fi

# --- wol-pc ---
wol_cur="$(pkg_attr wol-pc rev)"
wol_tip="$(git ls-remote https://github.com/mitac-31709/wol-pc.git HEAD | awk 'NR==1 {print $1}')"
if [[ -z "$wol_tip" ]]; then
  echo "flake-update: could not resolve wol-pc HEAD" >&2
  exit 1
fi
if [[ "$wol_tip" != "$wol_cur" ]]; then
  echo "wol-pc: prefetching ${wol_cur:0:7} -> ${wol_tip:0:7}..."
  wol_date="$(
    gh_curl "https://api.github.com/repos/mitac-31709/wol-pc/commits/${wol_tip}" 2>/dev/null |
      jq -r '.commit.committer.date[0:10] // empty' || true
  )"
  [[ -n "$wol_date" ]] || wol_date="$(date -u +%F)"
  wol_ver="0-unstable-${wol_date}"
  wol_hash="$(prefetch_hash --unpack "https://github.com/mitac-31709/wol-pc/archive/${wol_tip}.tar.gz")"
  if [[ -z "$wol_hash" ]]; then
    echo "flake-update: failed to prefetch wol-pc ${wol_tip}" >&2
    exit 1
  fi
  wol_tmp="$(mktemp "$root/pkgs/wol-pc/.default.nix.tmp.XXXXXX")"
  cp "$root/pkgs/wol-pc/default.nix" "$wol_tmp"
  if ! (
    replace_nix_attr "$wol_tmp" "" "version" "$wol_ver" "wol-pc version"
    replace_nix_attr "$wol_tmp" 'src[[:space:]]*=[[:space:]]*fetchFromGitHub[[:space:]]*\{' "rev" "$wol_tip" "wol-pc rev"
    replace_nix_attr "$wol_tmp" 'src[[:space:]]*=[[:space:]]*fetchFromGitHub[[:space:]]*\{' "hash" "$wol_hash" "wol-pc hash"
  ); then
    rm -f "$wol_tmp"
    exit 1
  fi
  mv "$wol_tmp" "$root/pkgs/wol-pc/default.nix"
  printf 'wol-pc → %s (%s)\n' "${wol_tip:0:7}" "$wol_ver"
else
  echo "wol-pc already ${wol_tip:0:7}"
fi

# --- ibis-office ---
ibis_cur="$(pkg_attr ibis-office version)"
ibis_tag="$(gh_curl https://api.github.com/repos/ibisjp/ibis-office/releases/latest | jq -r '.tag_name // empty')"
ibis_ver="${ibis_tag#v}"
if [[ -z "$ibis_ver" ]]; then
  echo "flake-update: could not parse ibis-office latest release" >&2
  exit 1
fi
if [[ "$ibis_ver" != "$ibis_cur" ]]; then
  echo "ibis-office: prefetching ${ibis_cur} -> ${ibis_ver}..."
  ibis_hash="$(prefetch_hash "https://github.com/ibisjp/ibis-office/releases/download/v${ibis_ver}/ibisOffice-${ibis_ver}-Linux.AppImage")"
  if [[ -z "$ibis_hash" ]]; then
    echo "flake-update: failed to prefetch ibis-office ${ibis_ver}" >&2
    exit 1
  fi
  ibis_tmp="$(mktemp "$root/pkgs/ibis-office/.default.nix.tmp.XXXXXX")"
  cp "$root/pkgs/ibis-office/default.nix" "$ibis_tmp"
  if ! (
    replace_nix_attr "$ibis_tmp" "" "version" "$ibis_ver" "ibis-office version"
    replace_nix_attr "$ibis_tmp" 'src[[:space:]]*=[[:space:]]*fetchurl[[:space:]]*\{' "hash" "$ibis_hash" "ibis-office hash"
  ); then
    rm -f "$ibis_tmp"
    exit 1
  fi
  mv "$ibis_tmp" "$root/pkgs/ibis-office/default.nix"
  printf 'ibis-office → %s\n' "$ibis_ver"
else
  echo "ibis-office already ${ibis_ver}"
fi

# --- helium ---
helium_cur="$(pkg_attr helium version)"
helium_ver="$(gh_curl https://api.github.com/repos/imputnet/helium-linux/releases/latest | jq -r '.tag_name // empty')"
helium_ver="${helium_ver#v}"
if [[ -z "$helium_ver" ]]; then
  echo "flake-update: could not parse helium latest release" >&2
  exit 1
fi
if [[ "$helium_ver" != "$helium_cur" ]]; then
  echo "helium: prefetching ${helium_cur} -> ${helium_ver}..."
  helium_hash="$(prefetch_hash "https://github.com/imputnet/helium-linux/releases/download/${helium_ver}/helium-bin_${helium_ver}-1_amd64.deb")"
  if [[ -z "$helium_hash" ]]; then
    echo "flake-update: failed to prefetch helium ${helium_ver}" >&2
    exit 1
  fi
  helium_tmp="$(mktemp "$root/pkgs/helium/.default.nix.tmp.XXXXXX")"
  cp "$root/pkgs/helium/default.nix" "$helium_tmp"
  if ! (
    replace_nix_attr "$helium_tmp" "" "version" "$helium_ver" "helium version"
    replace_nix_attr "$helium_tmp" 'src[[:space:]]*=[[:space:]]*fetchurl[[:space:]]*\{' "hash" "$helium_hash" "helium hash"
  ); then
    rm -f "$helium_tmp"
    exit 1
  fi
  mv "$helium_tmp" "$root/pkgs/helium/default.nix"
  printf 'helium → %s
' "$helium_ver"
else
  echo "helium already ${helium_ver}"
fi

# --- rusty-teams ---
rt_cur="$(pkg_attr rusty-teams version)"
rt_tag="$(gh_curl https://api.github.com/repos/danieldaeschle/rusty-teams/releases/latest | jq -r '.tag_name // empty')"
rt_ver="${rt_tag#v}"
if [[ -z "$rt_ver" ]]; then
  echo "flake-update: could not parse rusty-teams latest release" >&2
  exit 1
fi
if [[ "$rt_ver" != "$rt_cur" ]]; then
  echo "rusty-teams: prefetching ${rt_cur} -> ${rt_ver}..."
  rt_hash="$(prefetch_hash "https://github.com/danieldaeschle/rusty-teams/releases/download/v${rt_ver}/rusty-teams-${rt_ver}-linux-x86_64.deb")"
  if [[ -z "$rt_hash" ]]; then
    echo "flake-update: failed to prefetch rusty-teams ${rt_ver}" >&2
    exit 1
  fi
  rt_tmp="$(mktemp "$root/pkgs/rusty-teams/.default.nix.tmp.XXXXXX")"
  cp "$root/pkgs/rusty-teams/default.nix" "$rt_tmp"
  if ! (
    replace_nix_attr "$rt_tmp" "" "version" "$rt_ver" "rusty-teams version"
    replace_nix_attr "$rt_tmp" 'src[[:space:]]*=[[:space:]]*fetchurl[[:space:]]*\{' "hash" "$rt_hash" "rusty-teams hash"
  ); then
    rm -f "$rt_tmp"
    exit 1
  fi
  mv "$rt_tmp" "$root/pkgs/rusty-teams/default.nix"
  printf 'rusty-teams → %s\n' "$rt_ver"
else
  echo "rusty-teams already ${rt_ver}"
fi

echo "==> Running nix flake update (all inputs including bootvine)"
nix flake update

# --- Global npm CLI packages if locally installed (dsh / dsh-tui) ---
npm_global_dir="${XDG_DATA_HOME:-${HOME}/.local/share}/npm-global"
if [[ ! -d "$npm_global_dir" && -d "${HOME}/.npm-global" ]]; then
  npm_global_dir="${HOME}/.npm-global"
fi
npm_global_modules="${npm_global_dir}/lib/node_modules"
dsh_pkgs=()
for pkg in "@deepseek-ai/dsh" "@deepseek-harness-tui/dsh-tui"; do
  if [[ -r "${npm_global_modules}/${pkg}/package.json" ]]; then
    dsh_pkgs+=("${pkg}@latest")
  fi
done
if ((${#dsh_pkgs[@]} > 0)); then
  npm_bin="$(command -v npm 2>/dev/null || true)"
  if [[ -z "$npm_bin" && -x "${HOME}/.local/share/dsh/node22/bin/npm" ]]; then
    export PATH="${HOME}/.local/share/dsh/node22/bin:${PATH}"
    npm_bin="${HOME}/.local/share/dsh/node22/bin/npm"
  fi
  if [[ -n "$npm_bin" ]]; then
    echo "==> Updating global npm packages: ${dsh_pkgs[*]}"
    "$npm_bin" install -g --prefix "${npm_global_dir}" "${dsh_pkgs[@]}"
    dsh_ja_install="${DSH_HOME:-${XDG_DATA_HOME:-${HOME}/.local/share}/dsh}/localizations/dsh-tui-ja/install.sh"
    if [[ -x "$dsh_ja_install" ]]; then
      echo "==> Re-applying dsh-tui-ja localization"
      "$dsh_ja_install" || echo "warn: dsh-tui-ja re-apply failed" >&2
    fi
  else
    echo "dsh-tui: npm not found; skipping npm global update"
  fi
else
  echo "==> dsh-tui: ${npm_global_dir} に未導入のためスキップ"
fi

echo "==> Refreshing update status"
check_cmd="${MITAC_FLAKE_UPDATE_CHECK:-$root/scripts/flake-update-check.sh}"
if [[ -x "$check_cmd" ]]; then
  "$check_cmd" "$root" || true
fi

echo ""
echo "==> Git status / diff summary"
git status -sb
git diff --stat -- flake.nix flake.lock pkgs/ || true

if [[ -t 0 ]]; then
  host="${MITAC_FLAKE_HOST:-$(hostname)}"
  case "$host" in
    vaio|chromebook) ;;
    *) host="chromebook" ;;
  esac
  hiragino_dir="${MITAC_HIRAGINO_DIR:-/home/mitac/.local/share/fonts/hiragino-otf}"
  lolifox_archive="${MITAC_LOLIFOX_ARCHIVE:-/home/mitac/.local/share/lolifox/lolifox-linux-x86_64.tar.xz}"
  impure_args=()
  if [[ -d "$hiragino_dir" || -f "$lolifox_archive" ]]; then
    impure_args=(--impure)
  fi

  echo ""
  printf 'この変更で rebuild (nh os switch %s -H %s%s) を実行しますか？ [y/N]: ' \
    "$root" "$host" "${impure_args:+ -- ${impure_args[*]}}"
  IFS= read -r answer || answer=""
  case "$answer" in
    [yY]|[yY][eE][sS])
      sudo -v
      set +e
      nh_args=(os switch "$root" -H "$host")
      if ((${#impure_args[@]})); then
        nh_args+=(-- "${impure_args[@]}")
      fi
      nh "${nh_args[@]}"
      rc=$?
      set -e
      if [[ -t 1 ]]; then
        printf '\033[0m\033]110\033\\\033]111\033\\\033]112\033\\'
      fi
      if [[ "$rc" -ne 0 ]]; then
        exit "$rc"
      fi
      ;;
    *)
      echo "rebuild はスキップしました。後で反映するには: rebuild"
      ;;
  esac
else
  echo "flake.lock / flake.nix / pkgs updated. Review, commit, then rebuild."
fi
