# x-likes-wallpaper: X (Twitter) でいいねしたイラストを壁紙にする。
#   sync      … fetch → process → （まだ壁紙が未設定なら）next
#   fetch     … gallery-dl で新しいいいねの画像だけ取得（--all で履歴を全部さかのぼる）
#   process   … 画像をイラスト判定＋壁紙サイズに加工してキャッシュへ出力
#   reprocess … 加工済み・除外キャッシュを消して全画像を再判定・再加工
#   classify  … 指定した画像をローカル ONNX モデルで判定してスコアを表示
#   next      … 加工済みからランダムに 1 枚選んで hyprpaper に設定（disabled フラグがあると何もしない）
#   on/off    … 自動入れ替えの開始と停止。off はフラグを残し、既定の壁紙に戻す
#   toggle    … on と off を切り替え、通知を出す
#   state     … バー向けに {"state":"on"|"off","enabled":true|false} を 1 行出す
#   status    … 枚数と現在の壁紙を表示
#
# 設定は環境変数（Nix 側が既定値を入れる）:
#   X_LIKES_USER / X_LIKES_COOKIES / X_LIKES_PER_RUN / X_LIKES_MIN_LONG_SIDE /
#   X_LIKES_COVER_MIN_RATIO / X_LIKES_FALLBACK_SIZE / X_LIKES_GALLERY_DL_CONFIG /
#   X_LIKES_DEFAULT_WALLPAPER / X_LIKES_FILTER_ENABLE / X_LIKES_ANIME_REAL_MODEL /
#   X_LIKES_ANIME_CLS_MODEL / X_LIKES_MIN_ANIME_SCORE / X_LIKES_MIN_ILLUSTRATION_SCORE

orig_dir="${X_LIKES_ORIG_DIR:-$HOME/Pictures/x-likes}"
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/x-likes-wallpaper"
cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/x-likes-wallpaper"
archive="$state_dir/archive.sqlite3"
current_file="$state_dir/current"
# このファイルがあるあいだ next は壁紙を変えない。ログインでタイマーが
# 戻っても OFF のままになるように、タイマーの停止とは別に残す。
disabled_file="$state_dir/disabled"
hyprpaper_conf="${XDG_CONFIG_HOME:-$HOME/.config}/hypr/hyprpaper.conf"
default_wallpaper="${X_LIKES_DEFAULT_WALLPAPER:-$HOME/wallpapers/nocturne-slate.png}"
# テストや差し替え用。未設定なら PATH 上のコマンドを使う。
hyprctl_bin="${X_LIKES_HYPRCTL:-hyprctl}"
systemctl_bin="${X_LIKES_SYSTEMCTL:-systemctl}"
notify_bin="${X_LIKES_NOTIFY_SEND:-notify-send}"
classify_bin="${X_LIKES_CLASSIFY:-x-likes-classify}"
filter_enable="${X_LIKES_FILTER_ENABLE:-0}"

user="${X_LIKES_USER:?X_LIKES_USER is not set}"
cookies="${X_LIKES_COOKIES:-/run/agenix/x-likes-cookies.txt}"
per_run="${X_LIKES_PER_RUN:-200}"
min_long_side="${X_LIKES_MIN_LONG_SIDE:-1000}"
cover_min_ratio="${X_LIKES_COVER_MIN_RATIO:-0.8}"
fallback_size="${X_LIKES_FALLBACK_SIZE:-1920x1080}"
gdl_config="${X_LIKES_GALLERY_DL_CONFIG:?X_LIKES_GALLERY_DL_CONFIG is not set}"

log() { printf 'x-likes-wallpaper: %s\n' "$*" >&2; }

mkdir -p "$orig_dir" "$state_dir" "$cache_dir"

# --- Hyprland helpers ------------------------------------------------------

# systemd --user の中では HYPRLAND_INSTANCE_SIGNATURE が無いことがあるので、
# 無ければ $XDG_RUNTIME_DIR/hypr/ の一番新しいセッションを使う。
ensure_hypr_env() {
  if [ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]; then
    return 0
  fi
  local runtime="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" dir
  # shellcheck disable=SC2012
  dir="$(ls -1dt "$runtime"/hypr/*/ 2>/dev/null | head -n1 || true)"
  [ -n "$dir" ] || return 1
  HYPRLAND_INSTANCE_SIGNATURE="$(basename "$dir")"
  export HYPRLAND_INSTANCE_SIGNATURE
}

monitors_json() {
  ensure_hypr_env || return 1
  "$hyprctl_bin" monitors -j 2>/dev/null
}

