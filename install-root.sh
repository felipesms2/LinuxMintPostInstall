#!/usr/bin/env bash
set -Eeuo pipefail
umask 022
STATE_DIR="${1:?state directory is required}"
TARGET_USER="${2:?target user is required}"
TARGET_DESKTOP="${3:-}"
TARGET_DISPLAY="${4:-}"
TARGET_DBUS="${5:-}"
ROOT_AGENT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SELECTION_FILE="$STATE_DIR/selections.json"
BATCH_FILE="$STATE_DIR/install.batch"
ACTIVE_FILE="$STATE_DIR/install.active"
STATUS_FILE="$STATE_DIR/install.status"
PROGRESS_FILE="$STATE_DIR/install.progress"
CANCEL_FILE="$STATE_DIR/install.cancel"
set_status() { printf '%s\n' "$1" > "$STATUS_FILE"; }
log() { printf '\n==> %s\n' "$*"; }
[[ "$(id -u)" == 0 ]] || { printf 'Executor precisa rodar como root.\n' >&2; exit 1; }
passwd_entry="$(getent passwd "$TARGET_USER")" || { printf 'Usuario alvo nao existe.\n' >&2; exit 1; }
IFS=: read -r _ _ TARGET_UID _ _ TARGET_HOME _ <<< "$passwd_entry"
last_batch=''
log "Executor privilegiado ativo como UID $(id -u), aguardando seleções da interface."
printf '[]\n' > "$ACTIVE_FILE"
while :; do
  if [[ -e "$CANCEL_FILE" ]]; then
    set_status cancelled
    log 'Executor cancelado.'
    break
  fi
  if [[ -s "$BATCH_FILE" ]]; then
    request_id="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("request_id", ""))' "$BATCH_FILE" 2>/dev/null || true)"
    if [[ -n "$request_id" && "$request_id" != "$last_batch" ]]; then
      last_batch="$request_id"
      printf '%s\n' "$request_id" > "$STATE_DIR/install.current-batch"
      if bash "$ROOT_AGENT_DIR/install-batch-root.sh" "$STATE_DIR" "$TARGET_USER" "$TARGET_DESKTOP" "$TARGET_DISPLAY" "$TARGET_DBUS"; then
        :
      else
        code=$?
        set_status failed
        printf '[]\n' > "$ACTIVE_FILE"
        log "Lote terminou com erro (codigo $code); aguardando nova seleção."
      fi
    fi
  fi
  sleep 1
done
