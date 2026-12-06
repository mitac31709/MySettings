#!/usr/bin/env bash
set -euo pipefail

# RedMagic / Android compute & gaming offload orchestrator.
# Prefers USB (ADB forward) and falls back to Tailscale / LAN SSH when unplugged.

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/phone-offload"
CONFIG_FILE="$CONFIG_DIR/config.env"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/phone-offload"

# Defaults (override in ~/.config/phone-offload/config.env or environment)
PHONE_TS_HOST="${PHONE_TS_HOST:-}"
PHONE_SSH_USER="${PHONE_SSH_USER:-}"
PHONE_SSH_PORT="${PHONE_SSH_PORT:-8022}"
PHONE_LLM_PORT="${PHONE_LLM_PORT:-18923}"
PHONE_SSH_KEY="${PHONE_SSH_KEY:-$HOME/.ssh/id_ed25519}"
PHONE_MOUNT_DIR="${PHONE_MOUNT_DIR:-$HOME/mnt/phone}"
PHONE_GAME_FPS="${PHONE_GAME_FPS:-120}"
PHONE_GAME_BITRATE="${PHONE_GAME_BITRATE:-20M}"
PHONE_GAME_CODEC="${PHONE_GAME_CODEC:-h265}"
PHONE_APP_DISPLAY="${PHONE_APP_DISPLAY:-1920x1080/240}"

if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

mkdir -p "$STATE_DIR"

die() {
  printf 'phone: %s\n' "$*" >&2
  exit 1
}

info() {
  printf 'phone: %s\n' "$*" >&2
}

adb_device_serial() {
  adb devices 2>/dev/null | awk 'NR>1 && $2=="device" { print $1; exit }'
}

has_usb_adb() {
  [ -n "$(adb_device_serial)" ]
}

ensure_adb_forwards() {
  local serial
  serial="$(adb_device_serial)"
  [ -n "$serial" ] || return 1
  adb -s "$serial" forward "tcp:${PHONE_SSH_PORT}" "tcp:${PHONE_SSH_PORT}" >/dev/null
  adb -s "$serial" forward "tcp:${PHONE_LLM_PORT}" "tcp:${PHONE_LLM_PORT}" >/dev/null
}

resolve_ssh_target() {
  # Prints: "<mode> <host> <port>"
  if has_usb_adb; then
    ensure_adb_forwards
    printf 'usb 127.0.0.1 %s\n' "$PHONE_SSH_PORT"
    return 0
  fi
  if [ -n "$PHONE_TS_HOST" ]; then
    printf 'tailscale %s %s\n' "$PHONE_TS_HOST" "$PHONE_SSH_PORT"
    return 0
  fi
  return 1
}

build_ssh_opts() {
  local host="$1"
  local port="$2"
  SSH_OPTS=(
    -p "$port"
    -o BatchMode=yes
    -o ConnectTimeout=5
    -o StrictHostKeyChecking=accept-new
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=3
  )
  if [ -r "$PHONE_SSH_KEY" ]; then
    SSH_OPTS+=(-i "$PHONE_SSH_KEY" -o IdentitiesOnly=yes)
  fi
  if [ -n "$PHONE_SSH_USER" ]; then
    SSH_DEST="${PHONE_SSH_USER}@${host}"
  else
    SSH_DEST="$host"
  fi
}

phone_ssh_exec() {
  local mode host port
  read -r mode host port < <(resolve_ssh_target) || die "no USB ADB device and PHONE_TS_HOST is unset (set in $CONFIG_FILE)"
  build_ssh_opts "$host" "$port"
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$SSH_DEST" "$@"
}

llm_tunnel_ctl() {
  printf '%s/llm-tunnel.sock\n' "$STATE_DIR"
}

