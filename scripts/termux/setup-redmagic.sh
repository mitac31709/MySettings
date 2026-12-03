#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

# One-shot setup script for RedMagic (non-root F-Droid Termux).
# Installs SSH, ffmpeg, Python, rsync, and builds ARMv8-optimized llama.cpp
# with an on-demand server wrapper (`~/bin/llama-phone-server`) on port 18923.

WITH_OPENCL=0
for arg in "$@"; do
  case "$arg" in
    --with-opencl) WITH_OPENCL=1 ;;
    -h | --help)
      echo "Usage: bash setup-redmagic.sh [--with-opencl]"
      exit 0
      ;;
  esac
done

echo "==> [1/5] Updating Termux packages..."
pkg update -y
pkg install -y \
  openssh \
  rsync \
  ffmpeg \
  python \
  tmux \
  git \
  cmake \
  clang \
  ninja \
  curl \
  termux-api

if [ "$WITH_OPENCL" -eq 1 ]; then
  pkg install -y opencl-headers ocl-icd
fi

echo "==> [2/5] Configuring SSH (key-only, port 8022)..."
mkdir -p "$HOME/.ssh" "$HOME/bin" "$HOME/offload/work" "$HOME/.cache/llama-phone"
chmod 700 "$HOME/.ssh"

PUBKEY_SRC="$HOME/storage/downloads/pc_id_ed25519.pub"
if [ -f "$PUBKEY_SRC" ]; then
  touch "$HOME/.ssh/authorized_keys"
  chmod 600 "$HOME/.ssh/authorized_keys"
  if ! grep -qxFf "$PUBKEY_SRC" "$HOME/.ssh/authorized_keys"; then
    cat "$PUBKEY_SRC" >> "$HOME/.ssh/authorized_keys"
    echo "    Added PC public key to ~/.ssh/authorized_keys"
  fi
else
  echo "    WARNING: $PUBKEY_SRC not found; add your PC SSH public key to ~/.ssh/authorized_keys manually."
fi

SSHD_CFG="$PREFIX/etc/ssh/sshd_config"
if [ -f "$SSHD_CFG" ]; then
  sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' "$SSHD_CFG" || true
  sed -i 's/^#\?PubkeyAuthentication.*/PubkeyAuthentication yes/' "$SSHD_CFG" || true
fi

pkill sshd 2>/dev/null || true
sshd
echo "    Termux sshd running on port 8022 (user: $(whoami))"

echo "==> [3/5] Building llama.cpp (ARMv8 optimized)..."
LLAMA_DIR="$HOME/src/llama.cpp"
mkdir -p "$HOME/src"
if [ -d "$LLAMA_DIR/.git" ]; then
  git -C "$LLAMA_DIR" pull --ff-only
else
  git clone --depth 1 https://github.com/ggml-org/llama.cpp.git "$LLAMA_DIR"
fi

CMAKE_ARGS=(
  -B "$LLAMA_DIR/build"
  -G Ninja
  -DCMAKE_BUILD_TYPE=Release
  -DGGML_NATIVE=ON
  -DLLAMA_CURL=OFF
  -DBUILD_SHARED_LIBS=OFF
)
if [ "$WITH_OPENCL" -eq 1 ]; then
  CMAKE_ARGS+=(-DGGML_OPENCL=ON)
fi

cmake -S "$LLAMA_DIR" "${CMAKE_ARGS[@]}"
cmake --build "$LLAMA_DIR/build" --target llama-server llama-bench -j"$(nproc)"
ln -sf "$LLAMA_DIR/build/bin/llama-server" "$HOME/bin/llama-server"
ln -sf "$LLAMA_DIR/build/bin/llama-bench" "$HOME/bin/llama-bench"

echo "==> [4/5] Installing ~/bin/llama-phone-server..."
cat > "$HOME/bin/llama-phone-server" <<'SCRIPT'
#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

