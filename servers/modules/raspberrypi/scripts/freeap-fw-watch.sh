# Follow the kernel journal and start freeap-fw-recover when the RTL8822BU
# firmware hangs (rtw88_8822bu).
#
# Immediate: "error beacon valid", "failed to download drv rsvd page".
# Burst: "failed to get tx report from firmware" reaches FREEAP_FW_BURST
# (default 5) inside FREEAP_FW_WINDOW seconds (default 120). Isolated lines
# are ignored. Cooldown is FREEAP_FW_COOLDOWN seconds (default 600).
# Quick retry: if the adapter hangs again within the cooldown, but at least
# FREEAP_FW_QUICK_RETRY seconds (default 30) after the last recovery, one extra
# recovery is allowed (2026-12-04 12:47: it hung again 20 s after recovery).
set -euo pipefail

cooldown=${FREEAP_FW_COOLDOWN:-600}
quick_retry=${FREEAP_FW_QUICK_RETRY:-30}
burst=${FREEAP_FW_BURST:-5}
window=${FREEAP_FW_WINDOW:-120}
state_dir=${FREEAP_FW_STATE:-/run/freeap-fw-watch}
stamp="${state_dir}/last-recovery"
inflight="${state_dir}/inflight"
reason_file="${state_dir}/reason"
quick_used="${state_dir}/quick-retry-used"

log() {
  printf '%s\n' "freeap-fw-watch: $*"
}

epoch() {
  date +%s
}

mkdir -p "$state_dir"

in_cooldown() {
  local now last
  [[ -f $stamp ]] || return 1
  last=$(cat "$stamp" 2>/dev/null || true)
  [[ $last =~ ^[0-9]+$ ]] || return 1
  now=$(epoch)
  ((now - last < cooldown)) || return 1
  # Inside the cooldown: allow one quick retry per full recovery.
  ((quick_retry > 0)) || return 0
  ((now - last >= quick_retry)) || return 0
  [[ "$(cat "$quick_used" 2>/dev/null || true)" == "$last" ]] && return 0
  return 1
}

inflight_fresh() {
  local now started
  [[ -f $inflight ]] || return 1
  started=$(cat "$inflight" 2>/dev/null || true)
  [[ $started =~ ^[0-9]+$ ]] || return 1
  now=$(epoch)
  ((now - started < 180))
}

claim_and_start() {
  local reason=$1
  local now
  now=$(epoch)
  mkdir -p "$state_dir"
  exec 9>>"${state_dir}/lock"
  flock 9
  if in_cooldown || inflight_fresh; then
    flock -u 9
    if ((now >= logged_suppress)); then
      log "cooldown, skip (${reason})"
      logged_suppress=$((now + 60))
    fi
    return 0
  fi
  printf '%s\n' "$reason" >"$reason_file"
  printf '%s\n' "$now" >"$inflight"
  flock -u 9
  if [[ -n ${FREEAP_FW_DRY:-} ]]; then
    log "dry trigger (${reason})"
    return 0
  fi
  if ! systemctl start --no-block freeap-fw-recover.service; then
    log "failed to start freeap-fw-recover"
    rm -f "$inflight"
    return 0
  fi
  log "started recovery (${reason})"
}

log "watching kernel journal (tx-report >= ${burst} in ${window}s, cooldown ${cooldown}s, quick retry after ${quick_retry}s)"

tx_times=()
logged_suppress=0

follow() {
  if [[ -n ${FREEAP_FW_REPLAY:-} ]]; then
    cat -- "$FREEAP_FW_REPLAY"
  else
    # -n 0: do not replay history (a past hang must not recover at boot).
    stdbuf -oL journalctl -k -f -n 0 -o cat --no-pager
  fi
}

follow | while IFS= read -r line; do
  now=$(epoch)
  # Replay lines may start with "TS=<epoch> " so tests can space events out.
  # Kernel messages never use that prefix.
  if [[ $line == TS=[0-9]* ]]; then
    rest=${line#TS=}
    now=${rest%%[[:space:]]*}
    line=${rest#"$now"}
    line=${line#[[:space:]]}
  fi
  if [[ $line == *"error beacon valid"* ]]; then
    claim_and_start beacon
  elif [[ $line == *"failed to download drv rsvd page"* ]]; then
    claim_and_start rsvd-page
  elif [[ $line == *"failed to get tx report from firmware"* ]]; then
    fresh=()
    if ((${#tx_times[@]} > 0)); then
      for t in "${tx_times[@]}"; do
        if ((now - t <= window)); then
          fresh+=("$t")
        fi
      done
    fi
    fresh+=("$now")
    tx_times=("${fresh[@]}")
    if ((${#tx_times[@]} >= burst)); then
      claim_and_start tx-report
      tx_times=()
    fi
  fi
done
