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
STATUS_FILE="$STATE_DIR/install.status"
PROGRESS_FILE="$STATE_DIR/install.progress"
CANCEL_FILE="$STATE_DIR/install.cancel"
ACTIVE_FILE="$STATE_DIR/install.active"

log() { printf '\n==> %s\n' "$*"; }
set_status() { printf '%s\n' "$1" > "$STATUS_FILE"; }
set_progress() { printf '%s|%s\n' "$1" "$2" > "$PROGRESS_FILE"; }
die() { printf 'Erro: %s\n' "$*" >&2; exit 1; }

[[ "$(id -u)" == 0 ]] || die 'o executor precisa rodar como root.'
passwd_entry="$(getent passwd "$TARGET_USER")" || die 'usuario alvo nao existe.'
IFS=: read -r _ _ TARGET_UID _ _ TARGET_HOME _ <<< "$passwd_entry"

run_as_user() {
  runuser -u "$TARGET_USER" -- env \
    HOME="$TARGET_HOME" USER="$TARGET_USER" LOGNAME="$TARGET_USER" \
    XDG_RUNTIME_DIR="/run/user/$TARGET_UID" XDG_CURRENT_DESKTOP="$TARGET_DESKTOP" \
    DISPLAY="$TARGET_DISPLAY" DBUS_SESSION_BUS_ADDRESS="$TARGET_DBUS" "$@"
}