# 一番広いモニタの解像度（"1920x1080" 形式）。取れなければ fallback。
target_size() {
  local json size
  if json="$(monitors_json)" && [ -n "$json" ]; then
    size="$(printf '%s' "$json" |
      jq -r 'sort_by(-(.width * .height)) | .[0] | select(. != null) | "\(.width)x\(.height)"' 2>/dev/null || true)"
    if [[ "$size" =~ ^[0-9]+x[0-9]+$ ]]; then
      printf '%s' "$size"
      return 0
    fi
  fi
  printf '%s' "$fallback_size"
}

processed_dir() { printf '%s/processed/%s' "$cache_dir" "$(target_size)"; }

# --- fetch -----------------------------------------------------------------

wait_online() {
  # user unit は system の network-online.target を待てないので、自分で疎通を待つ。
  for _ in $(seq 1 12); do
    if curl -fsS --max-time 5 -o /dev/null https://x.com 2>/dev/null; then
      return 0
    fi
    sleep 5
  done
  return 1
}

cmd_fetch() {
  local all=0
  [ "${1:-}" = "--all" ] && all=1

  if [ ! -r "$cookies" ]; then
    log "cookies が見つからないので取得をスキップします: $cookies"
    log "作り方: secrets edit x-likes-cookies.txt.age → git add → rebuild （README の「X いいね壁紙」を参照）"
    return 0
  fi

  if ! wait_online; then
    log "x.com に 1 分つながらなかったので、今回の取得はあきらめます（次のタイマーでやり直します）"
    # EX_TEMPFAIL (75): systemd 側で SuccessExitStatus=75 として扱い、単なるオフラインをエラーにしない
    return 75
  fi

  # 多重起動を防ぐ
  exec 9>"$state_dir/fetch.lock"
  if ! flock -n 9; then
    log "別の取得が動いているのでスキップします"
    return 0
  fi

  # agenix のファイルは読み取り専用。gallery-dl が書き戻そうとしても困らないよう、
  # RAM 上（XDG_RUNTIME_DIR）に 0600 でコピーして使い、終わったら必ず消す。
  local tmp_cookies
  umask 077
  tmp_cookies="$(mktemp "${XDG_RUNTIME_DIR:-/tmp}/x-likes-cookies.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -f '$tmp_cookies'" EXIT
  cp -- "$cookies" "$tmp_cookies"

  local -a args=(
    --config "$gdl_config"
    --cookies "$tmp_cookies"
    --directory "$orig_dir"
    --download-archive "$archive"
    # 画像だけ（動画・GIF は拡張子で除外）
    --filter "extension in ('jpg', 'jpeg', 'png', 'webp')"
  )
  if [ "$all" -eq 0 ]; then
    # 新しい順に並ぶので、先頭 N 件だけ見る。取得済み（archive）が 20 件続いたらそこで打ち切る。
    args+=(--range "1-$per_run" -o "skip=abort:20")
  fi

  log "@${user} のいいねから新しい画像を取得します"
  local rc=0
  gallery-dl "${args[@]}" "https://x.com/${user}/likes" || rc=$?
  if [ "$rc" -ne 0 ]; then
    log "gallery-dl が終了コード ${rc} で終わりました（cookies の期限切れ・X 側の変更・回数制限の可能性）"
  fi
  return "$rc"
}

# --- process ---------------------------------------------------------------