ensure_llm_forward() {
  if has_usb_adb; then
    ensure_adb_forwards
    return 0
  fi
  [ -n "$PHONE_TS_HOST" ] || die "no USB ADB device and PHONE_TS_HOST is unset"
  local ctl
  ctl="$(llm_tunnel_ctl)"
  if ssh -S "$ctl" -O check dummy 2>/dev/null; then
    return 0
  fi
  rm -f "$ctl"
  build_ssh_opts "$PHONE_TS_HOST" "$PHONE_SSH_PORT"
  ssh "${SSH_OPTS[@]}" \
    -fN \
    -M -S "$ctl" \
    -o ExitOnForwardFailure=yes \
    -L "127.0.0.1:${PHONE_LLM_PORT}:127.0.0.1:${PHONE_LLM_PORT}" \
    "$SSH_DEST"
}

stop_llm_tunnel() {
  local ctl
  ctl="$(llm_tunnel_ctl)"
  if [ -S "$ctl" ]; then
    ssh -S "$ctl" -O exit dummy 2>/dev/null || true
    rm -f "$ctl"
  fi
}

is_llm_healthy() {
  curl -fsS --max-time 1 "http://127.0.0.1:${PHONE_LLM_PORT}/health" 2>/dev/null \
    | grep -q '"status"[[:space:]]*:[[:space:]]*"ok"'
}

cmd_status() {
  local serial model batt_level batt_temp batt_status
  serial="$(adb_device_serial || true)"
  if [ -n "$serial" ]; then
    model="$(adb -s "$serial" shell getprop ro.product.model 2>/dev/null | tr -d '\r' || true)"
    batt_level="$(adb -s "$serial" shell dumpsys battery 2>/dev/null | awk -F': ' '/level:/ {print $2; exit}' | tr -d '\r' || true)"
    batt_temp="$(adb -s "$serial" shell dumpsys battery 2>/dev/null | awk -F': ' '/temperature:/ {printf "%.1fC", $2/10; exit}' || true)"
    batt_status="$(adb -s "$serial" shell dumpsys battery 2>/dev/null | awk -F': ' '/status:/ {print $2; exit}' | tr -d '\r' || true)"
    printf 'usb:       connected (%s%s)\n' "$serial" "${model:+ / $model}"
    if [ -n "$batt_level" ]; then
      printf 'battery:   %s%% | temp: %s | status-code: %s (2=charging, 3=discharging, 4=not-charging/bypass, 5=full)\n' \
        "$batt_level" "${batt_temp:-n/a}" "${batt_status:-n/a}"
    fi
  else
    printf 'usb:       disconnected\n'
  fi

  if [ -n "$PHONE_TS_HOST" ]; then
    printf 'tailscale: configured (%s)\n' "$PHONE_TS_HOST"
  else
    printf 'tailscale: not configured (set PHONE_TS_HOST in %s)\n' "$CONFIG_FILE"
  fi

  local mode host port
  if read -r mode host port < <(resolve_ssh_target 2>/dev/null); then
    build_ssh_opts "$host" "$port"
    if ssh "${SSH_OPTS[@]}" -o ConnectTimeout=2 "$SSH_DEST" 'echo ok' >/dev/null 2>&1; then
      printf 'ssh:       reachable (%s -> %s:%s)\n' "$mode" "$host" "$port"
    else
      printf 'ssh:       unreachable (%s -> %s:%s; start sshd in Termux)\n' "$mode" "$host" "$port"
    fi
  else
    printf 'ssh:       unavailable\n'
  fi

  if is_llm_healthy; then
    printf 'llm:       healthy (http://127.0.0.1:%s/v1)\n' "$PHONE_LLM_PORT"
  else
    printf 'llm:       offline (port %s; run: phone llm start)\n' "$PHONE_LLM_PORT"
  fi

  if mountpoint -q "$PHONE_MOUNT_DIR" 2>/dev/null; then
    printf 'mount:     mounted (%s)\n' "$PHONE_MOUNT_DIR"
  else
    printf 'mount:     not mounted (%s)\n' "$PHONE_MOUNT_DIR"
  fi
}

cmd_connect() {
  if has_usb_adb; then
    ensure_adb_forwards
    printf 'USB ADB forwards active: ssh=127.0.0.1:%s llm=127.0.0.1:%s\n' "$PHONE_SSH_PORT" "$PHONE_LLM_PORT"
    return 0
  fi
  if [ -n "$PHONE_TS_HOST" ]; then
    ensure_llm_forward
    printf 'Tailscale link active: host=%s ssh=%s llm=127.0.0.1:%s\n' "$PHONE_TS_HOST" "$PHONE_SSH_PORT" "$PHONE_LLM_PORT"
    return 0
  fi
  die "no USB ADB device connected and PHONE_TS_HOST is unset"
}

