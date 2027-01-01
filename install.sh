#!/usr/bin/env bash
set -Eeuo pipefail

APP_NAME='linuxmint-postinstall-ui'
IMAGE_NAME='localhost/linuxmint-postinstall:local'
PORT='8765'
BIND_ADDRESS="${MINTPOSTINSTALL_BIND_ADDRESS:-127.0.0.1}"
PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/linuxmint-postinstall"
SELECTION_FILE="$STATE_DIR/selections.json"
LOG_FILE="$STATE_DIR/install.log"
STATUS_FILE="$STATE_DIR/install.status"
PROGRESS_FILE="$STATE_DIR/install.progress"
CANCEL_FILE="$STATE_DIR/install.cancel"
AUTH_FILE=''
ROOT_AGENT_PID=''
ROOT_AGENT_DIR=''
APP_STARTED=0
KEEP_APP=0

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'Erro: %s\n' "$*" >&2; exit 1; }

[[ -r /etc/os-release ]] || die 'nao consegui identificar a distribuicao.'
# shellcheck disable=SC1091
. /etc/os-release
case "${ID:-}" in
  linuxmint) ;;
  *) die "este instalador foi feito para Linux Mint (detectado: ${PRETTY_NAME:-desconhecido})." ;;
esac
[[ "$(uname -m)" == x86_64 || "$(uname -m)" == aarch64 ]] || die "arquitetura nao suportada: $(uname -m)."
command -v sudo >/dev/null || die 'sudo nao foi encontrado.'
command -v python3 >/dev/null || die 'python3 nao foi encontrado no Linux Mint.'
case "$BIND_ADDRESS" in
  127.0.0.1|0.0.0.0) ;;
  *) die 'MINTPOSTINSTALL_BIND_ADDRESS aceita apenas 127.0.0.1 ou 0.0.0.0.' ;;
esac

log 'Autenticando uma vez para iniciar o executor privilegiado.'
sudo -v || die 'nao foi possivel autenticar sudo.'
command -v xdg-open >/dev/null || die 'xdg-open nao foi encontrado; instale xdg-utils e rode novamente.'

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
rm -f "$SELECTION_FILE" "$LOG_FILE" "$CANCEL_FILE"
printf 'waiting\n' > "$STATUS_FILE"
printf '0|Aguardando confirmação\n' > "$PROGRESS_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

cleanup() {
  local exit_code=$? status=''
  [[ ! -f "$STATUS_FILE" ]] || status="$(<"$STATUS_FILE")"
  if [[ -n "$ROOT_AGENT_PID" ]] && [[ "$status" != completed && "$status" != failed && "$status" != cancelled ]]; then
    : > "$CANCEL_FILE"
  fi
  if ((APP_STARTED)) && { ((exit_code != 0)) || [[ "$status" == cancelled || "$status" == failed ]]; }; then
    KEEP_APP=1
  fi
  if [[ "$KEEP_APP" != 1 ]] && command -v podman >/dev/null; then
    podman stop --time 1 "$APP_NAME" >/dev/null 2>&1 || true
    podman rm -f "$APP_NAME" >/dev/null 2>&1 || true
  fi
  [[ -z "$AUTH_FILE" ]] || rm -f "$AUTH_FILE"
}
trap cleanup EXIT
trap 'printf "cancelled\n" > "$STATUS_FILE"; : > "$CANCEL_FILE"; exit 130' INT
trap 'printf "cancelled\n" > "$STATUS_FILE"; : > "$CANCEL_FILE"; exit 143' TERM

log 'Iniciando o executor privilegiado como root.'
ROOT_AGENT_DIR="$(sudo -n mktemp -d /run/linuxmint-postinstall.XXXXXX)"
sudo -n install -o root -g root -m 700 "$PROJECT_DIR/install-root.sh" "$ROOT_AGENT_DIR/install-root.sh"
sudo -n bash "$ROOT_AGENT_DIR/install-root.sh" \
  "$STATE_DIR" \
  "$USER" \
  "${XDG_CURRENT_DESKTOP:-}" \
  "${DISPLAY:-}" \
  "${DBUS_SESSION_BUS_ADDRESS:-}" \
  &
ROOT_AGENT_PID=$!

if ! command -v podman >/dev/null; then
  log 'Instalando Podman pelo APT (runtime rootless, sem Docker).'
  sudo -n bash -c 'apt-get update && apt-get install -y podman'
fi

log 'Construindo a imagem local da interface.'
AUTH_FILE="$(mktemp "$STATE_DIR/podman-auth.XXXXXX")"
chmod 600 "$AUTH_FILE"
printf '{"auths":{}}\n' > "$AUTH_FILE"
podman build --authfile "$AUTH_FILE" --pull=missing --tag "$IMAGE_NAME" --file "$PROJECT_DIR/Containerfile" "$PROJECT_DIR"

log "Iniciando a interface em http://127.0.0.1:$PORT (somente loopback)."
podman rm --force "$APP_NAME" >/dev/null 2>&1 || true
podman run --detach --rm \
  --name "$APP_NAME" \
  --publish "$BIND_ADDRESS:$PORT:8080" \
  --volume "$STATE_DIR:/data:rw" \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid,size=16m \
  --cap-drop=all \
  --security-opt=no-new-privileges \
  --pids-limit=64 \
  --memory=128m \
  "$IMAGE_NAME" >/dev/null
APP_STARTED=1

if [[ "${MINTPOSTINSTALL_OPEN_BROWSER:-1}" == 1 ]]; then
  xdg-open "http://127.0.0.1:$PORT" >/dev/null 2>&1 || true
fi
printf 'A interface abriu no navegador. Revise as tarefas e confirme na propria pagina.\n'
printf 'O executor privilegiado aguarda a confirmacao; pressione Ctrl+C para cancelar enquanto aguarda.\n'
while :; do
  status="$(<"$STATUS_FILE")"
  case "$status" in
    completed)
      KEEP_APP=1
      log 'Instalacao concluida. O app continua aberto para manter o log disponivel.'
      break
      ;;
    failed)
      KEEP_APP=1
      die 'o executor encontrou um erro; consulte o log no navegador.'
      ;;
    cancelled)
      KEEP_APP=1
      log 'Instalacao cancelada.'
      break
      ;;
  esac
  if ! podman container exists "$APP_NAME"; then die 'o container da interface parou inesperadamente.'; fi
  if ! kill -0 "$ROOT_AGENT_PID" 2>/dev/null; then
    status="$(<"$STATUS_FILE")"
    [[ "$status" == completed || "$status" == failed || "$status" == cancelled ]] || die 'o executor privilegiado parou inesperadamente.'
  fi
  sleep 1
done
wait "$ROOT_AGENT_PID" 2>/dev/null || true
