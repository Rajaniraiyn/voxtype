#!/usr/bin/env bash
set -euo pipefail

DATA_HOME=${XDG_DATA_HOME:-$HOME/.local/share}
CONFIG_HOME=${XDG_CONFIG_HOME:-$HOME/.config}
STATE_DIR="$DATA_HOME/voxtype-native"
BACKUP_DIR="$STATE_DIR/backup"
CONFIG_FILE="$CONFIG_HOME/voxtype/config.toml"
SERVICE_FILE="$CONFIG_HOME/systemd/user/voxtype.service"
MODEL_DIR="$DATA_HOME/voxtype/models"
MODEL_PATH="$MODEL_DIR/parakeet-unified-en-0.6b-Q4_K_M.gguf"
KEEP_MODEL=0

info() { printf '\033[36m→\033[0m %s\n' "$*"; }
ok() { printf '\033[32m✓\033[0m %s\n' "$*"; }
marker() {
  if [[ -f $1 ]]; then
    cat "$1"
  else
    printf '%s\n' "$2"
  fi
}

if [[ ${1:-} == --keep-model ]]; then
  KEEP_MODEL=1
elif (($#)); then
  printf 'Usage: %s [--keep-model]\n' "$0" >&2
  exit 2
fi

if [[ ! -d $STATE_DIR ]]; then
  ok "Voxtype Native is not installed"
  exit 0
fi

systemctl --user disable --now voxtype.service 2>/dev/null || true

if [[ $(marker "$BACKUP_DIR/config.existed" yes) == yes ]]; then
  if [[ -f $BACKUP_DIR/config.toml ]]; then
    info "Restoring the configuration saved before Voxtype Native"
    mkdir -p "$(dirname "$CONFIG_FILE")"
    cp -a "$BACKUP_DIR/config.toml" "$CONFIG_FILE"
  fi
else
  rm -f "$CONFIG_FILE"
fi

if [[ $(marker "$BACKUP_DIR/service.existed" yes) == yes ]]; then
  if [[ -f $BACKUP_DIR/voxtype.service ]]; then
    info "Restoring the previous user service"
    mkdir -p "$(dirname "$SERVICE_FILE")"
    cp -a "$BACKUP_DIR/voxtype.service" "$SERVICE_FILE"
  fi
else
  rm -f "$SERVICE_FILE"
fi

systemctl --user daemon-reload
if [[ $(marker "$BACKUP_DIR/service.enabled" yes) == yes ]]; then
  systemctl --user enable voxtype.service >/dev/null 2>&1 || true
fi
if [[ $(marker "$BACKUP_DIR/service.active" yes) == yes ]]; then
  systemctl --user start voxtype.service >/dev/null 2>&1 || true
fi

if ((KEEP_MODEL == 0)) && [[ -e $STATE_DIR/model.owned ]]; then
  info "Removing the GGUF model downloaded by Voxtype Native"
  rm -f "$MODEL_PATH" "$MODEL_PATH.part"
  rmdir "$MODEL_DIR" 2>/dev/null || true
fi

rm -rf "$STATE_DIR"
ok "Removed Voxtype Native and restored the previous Voxtype setup"
if ((KEEP_MODEL)); then
  printf 'Kept model: %s\n' "$MODEL_PATH"
fi
