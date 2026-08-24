#!/usr/bin/env bash
set -euo pipefail

PROJECT_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DATA_HOME=${XDG_DATA_HOME:-$HOME/.local/share}
CONFIG_HOME=${XDG_CONFIG_HOME:-$HOME/.config}
CACHE_HOME=${XDG_CACHE_HOME:-$HOME/.cache}
STATE_DIR="$DATA_HOME/voxtype-native"
INSTALL_DIR="$STATE_DIR/bin"
MODEL_DIR="$DATA_HOME/voxtype/models"
MODEL_NAME=parakeet-unified-en-0.6b-Q4_K_M.gguf
MODEL_PATH="$MODEL_DIR/$MODEL_NAME"
MODEL_URL="https://huggingface.co/handy-computer/parakeet-unified-en-0.6b-gguf/resolve/main/$MODEL_NAME"
MODEL_SHA256=a8bf3de2b393bd14ead5a858c3748d5e3b07a20fdeabdd3b498fba4f463fa929
CONFIG_FILE="$CONFIG_HOME/voxtype/config.toml"
SERVICE_DIR="$CONFIG_HOME/systemd/user"
SERVICE_FILE="$SERVICE_DIR/voxtype.service"
BACKUP_DIR="$STATE_DIR/backup"
BUILD_ROOT=
CONFIG_CHANGED=0

info() { printf '\033[36m→\033[0m %s\n' "$*"; }
ok() { printf '\033[32m✓\033[0m %s\n' "$*"; }
fail() { printf '\033[31mError:\033[0m %s\n' "$*" >&2; exit 1; }

restore_on_failure() {
  ((CONFIG_CHANGED)) || return 0
  printf '\n' >&2
  info "Install failed after configuration changed; restoring the previous setup"
  "$STATE_DIR/uninstall" --keep-model >/dev/null 2>&1 || true
}

cleanup() {
  local status=$?
  trap - EXIT INT TERM
  if ((status != 0)); then
    restore_on_failure
  fi
  [[ -z ${BUILD_ROOT:-} || ! -d $BUILD_ROOT ]] || rm -rf "$BUILD_ROOT"
  exit "$status"
}
trap cleanup EXIT INT TERM

have_cargo() { command -v cargo >/dev/null 2>&1 && cargo --version >/dev/null 2>&1; }
have_cmake() { command -v cmake >/dev/null 2>&1 && cmake --version >/dev/null 2>&1; }