cmd_process() {
  local size w h out_dir
  size="$(target_size)"
  w="${size%x*}"
  h="${size#*x}"
  out_dir="$(processed_dir)"
  mkdir -p "$out_dir"

  local made=0 skipped=0 filtered=0 f base out marker dims iw ih
  local -a size_ok=()
  local -A img_dims=()
  shopt -s nullglob nocaseglob
  for f in "$orig_dir"/*.jpg "$orig_dir"/*.jpeg "$orig_dir"/*.png "$orig_dir"/*.webp; do
    base="$(basename "$f")"
    out="$out_dir/${base%.*}.jpg"
    marker="$out_dir/${base%.*}.skip"
    if [ -e "$out" ] || [ -e "$marker" ]; then
      continue
    fi

    if ! dims="$(magick identify -format '%w %h' "${f}[0]" 2>/dev/null)"; then
      log "読めない画像をスキップ: $base"
      printf 'unreadable\n' >"$marker"
      continue
    fi
    read -r iw ih <<<"$dims"
    local long=$((iw > ih ? iw : ih))
    if [ "$long" -lt "$min_long_side" ]; then
      printf 'too_small: %sx%s\n' "$iw" "$ih" >"$marker"
      skipped=$((skipped + 1))
      continue
    fi

    size_ok+=("$f")
    img_dims["$f"]="$iw $ih"
  done
  shopt -u nullglob nocaseglob

  local -a to_render=()
  if [ "${#size_ok[@]}" -gt 0 ]; then
    if [ "$filter_enable" = "1" ] && command -v "$classify_bin" >/dev/null 2>&1; then
      local verdict reason path
      while IFS=$'\t' read -r verdict reason path; do
        [ -n "$path" ] || continue
        base="$(basename "$path")"
        marker="$out_dir/${base%.*}.skip"
        case "$verdict" in
          keep)
            to_render+=("$path")
            ;;
          reject)
            printf 'filtered: %s\n' "$reason" >"$marker"
            filtered=$((filtered + 1))
            ;;
          *)
            log "判定できない画像をスキップ: $base ($reason)"
            printf 'error: %s\n' "$reason" >"$marker"
            ;;
        esac
      done < <(printf '%s\n' "${size_ok[@]}" | "$classify_bin")
    else
      to_render=("${size_ok[@]}")
    fi
  fi

  for f in "${to_render[@]}"; do
    base="$(basename "$f")"
    out="$out_dir/${base%.*}.jpg"
    read -r iw ih <<<"${img_dims[$f]}"

    # 画像の縦横比 ÷ 画面の縦横比。cover_min_ratio 以上なら「ほぼ同じ形」とみて切り抜き、
    # それより縦長なら、ぼかして暗くした同じ絵を敷いて中央に原寸（全体表示）で置く。
    local fits_cover
    fits_cover="$(awk -v iw="$iw" -v ih="$ih" -v w="$w" -v h="$h" -v min="$cover_min_ratio" \
      'BEGIN { print ((iw / ih) / (w / h) >= min) ? 1 : 0 }')"

    local tmp="$out.tmp.jpg"
    if [ "$fits_cover" = "1" ]; then
      magick "${f}[0]" -auto-orient +repage -background '#101010' -flatten \
        -resize "${w}x${h}^" -gravity center -extent "${w}x${h}" \
        -quality 92 "$tmp"
    else
      # フル解像度に直接 -blur 0x40 をかけると CPU を数分消費するため、
      # 1/8 解像度でぼかしてから拡大する（視覚的な差はなく数十倍高速）。
      local bw=$(((w + 7) / 8))
      local bh=$(((h + 7) / 8))
      magick "${f}[0]" -auto-orient +repage -background '#101010' -flatten \
        \( +clone -resize "${bw}x${bh}^" -gravity center -extent "${bw}x${bh}" -blur 0x5 -resize "${w}x${h}!" -modulate 50 \) \
        \( -clone 0 -resize "${w}x${h}" \) \
        -delete 0 -gravity center -composite \
        -quality 92 "$tmp"
    fi
    mv -f -- "$tmp" "$out"
    made=$((made + 1))
  done
  log "加工: 新規 ${made} 枚 / イラスト以外で除外 ${filtered} 枚 / 小さすぎて除外 ${skipped} 枚（出力 ${size}）"
}

cmd_reprocess() {
  local dir
  dir="$(processed_dir)"
  if [ -d "$dir" ]; then
    find "$dir" -maxdepth 1 -type f \( -name '*.jpg' -o -name '*.skip' \) -delete
  fi
  cmd_process
  # 現在の壁紙が再判定で除外された場合、ON ならすぐ次の壁紙に切り替える。
  if [ ! -e "$disabled_file" ] && [ -r "$current_file" ]; then
    local cur
    cur="$(cat "$current_file")"
    if [ -n "$cur" ] && [ ! -e "$cur" ]; then
      cmd_next
    fi
  fi
}

cmd_classify() {
  if [ "$#" -eq 0 ]; then
    log "使い方: x-likes-wallpaper classify <画像ファイル...>"
    return 2
  fi
  if ! command -v "$classify_bin" >/dev/null 2>&1; then
    log "イラスト判定フィルタが無効です（mitac.xLikesWallpaper.illustrationFilter.enable = true が必要）"
    return 1
  fi
  "$classify_bin" "$@"
}

# --- wallpaper -------------------------------------------------------------

# 画面に今すぐ出す。Hyprland が無いときは 1 を返し、設定ファイルは触らない。
apply_wallpaper_live() {
  local path="$1" json mon_names mon
  if ! json="$(monitors_json)" || [ -z "$json" ]; then
    return 1
  fi
  mon_names="$(printf '%s' "$json" | jq -r '.[].name')"
  while IFS= read -r mon; do
    [ -n "$mon" ] || continue
    "$hyprctl_bin" hyprpaper wallpaper "${mon},${path},cover" >/dev/null ||
      log "hyprpaper への指示に失敗しました（hyprpaper が動いているか確認: systemctl --user status hyprpaper）"
  done <<<"$mon_names"
}

# hyprpaper.conf と「今の壁紙」記録を更新する。画面が無くても書く。
persist_wallpaper() {
  local path="$1"
  write_hyprpaper_conf "$path"
  printf '%s' "$path" >"$current_file"
}

# 入れ替え同士が重ならないようにする。保持した fd はプロセス終了まで開いたまま。
# next は取れなければ諦める（on とタイマーが同時に走っても壁紙は 1 回だけ変わる）。
# off は実行中の next が終わるまで待ってから、既定の壁紙を書く。
try_lock_next() {
  mkdir -p "$state_dir"
  exec 8>"$state_dir/next.lock"
  flock -n 8
}

wait_lock_next() {
  mkdir -p "$state_dir"
  exec 8>"$state_dir/next.lock"
  flock 8
}

stop_rotate_timer() {
  "$systemctl_bin" --user stop x-likes-wallpaper-rotate.timer ||
    log "rotate タイマーを止められませんでした（フラグが残るので、次に動いても壁紙は変えません）"
  # 実行中の next があれば止める。フラグより後に壁紙を上書きさせない。
  "$systemctl_bin" --user stop x-likes-wallpaper-rotate.service || true
}

start_rotate_timer() {
  "$systemctl_bin" --user start x-likes-wallpaper-rotate.timer ||
    log "rotate タイマーを起動できませんでした"
}

notify_user() {
  local title="$1" body="$2"
  [ -n "$notify_bin" ] || return 0
  command -v "$notify_bin" >/dev/null 2>&1 || return 0
  "$notify_bin" -a "x-likes-wallpaper" "X いいね壁紙: ${title}" "$body" >/dev/null 2>&1 || true
}

# --- next ------------------------------------------------------------------

write_hyprpaper_conf() {
  # Colorshell が書く hyprpaper.conf と同じ形で保存する（再起動後や Super+W と同じ状態になる）。
  local path="$1" tmp
  mkdir -p "$(dirname "$hyprpaper_conf")"
  tmp="$(mktemp "$hyprpaper_conf.XXXXXX")"
  cat >"$tmp" <<CONF
# This file was automatically generated by colorshell (updated by x-likes-wallpaper)

splash = false

wallpaper {
    monitor = *
    path = $path
    fit_mode = cover
}
CONF
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$hyprpaper_conf"
}

cmd_next() {
  # OFF のあいだは、タイマーがログインで戻ってきても壁紙を変えない。
  if [ -e "$disabled_file" ]; then
    return 0
  fi

  local dir
  dir="$(processed_dir)"
  local -a files=()
  mapfile -t files < <(find "$dir" -maxdepth 1 -type f -name '*.jpg' -not -name '*.tmp.jpg' 2>/dev/null || true)
  if [ "${#files[@]}" -eq 0 ]; then
    log "加工済みの画像がまだ無いので、今の壁紙のままにします"
    return 0
  fi

  if ! try_lock_next; then
    log "別の入れ替えが動いているのでスキップします"
    return 0
  fi
  # ロックを取る前に off されていたら、既定の壁紙を上書きしない。
  if [ -e "$disabled_file" ]; then
    return 0
  fi

  local prev=""
  [ -r "$current_file" ] && prev="$(cat "$current_file")"
  local -a candidates=()
  local f
  for f in "${files[@]}"; do
    [ "$f" = "$prev" ] || candidates+=("$f")
  done
  [ "${#candidates[@]}" -gt 0 ] || candidates=("${files[@]}")
  local pick
  pick="$(printf '%s\n' "${candidates[@]}" | shuf -n1)"

  if ! apply_wallpaper_live "$pick"; then
    log "Hyprland が動いていないので、壁紙は変えません"
    return 0
  fi

  persist_wallpaper "$pick"
  log "壁紙を変更: $(basename "$pick")"
}

# --- on / off / toggle / state --------------------------------------------

cmd_off() {
  mkdir -p "$state_dir"
  : >"$disabled_file"
  # 実行中の next が、このあと書く既定の壁紙を上書きしないように待つ。
  wait_lock_next
  stop_rotate_timer
  if ! apply_wallpaper_live "$default_wallpaper"; then
    log "Hyprland が動いていないので、画面は次のログインから既定の壁紙になります"
  fi
  persist_wallpaper "$default_wallpaper"
  log "自動入れ替えを OFF にしました（取得はそのまま続きます）"
}

cmd_on() {
  rm -f -- "$disabled_file"
  start_rotate_timer
  cmd_next
  log "自動入れ替えを ON にしました"
}

cmd_toggle() {
  if [ -e "$disabled_file" ]; then
    cmd_on
    notify_user "ON" "自動入れ替えを再開しました。"
  else
    cmd_off
    notify_user "OFF" "自動入れ替えを止め、既定の壁紙に戻しました。画像の取得は続きます。"
  fi
}

cmd_state() {
  if [ -e "$disabled_file" ]; then
    printf '%s\n' '{"state":"off","enabled":false}'
  else
    printf '%s\n' '{"state":"on","enabled":true}'
  fi
}

# --- sync / status ---------------------------------------------------------

cmd_sync() {
  local rc=0
  cmd_fetch "${1:-}" || rc=$?
  cmd_process
  # 初回だけは次のローテーションを待たずにすぐ設定する
  if [ ! -s "$current_file" ]; then
    cmd_next
  fi
  return "$rc"
}

cmd_status() {
  local dir n_orig n_proc n_skip n_filt
  dir="$(processed_dir)"
  n_orig="$(find "$orig_dir" -maxdepth 1 -type f 2>/dev/null | wc -l)"
  n_proc="$(find "$dir" -maxdepth 1 -type f -name '*.jpg' 2>/dev/null | wc -l)"
  n_skip="$(find "$dir" -maxdepth 1 -type f -name '*.skip' 2>/dev/null | wc -l)"
  n_filt="$(find "$dir" -maxdepth 1 -type f -name '*.skip' -exec awk 'FNR == 1 && /^filtered:/ { c++ } END { print c + 0 }' {} + 2>/dev/null | awk '{ s += $1 } END { print s + 0 }')"
  echo "X ユーザー      : @${user}"
  echo "cookies         : $([ -r "$cookies" ] && echo "あり ($cookies)" || echo "なし ($cookies)")"
  echo "イラスト判定    : $([ "$filter_enable" = "1" ] && echo "ON (ONNX MobileNetV3)" || echo "OFF")"
  echo "元画像          : ${n_orig} 枚 ($orig_dir)"
  echo "加工済み        : ${n_proc} 枚 / 除外 ${n_skip} 枚（うちイラスト以外 ${n_filt} 枚）($dir)"
  echo "現在の壁紙      : $([ -r "$current_file" ] && cat "$current_file" || echo "未設定")"
  if [ -e "$disabled_file" ]; then
    echo "自動入れ替え    : OFF（$disabled_file）"
  else
    echo "自動入れ替え    : ON"
  fi
}

usage() {
  cat <<USAGE
使い方: x-likes-wallpaper <sync|fetch|process|reprocess|classify|next|on|off|toggle|state|status>
  sync [--all]   取得 → 加工 → （未設定なら）壁紙を設定
  fetch [--all]  いいねの新しい画像を取得（--all は履歴を全部さかのぼる）
  process        未処理の画像をイラスト判定・壁紙サイズに加工
  reprocess      加工済み・除外キャッシュを消して全画像を再判定・再加工
  classify <画像> ローカル ONNX モデルで判定スコアを表示
  next           ランダムに 1 枚選んで壁紙にする（OFF のときは何もしない）
  on             自動入れ替えを再開し、すぐ next する
  off            自動入れ替えを止め、既定の壁紙に戻す（取得は続く）
  toggle         on と off を切り替え、通知を出す
  state          {"state":"on"|"off","enabled":true|false} を 1 行出す
  status         状態を表示
USAGE
}

case "${1:-}" in
  sync) shift; cmd_sync "$@" ;;
  fetch) shift; cmd_fetch "$@" ;;
  process) cmd_process ;;
  reprocess) cmd_reprocess ;;
  classify) shift; cmd_classify "$@" ;;
  next) cmd_next ;;
  on) cmd_on ;;
  off) cmd_off ;;
  toggle) cmd_toggle ;;
  state) cmd_state ;;
  status) cmd_status ;;
  -h | --help | help | "") usage ;;
  *)
    usage >&2
    exit 2
    ;;
esac
