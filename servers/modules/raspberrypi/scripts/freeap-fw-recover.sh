# Same recovery as the manual fix on 2026-12-03:
#   systemctl stop freeap-hostapd
#   modprobe -r rtw88_8822bu
#   sleep 2
#   modprobe rtw88_8822bu
#   restart freeap-interface, freeap-hostapd, dnsmasq, freeap-policy
# Then require freeap0 administratively UP and a hostapd "AP-ENABLED" line.
# Posts a short Japanese note via /etc/freeap-notify.env (WEBHOOK), the same
# file freeap-count-notify uses. The URL is never logged.
set -euo pipefail

cooldown=${FREEAP_FW_COOLDOWN:-600}
quick_retry=${FREEAP_FW_QUICK_RETRY:-30}
burst=${FREEAP_FW_BURST:-5}
window=${FREEAP_FW_WINDOW:-120}
iface=${FREEAP_FW_IFACE:-freeap0}
driver=${FREEAP_FW_DRIVER:-rtw88_8822bu}
state_dir=${FREEAP_FW_STATE:-/run/freeap-fw-watch}
notify_env=${FREEAP_FW_NOTIFY_ENV:-/etc/freeap-notify.env}
stamp="${state_dir}/last-recovery"
inflight="${state_dir}/inflight"
reason_file="${state_dir}/reason"
quick_used="${state_dir}/quick-retry-used"
quick=0

log() {
  printf '%s\n' "freeap-fw-recover: $*"
}

epoch() {
  date +%s
}

reason=unknown
if [[ -f $reason_file ]]; then
  IFS= read -r reason <"$reason_file" || true
fi

reason_ja() {
  local span
  if ((window % 60 == 0)); then
    span="$((window / 60))分"
  else
    span="${window}秒"
  fi
  case $1 in
    beacon) printf '%s' "ビーコン異常" ;;
    rsvd-page) printf '%s' "ファームウェアの予約ページ送信失敗" ;;
    tx-report) printf '%s' "送信レポート失敗が${span}以内に${burst}回以上" ;;
    *) printf '%s' "$1" ;;
  esac
}

notify() {
  local text=$1
  local line payload
  local webhook=""
  if [[ ! -f $notify_env ]]; then
    log "notify env missing, skip discord"
    return 0
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    case $line in
      WEBHOOK=*) webhook=${line#WEBHOOK=} ;;
    esac
  done <"$notify_env"
  if [[ -z $webhook ]]; then
    log "WEBHOOK empty, skip discord"
    return 0
  fi
  payload=$(jq -n --arg content "$text" '{content:$content}') || {
    log "discord payload failed"
    return 0
  }
  # Discard curl stderr so a failure cannot write the webhook URL into the journal.
  if ! curl -sS -m 15 -o /dev/null \
    -H "Content-Type: application/json" \
    -H "User-Agent: freeap-fw-watch/1.0" \
    --data-binary "$payload" \
    "$webhook" 2>/dev/null; then
    log "discord notify failed"
  fi
}

notice() {
  local kind=$1
  local why text
  why=$(reason_ja "$reason")
  if ((quick == 1)); then
    why="${why}（復旧の直後にまた固まったので、もう一度だけ復旧）"
  fi
  if [[ $kind == ok ]]; then
    text="フリーWiFiの無線アダプタが固まったので、自動で復旧しました。${iface} は UP、hostapd は AP-ENABLED です。きっかけ: ${why}"
  else
    text="フリーWiFiの無線アダプタが固まったので自動復旧を試しましたが、${iface} の UP と AP-ENABLED を確認できませんでした。きっかけ: ${why}"
  fi
  log "$text"
  if [[ -n ${FREEAP_FW_DRY:-} ]]; then
    printf '%s\n' "$text"
    return 0
  fi
  notify "$text"
}

fail() {
  local code=$1
  trap - ERR
  notice fail || true
  exit "$code"
}

mkdir -p "$state_dir"
exec 9>>"${state_dir}/lock"
flock 9
now=$(epoch)
if [[ -f $stamp ]]; then
  last=$(cat "$stamp" 2>/dev/null || true)
  if [[ $last =~ ^[0-9]+$ ]] && ((now - last < cooldown)); then
    # One quick retry per full recovery, if at least quick_retry seconds passed.
    if ((quick_retry > 0 && now - last >= quick_retry)) &&
      [[ "$(cat "$quick_used" 2>/dev/null || true)" != "$last" ]]; then
      quick=1
    else
      rm -f "$inflight"
      flock -u 9
      log "cooldown ${cooldown}s, skip (${reason})"
      exit 0
    fi
  fi
fi
printf '%s\n' "$now" >"$stamp"
if ((quick == 1)); then
  # Mark this recovery as the quick retry, so the next hang waits for the cooldown.
  printf '%s\n' "$now" >"$quick_used"
fi
rm -f "$inflight"
flock -u 9

if [[ -n ${FREEAP_FW_DRY:-} ]]; then
  log "dry run, skip driver reload (${reason})"
  notice ok
  exit 0
fi

trap 'fail $?' ERR

if ((quick == 1)); then
  log "begin recovery (${reason}, quick retry)"
else
  log "begin recovery (${reason})"
fi

systemctl stop freeap-hostapd
modprobe -r "$driver"
sleep 2
modprobe "$driver"

appeared=0
for _ in $(seq 1 30); do
  if ip link show "$iface" >/dev/null 2>&1; then
    appeared=1
    break
  fi
  sleep 0.5
done
if ((appeared == 0)); then
  log "${iface} did not reappear after reloading ${driver}"
  fail 1
fi

systemctl restart freeap-interface
systemctl restart freeap-hostapd
systemctl restart dnsmasq
systemctl restart freeap-policy

link_up=0
ap_on=0
for _ in $(seq 1 30); do
  link_up=0
  ap_on=0
  line=$(ip -o link show "$iface" 2>/dev/null || true)
  if [[ $line == *'<'* ]]; then
    flags=${line#*<}
    flags=${flags%%>*}
    case ",${flags}," in
      *,UP,*) link_up=1 ;;
    esac
  fi
  if grep -q "AP-ENABLED" < <(journalctl -u freeap-hostapd --since "@${now}" -o cat --no-pager 2>/dev/null); then
    ap_on=1
  fi
  if ((link_up == 1 && ap_on == 1)); then
    trap - ERR
    notice ok
    exit 0
  fi
  sleep 1
done

trap - ERR
log "confirmation failed (link_up=${link_up} ap_enabled=${ap_on})"
notice fail
exit 1