cmd_ssh() {
  local mode host port
  read -r mode host port < <(resolve_ssh_target) || die "no USB ADB device and PHONE_TS_HOST is unset (set in $CONFIG_FILE)"
  build_ssh_opts "$host" "$port"
  exec ssh "${SSH_OPTS[@]}" "$SSH_DEST" "$@"
}

cmd_run() {
  [ "$#" -gt 0 ] || die "usage: phone run <command...>"
  phone_ssh_exec "$@"
}

cmd_offload_ffmpeg() {
  [ "$#" -ge 2 ] || die "usage: phone offload-ffmpeg <input-file> <output-file> [ffmpeg-args...]"
  local in_file="$1"
  local out_file="$2"
  shift 2
  [ -f "$in_file" ] || die "input file not found: $in_file"

  local mode host port
  read -r mode host port < <(resolve_ssh_target) || die "no USB ADB device and PHONE_TS_HOST is unset"
  build_ssh_opts "$host" "$port"

  local job_id remote_dir in_base out_base remote_in remote_out ssh_cmd
  job_id="job-$(date +%Y%m%d-%H%M%S)-$$"
  remote_dir="offload/work/${job_id}"
  in_base="$(basename "$in_file")"
  out_base="$(basename "$out_file")"
  remote_in="${remote_dir}/${in_base}"
  remote_out="${remote_dir}/${out_base}"

  printf -v ssh_cmd 'ssh %s' "$(printf '%q ' "${SSH_OPTS[@]}")"

  local q_dir q_in q_out
  printf -v q_dir '%q' "$remote_dir"
  printf -v q_in '%q' "$remote_in"
  printf -v q_out '%q' "$remote_out"

  info "uploading $in_file -> phone:~/$remote_in ($mode)"
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$SSH_DEST" "mkdir -p ${q_dir}"
  rsync -av --progress -e "$ssh_cmd" "$in_file" "${SSH_DEST}:${remote_in}"

  local quoted_args=""
  if [ "$#" -gt 0 ]; then
    printf -v quoted_args '%q ' "$@"
  fi

  info "running ffmpeg on phone..."
  # shellcheck disable=SC2029
  if ! ssh "${SSH_OPTS[@]}" "$SSH_DEST" "command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock || true; trap 'command -v termux-wake-unlock >/dev/null 2>&1 && termux-wake-unlock || true' EXIT; ffmpeg -y -i ${q_in} ${quoted_args} ${q_out}"; then
    # shellcheck disable=SC2029
    ssh "${SSH_OPTS[@]}" "$SSH_DEST" "rm -rf ${q_dir}" >/dev/null 2>&1 || true
    die "remote ffmpeg failed"
  fi

  mkdir -p "$(dirname "$out_file")"
  info "downloading phone:~/$remote_out -> $out_file"
  rsync -av --progress -e "$ssh_cmd" "${SSH_DEST}:${remote_out}" "$out_file"
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$SSH_DEST" "rm -rf ${q_dir}" >/dev/null 2>&1 || true
  info "done: $out_file"
}

cmd_mount() {
  local remote_path="${1:-offload}"
  local mode host port
  read -r mode host port < <(resolve_ssh_target) || die "no USB ADB device and PHONE_TS_HOST is unset"
  mkdir -p "$PHONE_MOUNT_DIR"
  if mountpoint -q "$PHONE_MOUNT_DIR" 2>/dev/null; then
    info "already mounted: $PHONE_MOUNT_DIR"
    return 0
  fi
  local dest="$host"
  [ -n "$PHONE_SSH_USER" ] && dest="${PHONE_SSH_USER}@${host}"
  local -a opts=(
    -p "$port"
    -o reconnect
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=3
    -o StrictHostKeyChecking=accept-new
  )
  if [ -r "$PHONE_SSH_KEY" ]; then
    opts+=(-o "IdentityFile=$PHONE_SSH_KEY" -o IdentitiesOnly=yes)
  fi
  sshfs "${opts[@]}" "${dest}:${remote_path}" "$PHONE_MOUNT_DIR"
  info "mounted (${mode}) -> $PHONE_MOUNT_DIR"
}

