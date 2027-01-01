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
AUTH_FILE=''
KEEP_APP=0
APP_STARTED=0
SUDO_KEEPALIVE_PID=''

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'Erro: %s\n' "$*" >&2; exit 1; }
set_progress() { printf '%s|%s\n' "$1" "$2" > "$PROGRESS_FILE"; }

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

log 'Autenticando sudo uma vez para as tarefas administrativas.'
sudo -v || die 'nao foi possivel autenticar sudo.'
sudo_keepalive() {
  while sleep 45; do
    sudo -n -v || exit 1
  done
}
sudo_keepalive </dev/null >/dev/null 2>&1 &
SUDO_KEEPALIVE_PID=$!

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
rm -f "$SELECTION_FILE" "$LOG_FILE"
printf 'waiting\n' > "$STATUS_FILE"
set_progress 0 'Aguardando confirmação'
exec > >(tee -a "$LOG_FILE") 2>&1

cleanup() {
  local exit_code=$? status=''
  if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
    kill "$SUDO_KEEPALIVE_PID" >/dev/null 2>&1 || true
    wait "$SUDO_KEEPALIVE_PID" >/dev/null 2>&1 || true
  fi
  [[ ! -f "$STATUS_FILE" ]] || status="$(<"$STATUS_FILE")"
  if ((exit_code != 0)) && [[ "$status" != completed && "$status" != cancelled ]]; then
    printf 'failed\n' > "$STATUS_FILE"
    printf '\n==> A instalacao terminou com erro (codigo %s).\n' "$exit_code"
  fi
  if ((APP_STARTED)) && { ((exit_code != 0)) || [[ "$status" == cancelled ]]; }; then
    KEEP_APP=1
  fi
  if [[ "$KEEP_APP" != 1 ]]; then
    podman stop --time 1 "$APP_NAME" >/dev/null 2>&1 || true
    podman rm -f "$APP_NAME" >/dev/null 2>&1 || true
  fi
  [[ -z "$AUTH_FILE" ]] || rm -f "$AUTH_FILE"
}
trap cleanup EXIT
trap 'printf "cancelled\n" > "$STATUS_FILE"; exit 130' INT
trap 'printf "cancelled\n" > "$STATUS_FILE"; exit 143' TERM

command -v xdg-open >/dev/null || die 'xdg-open nao foi encontrado; instale xdg-utils e rode novamente.'
if ! command -v podman >/dev/null; then
  log 'Instalando Podman pelo APT (runtime rootless, sem Docker).'
  sudo apt-get update
  sudo apt-get install -y podman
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
printf 'A interface abriu no navegador. Escolha as tarefas e clique em “Prosseguir com a instalação”.\n'
printf 'Pressione Ctrl+C aqui para cancelar.\n'
while [[ ! -s "$SELECTION_FILE" ]]; do
  if ! podman container exists "$APP_NAME"; then die 'o container da interface parou inesperadamente.'; fi
  sleep 1
done
printf 'running\n' > "$STATUS_FILE"
set_progress 5 'Validando a seleção'
log 'Confirmacao recebida pela interface. Iniciando as tarefas selecionadas.'

selection_text="$(python3 - "$SELECTION_FILE" <<'PY'
import json
import sys

allowed = {
    "upgrade.refresh", "upgrade.apply",
    "essentials.git", "essentials.curl", "essentials.wget", "essentials.build-essential",
    "codecs.mint-meta", "flatpak.package", "flatpak.flathub",
    "tray.package", "tray.enable", "zsh.package", "zsh.oh-my-zsh", "zsh.default-shell",
    "ssh-client.package", "ssh-server.package", "ssh-server.enable",
    "media.vlc", "media.mpv", "media.ffmpeg", "copyq.package", "docker.engine", "docker.compose",
    "gnome.xorg", "python.venv",
}
try:
    payload = json.load(open(sys.argv[1], encoding="utf-8"))
    selected = payload["selected"]
    if not isinstance(selected, list) or not all(isinstance(item, str) and item in allowed for item in selected):
        raise ValueError("invalid selection")
except (OSError, KeyError, TypeError, ValueError, json.JSONDecodeError) as error:
    print(f"Selecoes invalidas: {error}", file=sys.stderr)
    sys.exit(1)
print("\n".join(sorted(set(selected))))
PY
)" || die 'nao foi possivel validar as selecoes.'
selections=()
if [[ -n "$selection_text" ]]; then
  mapfile -t selections <<< "$selection_text"
fi