finish() {
  local exit_code=$?
  if ((exit_code != 0)); then
    printf '[]\n' > "$ACTIVE_FILE"
    set_status failed
    log "Executor privilegiado terminou com erro (codigo $exit_code)."
  fi
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cancel_if_requested() {
  if [[ -e "$CANCEL_FILE" ]]; then
    set_status cancelled
    log 'Cancelado antes da proxima etapa.'
    exit 0
  fi
}

set_status running
set_progress 5 'Validando a seleção'
cancel_if_requested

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
  set_progress 100 'Concluído sem alterações'
  set_status completed
  printf '[]\n' > "$ACTIVE_FILE"
  exit 0
fi

clear_active() {
  local completed="$1" item
  local remaining=()
  for item in "${selections[@]}"; do [[ "$item" == "$completed" ]] || remaining+=("$item"); done
  selections=("${remaining[@]}")
  python3 - "$ACTIVE_FILE" "${selections[@]}" <<'PYACTIVE'
import json,sys
open(sys.argv[1], "w").write(json.dumps(sys.argv[2:]) + "\n")
PYACTIVE
}

has_selection() {
  local wanted="$1" item
  for item in "${selections[@]}"; do
    [[ "$item" == "$wanted" ]] && return 0
  done
  return 1
}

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
  local package_status
  package_status="$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)"
  [[ "$package_status" == installed ]]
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

printf '%s\n' "$(printf '%s\n' "${selections[@]}" | python3 -c 'import json,sys; print(json.dumps([x.strip() for x in sys.stdin if x.strip()]))')" > "$ACTIVE_FILE"
if ((${#apt_packages[@]} > 0)) || has_selection upgrade.refresh || has_selection upgrade.apply; then
  cancel_if_requested
  set_progress 12 'Atualizando índices do APT'
  log 'Atualizando indices do APT como root.'
  apt-get update
  selections=("${selections[@]/upgrade.refresh}")
  printf '%s\n' "$(python3 -c 'import json,sys; print(json.dumps([x for x in sys.argv[1:] if x]))' "${selections[@]}")" > "$ACTIVE_FILE"
fi
if ((${#apt_packages[@]} > 0)); then
  cancel_if_requested
  set_progress 42 'Instalando pacotes selecionados'
  log 'Instalando pacotes selecionados como root.'
  apt-get install -y "${apt_packages[@]}"
  remaining=()
  for item in "${selections[@]}"; do
    case "$item" in
      essentials.*|codecs.*|flatpak.package|tray.package|zsh.package|ssh-client.package|ssh-server.package|media.*|copyq.package|docker.*|python.venv) ;;
      *) remaining+=("$item") ;;
    esac
  done
  selections=("${remaining[@]}")
  printf '%s\n' "$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${selections[@]}")" > "$ACTIVE_FILE"
fi
if has_selection upgrade.apply; then
  cancel_if_requested
  set_progress 64 'Aplicando atualizações do sistema'
  log 'Aplicando atualizacoes disponiveis como root.'
  apt-get upgrade -y
  selections=("${selections[@]/upgrade.apply}")
  printf '%s\n' "$(python3 -c 'import json,sys; print(json.dumps([x for x in sys.argv[1:] if x]))' "${selections[@]}")" > "$ACTIVE_FILE"
fi

if has_selection flatpak.flathub; then
  cancel_if_requested
  set_progress 72 'Configurando Flathub'
  log 'Adicionando Flathub no escopo do usuario.'
  run_as_user flatpak remote-add --user --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
  clear_active flatpak.flathub
fi

if has_selection zsh.oh-my-zsh; then
  cancel_if_requested
  set_progress 78 'Configurando Oh My Zsh'
  log 'Configurando Oh My Zsh.'
  if [[ ! -d "$TARGET_HOME/.oh-my-zsh" ]]; then
    run_as_user env GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git "$TARGET_HOME/.oh-my-zsh"
  fi
  if [[ ! -f "$TARGET_HOME/.zshrc" ]] || ! grep -Fq 'oh-my-zsh.sh' "$TARGET_HOME/.zshrc"; then
    if [[ -f "$TARGET_HOME/.zshrc" ]]; then
      backup="$TARGET_HOME/.zshrc.pre-linuxmint-postinstall.$(date +%Y%m%d%H%M%S)"
      run_as_user cp -a "$TARGET_HOME/.zshrc" "$backup"
      printf 'Configuracao anterior preservada em %s\n' "$backup"
    fi
    run_as_user cp "$TARGET_HOME/.oh-my-zsh/templates/zshrc.zsh-template" "$TARGET_HOME/.zshrc"
  fi
  clear_active zsh.oh-my-zsh
fi
if has_selection zsh.default-shell; then
  cancel_if_requested
  set_progress 82 'Definindo Zsh como shell padrão'
  zsh_path="$(command -v zsh)"
  chsh -s "$zsh_path" "$TARGET_USER" || printf 'Zsh foi instalado; nao consegui alterar o shell padrao. Rode: chsh -s %s\n' "$zsh_path"
  printf 'Zsh sera usado como shell padrao no proximo login.\n'
  clear_active zsh.default-shell
fi

if has_selection ssh-server.enable; then
  cancel_if_requested
  set_progress 86 'Habilitando o servidor SSH'
  log 'Habilitando o servidor OpenSSH para iniciar junto com o sistema.'
  systemctl enable --now ssh
  clear_active ssh-server.enable
fi

if has_selection tray.enable; then
  cancel_if_requested
  set_progress 90 'Configurando ícones de bandeja'
  if [[ "$TARGET_DESKTOP" == *GNOME* ]] && command -v gnome-extensions >/dev/null; then
    run_as_user gnome-extensions enable ubuntu-appindicators@ubuntu.com || printf 'Pacote instalado. Se a extensao ainda nao aparecer, encerre e reabra a sessao GNOME e habilite ubuntu-appindicators@ubuntu.com.\n'
  else
    printf 'Pacote instalado. A extensao so vale para uma sessao GNOME; habilite ubuntu-appindicators@ubuntu.com nela.\n'
  fi
  clear_active tray.enable
fi

if has_selection gnome.xorg; then
  cancel_if_requested
  set_progress 94 'Configurando GNOME on Xorg'
  [[ -f /usr/share/xsessions/gnome-xorg.desktop ]] || die 'a sessao GNOME on Xorg nao apareceu em /usr/share/xsessions/gnome-xorg.desktop.'
  python3 - "$TARGET_USER" <<'PY'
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
  printf 'GNOME on Xorg ficou como sessao padrao para %s no proximo login.\n' "$TARGET_USER"
  clear_active gnome.xorg
fi

cancel_if_requested
set_progress 100 'Instalação concluída'
printf '[]\n' > "$ACTIVE_FILE"
log 'Concluido.'
set_status completed