cmd_umount() {
  if mountpoint -q "$PHONE_MOUNT_DIR" 2>/dev/null; then
    fusermount3 -u "$PHONE_MOUNT_DIR" 2>/dev/null || fusermount -u "$PHONE_MOUNT_DIR"
    info "unmounted: $PHONE_MOUNT_DIR"
  else
    info "not mounted: $PHONE_MOUNT_DIR"
  fi
}

cmd_app() {
  local start_app=""
  if [ "$#" -gt 0 ] && [[ "$1" != -* ]]; then
    start_app="$1"
    shift
  fi
  local -a args=(
    "--new-display=${PHONE_APP_DISPLAY}"
    --no-vd-destroy-content
    --keyboard=uhid
    --mouse=uhid
    --audio-codec=opus
    --audio-buffer=40
    --window-title="RedMagic Virtual App"
  )
  if [ -n "$start_app" ]; then
    args+=("--start-app=${start_app}")
  fi
  exec scrcpy "${args[@]}" "$@"
}

cmd_game() {
  local screen_off=0
  local gamepad_only=0
  local fps="$PHONE_GAME_FPS"
  local bitrate="$PHONE_GAME_BITRATE"
  local codec="$PHONE_GAME_CODEC"
  local max_size=""
  local -a extra=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --screen-off)
        screen_off=1
        shift
        ;;
      --gamepad-only)
        gamepad_only=1
        shift
        ;;
      --fps)
        fps="${2:?--fps requires a value}"
        shift 2
        ;;
      --bitrate)
        bitrate="${2:?--bitrate requires a value}"
        shift 2
        ;;
      --codec)
        codec="${2:?--codec requires a value}"
        shift 2
        ;;
      --max-size)
        max_size="${2:?--max-size requires a value}"
        shift 2
        ;;
      --)
        shift
        extra+=("$@")
        break
        ;;
      *)
        extra+=("$1")
        shift
        ;;
    esac
  done

  local -a args=(
    "--max-fps=${fps}"
    "--video-codec=${codec}"
    "--video-bit-rate=${bitrate}"
    --audio-codec=opus
    --audio-buffer=30
    --gamepad=uhid
    --stay-awake
    --window-title="RedMagic Gaming"
  )

  if [ "$gamepad_only" -eq 0 ]; then
    args+=(--keyboard=uhid --mouse=uhid)
  fi
  if [ "$screen_off" -eq 1 ]; then
    args+=(--turn-screen-off)
  fi
  if [ -n "$max_size" ]; then
    args+=("--max-size=${max_size}")
  fi

  exec scrcpy "${args[@]}" "${extra[@]}"
}

cmd_llm() {
  local sub="${1:-status}"
  shift || true
  case "$sub" in
    start)
      ensure_llm_forward
      phone_ssh_exec "bin/llama-phone-server start $*"
      for _ in $(seq 1 30); do
        if is_llm_healthy; then
          printf 'phone LLM ready: http://127.0.0.1:%s/v1\n' "$PHONE_LLM_PORT"
          return 0
        fi
        sleep 0.5
      done
      die "llama-phone-server did not become healthy on 127.0.0.1:${PHONE_LLM_PORT} (check: phone llm logs)"
      ;;
    stop)
      phone_ssh_exec "bin/llama-phone-server stop" || true
      stop_llm_tunnel
      ;;
    status)
      if is_llm_healthy; then
        printf 'endpoint: http://127.0.0.1:%s/v1 (healthy)\n' "$PHONE_LLM_PORT"
      else
        printf 'endpoint: http://127.0.0.1:%s/v1 (offline)\n' "$PHONE_LLM_PORT"
      fi
      phone_ssh_exec "bin/llama-phone-server status" 2>/dev/null || true
      ;;
    logs)
      phone_ssh_exec "bin/llama-phone-server logs $*"
      ;;
    bench)
      phone_ssh_exec "bin/llama-phone-server bench $*"
      ;;
    *)
      die "usage: phone llm {start|stop|status|logs|bench}"
      ;;
  esac
}