if ((${#selections[@]} == 0)); then
  log 'Nenhuma tarefa foi selecionada; saindo sem alterar pacotes.'
  printf 'completed\n' > "$STATUS_FILE"
  set_progress 100 'Concluído sem alterações'
  KEEP_APP=1
  exit 0
fi

has_selection() {
  local wanted="$1" item
  for item in "${selections[@]}"; do
    [[ "$item" == "$wanted" ]] && return 0
  done
  return 1
}

log 'Subopcoes selecionadas:'
for selection in "${selections[@]}"; do
  case "$selection" in
    upgrade.refresh) printf '  - Atualizar indices do APT\n' ;;
    upgrade.apply) printf '  - Instalar atualizacoes disponiveis\n' ;;
    essentials.git) printf '  - Git\n' ;;
    essentials.curl) printf '  - curl\n' ;;
    essentials.wget) printf '  - wget\n' ;;
    essentials.build-essential) printf '  - build-essential\n' ;;
    codecs.mint-meta) printf '  - Codecs multimidia do Mint\n' ;;
    flatpak.package) printf '  - Pacote Flatpak\n' ;;
    flatpak.flathub) printf '  - Remoto Flathub para este usuario\n' ;;
    tray.package) printf '  - Pacote AppIndicator\n' ;;
    tray.enable) printf '  - Habilitar AppIndicator na sessao GNOME\n' ;;
    zsh.package) printf '  - Pacote Zsh\n' ;;
    zsh.oh-my-zsh) printf '  - Oh My Zsh e configuracao inicial\n' ;;
    zsh.default-shell) printf '  - Definir Zsh como shell padrao\n' ;;
    ssh-client.package) printf '  - openssh-client\n' ;;
    ssh-server.package) printf '  - openssh-server\n' ;;
    ssh-server.enable) printf '  - Habilitar e iniciar o servico SSH\n' ;;
    media.vlc) printf '  - VLC\n' ;;
    media.mpv) printf '  - MPV\n' ;;
    media.ffmpeg) printf '  - FFmpeg\n' ;;
    copyq.package) printf '  - CopyQ\n' ;;
    docker.engine) printf '  - Docker Engine (docker.io)\n' ;;
    docker.compose) printf '  - Docker Compose v2 (docker compose)\n' ;;
    gnome.xorg) printf '  - GNOME on Xorg como sessao padrao\n' ;;
    python.venv) printf '  - python3-venv\n' ;;
  esac
done
apt_packages=()
declare -A apt_package_seen=()
add_apt_package() {
  local package="$1"
  if [[ -z "${apt_package_seen[$package]+present}" ]]; then
    apt_package_seen[$package]=1
    apt_packages+=("$package")
  fi
}
package_is_installed() {
  local status
  status="$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)"
  [[ "$status" == installed ]]
}
for selection in "${selections[@]}"; do
  case "$selection" in
    essentials.git) add_apt_package git ;;
    essentials.curl) add_apt_package curl ;;
    essentials.wget) add_apt_package wget ;;
    essentials.build-essential) add_apt_package build-essential ;;
    codecs.mint-meta) add_apt_package mint-meta-codecs ;;
    flatpak.package|flatpak.flathub) add_apt_package flatpak ;;
    tray.package|tray.enable) add_apt_package gnome-shell-extension-appindicator ;;
    zsh.package|zsh.default-shell) add_apt_package zsh ;;
    zsh.oh-my-zsh) add_apt_package zsh; add_apt_package git ;;
    ssh-client.package) add_apt_package openssh-client ;;
    ssh-server.package|ssh-server.enable) add_apt_package openssh-server ;;
    media.vlc) add_apt_package vlc ;;
    media.mpv) add_apt_package mpv ;;
    media.ffmpeg) add_apt_package ffmpeg ;;
    copyq.package) add_apt_package copyq ;;
    docker.engine) add_apt_package docker.io ;;
    docker.compose)
      add_apt_package docker.io
      if ! package_is_installed docker-compose-v2 && ! package_is_installed docker-compose-plugin; then
        add_apt_package docker-compose-v2
      fi
      ;;
    gnome.xorg)
      add_apt_package gnome-session
      add_apt_package gnome-shell
      add_apt_package accountsservice
      add_apt_package xserver-xorg-core
      ;;
    python.venv) add_apt_package python3-venv ;;
  esac
done