CACHE_DIR="${LLAMA_PHONE_CACHE_DIR:-$HOME/.cache/llama-phone}"
PORT="${LLAMA_PHONE_PORT:-18923}"
CTX_SIZE="${LLAMA_PHONE_CTX_SIZE:-8192}"
ALIAS="${LLAMA_PHONE_ALIAS:-qwen3.5:4b}"
REASONING="${LLAMA_PHONE_REASONING:-off}"
MODEL_NAME="${LLAMA_PHONE_MODEL_NAME:-Qwen3.5-4B-Q4_K_M.gguf}"
MODEL_URL="${LLAMA_PHONE_MODEL_URL:-https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main/${MODEL_NAME}}"
MODEL_PATH="${LLAMA_PHONE_MODEL_PATH:-$CACHE_DIR/$MODEL_NAME}"
# On asymmetric Snapdragon 8-series SoCs, using ~6 performance cores avoids E-core contention.
THREADS="${LLAMA_PHONE_THREADS:-6}"
NGL="${LLAMA_PHONE_NGL:-0}"

PID_FILE="$CACHE_DIR/server.pid"
LOG_FILE="$CACHE_DIR/server.log"

mkdir -p "$CACHE_DIR"

is_running() {
  [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null
}

ensure_model() {
  if [ -f "$MODEL_PATH" ]; then
    return 0
  fi
  echo "Downloading $MODEL_NAME to $MODEL_PATH ..." >&2
  curl -fL --retry 3 -C - -o "${MODEL_PATH}.part" "$MODEL_URL"
  mv "${MODEL_PATH}.part" "$MODEL_PATH"
}

cmd_start() {
  if is_running; then
    echo "already running (pid $(cat "$PID_FILE"))"
    return 0
  fi
  ensure_model
  command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock || true

  local -a extra=()
  if [ "$NGL" -gt 0 ]; then
    extra+=(-ngl "$NGL")
  fi

  nohup "$HOME/bin/llama-server" \
    -m "$MODEL_PATH" \
    -c "$CTX_SIZE" \
    -np 1 \
    -t "$THREADS" \
    -fa auto \
    -ctk q8_0 \
    -ctv q8_0 \
    --host 127.0.0.1 \
    --port "$PORT" \
    --alias "$ALIAS" \
    --jinja \
    --reasoning "$REASONING" \
    "${extra[@]}" \
    "$@" \
    >"$LOG_FILE" 2>&1 </dev/null &

  echo $! > "$PID_FILE"
  echo "started llama-server (pid $!, port $PORT, threads $THREADS, model $MODEL_NAME)"
}

cmd_stop() {
  if is_running; then
    local pid
    pid="$(cat "$PID_FILE")"
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.2
    done
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -f "$PID_FILE"
  command -v termux-wake-unlock >/dev/null 2>&1 && termux-wake-unlock || true
  echo "stopped"
}

cmd_status() {
  if is_running; then
    echo "running: pid=$(cat "$PID_FILE") port=$PORT model=$MODEL_PATH threads=$THREADS"
  else
    echo "stopped: port=$PORT model=$MODEL_PATH"
  fi
}

cmd_logs() {
  tail -n "${1:-50}" "$LOG_FILE" 2>/dev/null || echo "(no logs yet)"
}

cmd_bench() {
  ensure_model
  "$HOME/bin/llama-bench" -m "$MODEL_PATH" -t "$THREADS" "$@"
}

case "${1:-status}" in
  start) shift; cmd_start "$@" ;;
  stop) cmd_stop ;;
  status) cmd_status ;;
  logs) shift; cmd_logs "$@" ;;
  bench) shift; cmd_bench "$@" ;;
  *) echo "Usage: llama-phone-server {start|stop|status|logs|bench}" >&2; exit 1 ;;
esac
SCRIPT
chmod +x "$HOME/bin/llama-phone-server"

echo "==> [5/5] Ensuring PATH includes ~/bin in ~/.bashrc..."
touch "$HOME/.bashrc"
if ! grep -q 'HOME/bin' "$HOME/.bashrc"; then
  # shellcheck disable=SC2016
  printf '\nexport PATH="$HOME/bin:$PATH"\n' >> "$HOME/.bashrc"
fi

echo ""
echo "Setup complete!"
echo "Tip: Enable RedMagic 'Charge Separation' (Bypass Charging) + Cooling Fan before long LLM/gaming sessions."
echo "Note: After Termux restarts, run 'sshd' once (or install Termux:Boot to auto-start sshd)."