cmd_bootstrap() {
  local serial setup_script pub_key
  serial="$(adb_device_serial)"
  [ -n "$serial" ] || die "connect RedMagic via USB with USB Debugging enabled first"

  setup_script="${PHONE_TERMUX_SETUP_SCRIPT:-}"
  [ -f "$setup_script" ] || die "setup script not found: $setup_script"

  pub_key="${PHONE_SSH_KEY}.pub"
  [ -f "$pub_key" ] || die "SSH public key not found: $pub_key"

  adb -s "$serial" push "$setup_script" /sdcard/Download/setup-redmagic.sh
  adb -s "$serial" push "$pub_key" /sdcard/Download/pc_id_ed25519.pub

  cat <<'EOF'

Pushed setup files to /sdcard/Download/ on your RedMagic.
Next, open F-Droid Termux on RedMagic and run:

  termux-setup-storage
  bash ~/storage/downloads/setup-redmagic.sh

Optional (enable experimental Adreno OpenCL GPU offload):
  bash ~/storage/downloads/setup-redmagic.sh --with-opencl

After setup finishes, verify on PC with:
  phone status
  phone ssh
EOF
}

cmd_remapper() {
  if command -v input-remapper-gtk >/dev/null 2>&1; then
    exec input-remapper-gtk "$@"
  fi
  die "input-remapper-gtk not found (run rebuild first)"
}

usage() {
  cat <<'EOF'
Usage: phone <command> [args...]

RedMagic / Android compute & gaming offload CLI (USB ADB priority, Tailscale fallback).

Commands:
  status                          Show USB/ADB, battery/temp, Tailscale, SSH, LLM, and mount status
  connect                         Establish ADB port forwards (or Tailscale SSH tunnel)
  ssh [args...]                   Open interactive SSH (or run command) on Termux
  run <cmd...>                    Execute a command on Termux
  offload-ffmpeg <in> <out> [...] Run ffmpeg on phone with automatic rsync in/out
  mount [remote_dir]              Mount phone ~/offload (or remote_dir) to ~/mnt/phone via sshfs
  umount                          Unmount ~/mnt/phone
  app [package] [scrcpy-args...]  Launch virtual display (1920x1080) for heavy browser/apps
  game [options]                  Launch 120fps low-latency gaming mirror (UHID + Opus audio)
    --screen-off                    Turn off phone display while mirroring
    --gamepad-only                  Forward only UHID gamepad (for input-remapper / physical pad)
    --fps N --bitrate R --codec C   Override video settings (default: 120fps / 20M / h265)
    --max-size N                    Cap longest edge (e.g. 1920)
  llm {start|stop|status|logs|bench}
                                  Manage Termux llama-server on port 18923 (auto-used by local-llm)
  bootstrap                       Push Termux setup script & SSH pubkey to RedMagic via ADB
  remapper                        Launch input-remapper-gtk (keyboard+mouse -> virtual Xbox gamepad)

Config file: ~/.config/phone-offload/config.env
  Example:
    PHONE_TS_HOST="100.x.y.z"
    PHONE_GAME_FPS="120"
    PHONE_GAME_BITRATE="20M"
EOF
}

main() {
  local cmd="${1:-help}"
  shift || true
  case "$cmd" in
    status) cmd_status "$@" ;;
    connect) cmd_connect "$@" ;;
    ssh) cmd_ssh "$@" ;;
    run) cmd_run "$@" ;;
    offload-ffmpeg) cmd_offload_ffmpeg "$@" ;;
    mount) cmd_mount "$@" ;;
    umount | unmount) cmd_umount "$@" ;;
    app) cmd_app "$@" ;;
    game) cmd_game "$@" ;;
    llm) cmd_llm "$@" ;;
    bootstrap) cmd_bootstrap "$@" ;;
    remapper) cmd_remapper "$@" ;;
    -h | --help | help) usage ;;
    *) die "unknown command: $cmd (try: phone --help)" ;;
  esac
}

main "$@"