if ((${#apt_packages[@]} > 0)) || has_selection upgrade.refresh || has_selection upgrade.apply; then
  set_progress 12 'Atualizando índices do APT'
  log 'Atualizando indices do APT.'
  sudo apt-get update
fi
if ((${#apt_packages[@]} > 0)); then
  set_progress 42 'Instalando pacotes selecionados'
  log 'Instalando pacotes selecionados.'
  sudo apt-get install -y "${apt_packages[@]}"
fi
if has_selection upgrade.apply; then
  set_progress 64 'Aplicando atualizações do sistema'
  log 'Aplicando atualizacoes disponiveis.'
  sudo apt-get upgrade -y
fi

if has_selection flatpak.flathub; then
  set_progress 72 'Configurando Flathub'
  log 'Adicionando Flathub no escopo do usuario.'
  flatpak remote-add --user --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
fi

if has_selection zsh.oh-my-zsh; then
  set_progress 78 'Configurando Oh My Zsh'
  log 'Configurando Oh My Zsh.'
  if [[ ! -d "$HOME/.oh-my-zsh" ]]; then
    GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git "$HOME/.oh-my-zsh"
  fi
  if [[ ! -f "$HOME/.zshrc" ]] || ! grep -Fq 'oh-my-zsh.sh' "$HOME/.zshrc"; then
    if [[ -f "$HOME/.zshrc" ]]; then
      backup="$HOME/.zshrc.pre-linuxmint-postinstall.$(date +%Y%m%d%H%M%S)"
      cp -a "$HOME/.zshrc" "$backup"
      printf 'Configuracao anterior preservada em %s\n' "$backup"
    fi
    cp "$HOME/.oh-my-zsh/templates/zshrc.zsh-template" "$HOME/.zshrc"
  fi
fi
if has_selection zsh.default-shell; then
  set_progress 82 'Definindo Zsh como shell padrão'
  zsh_path="$(command -v zsh)"
  chsh -s "$zsh_path" || printf 'Zsh foi instalado; nao consegui alterar o shell padrao. Rode: chsh -s %s\n' "$zsh_path"
  printf 'Zsh sera usado como shell padrao no proximo login.\n'
fi

if has_selection ssh-server.enable; then
  set_progress 86 'Habilitando o servidor SSH'
  log 'Habilitando o servidor OpenSSH para iniciar junto com o sistema.'
  sudo systemctl enable --now ssh
fi

if has_selection tray.enable; then
  set_progress 90 'Configurando ícones de bandeja'
  if [[ "${XDG_CURRENT_DESKTOP:-}" == *GNOME* ]] && command -v gnome-extensions >/dev/null; then
    gnome-extensions enable ubuntu-appindicators@ubuntu.com || printf 'Pacote instalado. Se a extensao ainda nao aparecer, encerre e reabra a sessao GNOME e habilite ubuntu-appindicators@ubuntu.com.\n'
  else
    printf 'Pacote instalado. A extensao so vale para uma sessao GNOME; habilite ubuntu-appindicators@ubuntu.com nela.\n'
  fi
fi

if has_selection gnome.xorg; then
  set_progress 94 'Configurando GNOME on Xorg'
  [[ -f /usr/share/xsessions/gnome-xorg.desktop ]] || die 'a sessao GNOME on Xorg nao apareceu em /usr/share/xsessions/gnome-xorg.desktop.'
  login_user="$(id -un)"
  sudo python3 - "$login_user" <<'PY'
from pathlib import Path
import os
import re
import stat
import sys
import tempfile

username = sys.argv[1]
if not re.fullmatch(r"[a-z_][a-z0-9_-]*[$]?", username):
    raise SystemExit("Nome de usuario invalido para AccountsService.")
path = Path("/var/lib/AccountsService/users") / username
path.parent.mkdir(parents=True, exist_ok=True)
try:
    original = path.read_text(encoding="utf-8")
    mode = stat.S_IMODE(path.stat().st_mode)
except FileNotFoundError:
    original = ""
    mode = 0o644
lines = original.splitlines()
section_start = next((i for i, line in enumerate(lines) if line.strip() == "[User]"), None)
if section_start is None:
    if lines and lines[-1] != "":
        lines.append("")
    lines.extend(["[User]", "XSession=gnome-xorg"])
else:
    section_end = next((i for i in range(section_start + 1, len(lines)) if lines[i].lstrip().startswith("[")), len(lines))
    section = lines[section_start:section_end]
    updated = []
    written = False
    for line in section:
        if re.match(r"^\s*XSession\s*=", line):
            if not written:
                updated.append("XSession=gnome-xorg")
                written = True
        else:
            updated.append(line)
    if not written:
        updated.insert(1, "XSession=gnome-xorg")
    lines[section_start:section_end] = updated
fd, temporary = tempfile.mkstemp(prefix=".accountsservice-", dir=path.parent)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as target:
        target.write("\n".join(lines) + "\n")
        target.flush()
        os.fsync(target.fileno())
    os.chmod(temporary, mode)
    os.chown(temporary, 0, 0)
    os.replace(temporary, path)
finally:
    if os.path.exists(temporary):
        os.unlink(temporary)
PY
  printf 'GNOME on Xorg ficou como sessao padrao para %s no proximo login.\n' "$login_user"
fi

log 'Concluido.'
set_progress 100 'Instalação concluída'
printf 'completed\n' > "$STATUS_FILE"
KEEP_APP=1