require_runtime() {
  local missing=()
  local command
  for command in curl sha256sum python systemctl install mktemp; do
    command -v "$command" >/dev/null 2>&1 || missing+=("$command")
  done
  ((${#missing[@]} == 0)) || fail "Missing required Omarchy commands: ${missing[*]}"

  if ! have_cargo || ! have_cmake; then
    command -v mise >/dev/null 2>&1 \
      || fail "Rust/Cargo or CMake is missing, and mise is unavailable"
  fi
  command -v c++ >/dev/null 2>&1 || fail "A C++ compiler is required (install base-devel)"
  command -v pkg-config >/dev/null 2>&1 || fail "pkg-config is required (install pkgconf)"
}

write_marker_once() {
  local path=$1 value=$2
  [[ -e $path ]] || printf '%s\n' "$value" > "$path"
}

backup_once() {
  mkdir -p "$BACKUP_DIR"

  if [[ ! -e $BACKUP_DIR/config.existed ]]; then
    if [[ -f $BACKUP_DIR/config.toml ]]; then
      write_marker_once "$BACKUP_DIR/config.existed" yes
    elif [[ -f $CONFIG_FILE ]]; then
      cp -a "$CONFIG_FILE" "$BACKUP_DIR/config.toml"
      write_marker_once "$BACKUP_DIR/config.existed" yes
    else
      write_marker_once "$BACKUP_DIR/config.existed" no
    fi
  fi

  if [[ ! -e $BACKUP_DIR/service.existed ]]; then
    if [[ -f $BACKUP_DIR/voxtype.service ]]; then
      write_marker_once "$BACKUP_DIR/service.existed" yes
      write_marker_once "$BACKUP_DIR/service.enabled" yes
      write_marker_once "$BACKUP_DIR/service.active" yes
    elif [[ -f $SERVICE_FILE ]]; then
      cp -a "$SERVICE_FILE" "$BACKUP_DIR/voxtype.service"
      write_marker_once "$BACKUP_DIR/service.existed" yes
      systemctl --user is-enabled --quiet voxtype.service \
        && write_marker_once "$BACKUP_DIR/service.enabled" yes \
        || write_marker_once "$BACKUP_DIR/service.enabled" no
      systemctl --user is-active --quiet voxtype.service \
        && write_marker_once "$BACKUP_DIR/service.active" yes \
        || write_marker_once "$BACKUP_DIR/service.active" no
    else
      write_marker_once "$BACKUP_DIR/service.existed" no
      write_marker_once "$BACKUP_DIR/service.enabled" no
      write_marker_once "$BACKUP_DIR/service.active" no
    fi
  fi
}

prepare_build() {
  mkdir -p "$CACHE_HOME"
  BUILD_ROOT=$(mktemp -d "$CACHE_HOME/voxtype-native-build.XXXXXX")

  # Keep every Cargo download and build product inside the disposable tree.
  export CARGO_HOME="$BUILD_ROOT/cargo-home"
  export CARGO_TARGET_DIR="$BUILD_ROOT/target"
  export MISE_DATA_DIR="$BUILD_ROOT/mise/data"
  export MISE_CACHE_DIR="$BUILD_ROOT/mise/cache"
  export MISE_CONFIG_DIR="$BUILD_ROOT/mise/config"
  export MISE_STATE_DIR="$BUILD_ROOT/mise/state"
}

build_binary() {
  local jobs=${VOXTYPE_BUILD_JOBS:-$(nproc)}
  local -a runner=()
  ((jobs > 10)) && jobs=10

  if ! have_cargo; then
    runner+=(mise exec rust@1.91.1)
  fi
  if ! have_cmake; then
    ((${#runner[@]})) || runner+=(mise exec)
    runner+=(cmake@4.4.2)
  fi
  ((${#runner[@]} == 0)) || runner+=(--)

  info "Building a CPU-native, Parakeet-GGUF-only binary with $jobs jobs"
  (
    cd "$PROJECT_ROOT"
    CARGO_BUILD_JOBS="$jobs" \
      RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-C target-cpu=native" \
      TRANSCRIBE_CMAKE_ARGS="-DGGML_NATIVE=ON -DTRANSCRIBE_X86_CONSERVATIVE=OFF -DGGML_LLAMAFILE=ON" \
      "${runner[@]}" cargo build --locked --release --no-default-features \
        --features parakeet-gguf --bin voxtype
  )

  mkdir -p "$INSTALL_DIR"
  install -m 0755 "$CARGO_TARGET_DIR/release/voxtype" "$INSTALL_DIR/voxtype.new"
  "$INSTALL_DIR/voxtype.new" --version
  mv -f "$INSTALL_DIR/voxtype.new" "$INSTALL_DIR/voxtype"
  ok "Installed native daemon at $INSTALL_DIR/voxtype"
}

download_model() {
  mkdir -p "$MODEL_DIR"
  if [[ -f $MODEL_PATH ]] && printf '%s  %s\n' "$MODEL_SHA256" "$MODEL_PATH" | sha256sum --check --status; then
    ok "$MODEL_NAME is already downloaded and verified"
    return
  fi

  write_marker_once "$STATE_DIR/model.owned" yes
  info "Downloading the 477 MB Parakeet Unified Q4 model"
  curl --fail --location --retry 3 --continue-at - "$MODEL_URL" --output "$MODEL_PATH.part"
  printf '%s  %s\n' "$MODEL_SHA256" "$MODEL_PATH.part" | sha256sum --check --status \
    || fail "Model checksum did not match"
  mv "$MODEL_PATH.part" "$MODEL_PATH"
  ok "Installed model at $MODEL_PATH"
}

configure_voxtype() {
  mkdir -p "$(dirname "$CONFIG_FILE")"
  if [[ ! -f $CONFIG_FILE ]]; then
    [[ -f /usr/share/omarchy/default/voxtype/config.toml ]] \
      || fail "Omarchy's default Voxtype config was not found"
    cp /usr/share/omarchy/default/voxtype/config.toml "$CONFIG_FILE"
  fi

  python - "$CONFIG_FILE" "$MODEL_NAME" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
model = sys.argv[2]
text = path.read_text()

engine = re.compile(r'(?m)^engine\s*=.*$')
if engine.search(text):
    text = engine.sub('engine = "parakeet"', text, count=1)
else:
    state = re.search(r'(?m)^state_file\s*=.*$', text)
    at = state.end() if state else 0
    text = text[:at] + '\nengine = "parakeet"' + text[at:]

section = '''[parakeet]
model = "{}"
model_type = "tdt"
on_demand_loading = false
streaming = true
# 560 ms chunks with 560 ms of right context.
streaming_left_context_secs = 5.6
streaming_chunk_secs = 0.56
streaming_right_context_secs = 0.56
'''.format(model)

pattern = re.compile(r'(?ms)^\[parakeet\]\n.*?(?=^\[[^\n]+\]\n|\Z)')
if pattern.search(text):
    text = pattern.sub(section + '\n', text, count=1)
else:
    marker = re.search(r'(?m)^\[whisper\]\s*$', text)
    at = marker.start() if marker else len(text)
    text = text[:at] + section + '\n' + text[at:]

path.write_text(text)
PY
  CONFIG_CHANGED=1
  ok "Configured Parakeet Unified Q4 streaming without changing other sections"
}

install_service() {
  mkdir -p "$SERVICE_DIR"
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Voxtype native Parakeet GGUF daemon
Documentation=https://github.com/Rajaniraiyn/voxtype
PartOf=graphical-session.target
After=graphical-session.target

[Service]
Type=simple
ExecStart=$INSTALL_DIR/voxtype daemon
Restart=on-failure
RestartSec=5
Environment=XDG_RUNTIME_DIR=%t

[Install]
WantedBy=graphical-session.target
EOF

  systemctl --user daemon-reload
  systemctl --user enable --now voxtype.service
  systemctl --user restart voxtype.service
  sleep 2
  systemctl --user is-active --quiet voxtype.service \
    || fail "The native Voxtype service did not start"
  journalctl --user -u voxtype.service --since '-10 seconds' --no-pager 2>/dev/null \
    | grep -q 'Model loaded, ready for voice input' \
    || fail "The daemon started but the GGUF model did not become ready"
  ok "Omarchy's existing dictation bindings and bar now use the native daemon"
}

require_runtime
prepare_build
backup_once
install -m 0755 "$PROJECT_ROOT/uninstall-omarchy-native.sh" "$STATE_DIR/uninstall"

# An installation made by the first version of this script already owns its model.
if [[ -d $BACKUP_DIR && -x $INSTALL_DIR/voxtype && ! -e $STATE_DIR/model.owned ]]; then
  write_marker_once "$STATE_DIR/model.owned" yes
fi

build_binary
download_model
configure_voxtype
install_service
CONFIG_CHANGED=0

# Remove the isolated Cargo registry, target tree, and any temporary mise tools now.
rm -rf "$BUILD_ROOT"
BUILD_ROOT=

printf '\n'
ok "Voxtype Native is installed; no compiler or build cache was retained"
printf '  Binary: %s\n  Model:  %s\n  Undo:   %s\n' \
  "$INSTALL_DIR/voxtype" "$MODEL_PATH" "$STATE_DIR/uninstall"
