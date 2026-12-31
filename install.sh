#!/usr/bin/env bash
set -Eeuo pipefail

APP_NAME='linuxmint-postinstall-ui'
IMAGE_NAME='localhost/linuxmint-postinstall:local'
PORT='8765'
PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/linuxmint-postinstall"
SELECTION_FILE="$STATE_DIR/selections.json"
AUTH_FILE=''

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

if ! command -v podman >/dev/null; then
  log 'Instalando Podman pelo APT (runtime rootless, sem Docker).'
  sudo apt-get update
  sudo apt-get install -y podman
fi

command -v xdg-open >/dev/null || die 'xdg-open nao foi encontrado; instale xdg-utils e rode novamente.'
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
rm -f "$SELECTION_FILE"

cleanup() {
  podman stop --time 1 "$APP_NAME" >/dev/null 2>&1 || true
  podman rm -f "$APP_NAME" >/dev/null 2>&1 || true
  [[ -z "$AUTH_FILE" ]] || rm -f "$AUTH_FILE"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

log 'Construindo a imagem local da interface.'
AUTH_FILE="$(mktemp "$STATE_DIR/podman-auth.XXXXXX")"
chmod 600 "$AUTH_FILE"
printf '{"auths":{}}\n' > "$AUTH_FILE"
podman build --authfile "$AUTH_FILE" --pull=missing --tag "$IMAGE_NAME" --file "$PROJECT_DIR/Containerfile" "$PROJECT_DIR"

log "Iniciando a interface em http://127.0.0.1:$PORT (somente loopback)."
podman rm --force "$APP_NAME" >/dev/null 2>&1 || true
podman run --detach --rm \
  --name "$APP_NAME" \
  --publish "127.0.0.1:$PORT:8080" \
  --volume "$STATE_DIR:/data:rw" \
  --read-only \
  --tmpfs /tmp:rw,noexec,nosuid,size=16m \
  --cap-drop=all \
  --security-opt=no-new-privileges \
  --pids-limit=64 \
  --memory=128m \
  "$IMAGE_NAME" >/dev/null

xdg-open "http://127.0.0.1:$PORT" >/dev/null 2>&1 || true
printf 'A interface abriu no navegador. Marque as tarefas e clique em “Salvar seleções”.\n'
printf 'Pressione Ctrl+C aqui para cancelar.\n'
while [[ ! -s "$SELECTION_FILE" ]]; do
  if ! podman container exists "$APP_NAME"; then die 'o container da interface parou inesperadamente.'; fi
  sleep 1
done

selection_text="$(python3 - "$SELECTION_FILE" <<'PY'
import json
import sys

allowed = {"upgrade", "essentials", "codecs", "flatpak", "tray-icons"}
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
  exit 0
fi

log 'Tarefas selecionadas:'
for selection in "${selections[@]}"; do
  case "$selection" in
    upgrade) printf '  - Atualizar o sistema\n' ;;
    essentials) printf '  - Git, curl, wget e build-essential\n' ;;
    codecs) printf '  - Codecs multimidia do Mint\n' ;;
    flatpak) printf '  - Flatpak e Flathub para este usuario\n' ;;
    tray-icons) printf '  - Suporte AppIndicator para GNOME\n' ;;
    zsh) printf '  - Zsh, Oh My Zsh e configuracao do shell\n' ;;
    ssh-client) printf '  - Cliente OpenSSH\n' ;;
    ssh-server) printf '  - Servidor OpenSSH habilitado para conexoes recebidas\n' ;;
  esac
done
read -r -p 'Executar estas tarefas no host? [s/N] ' answer
case "$answer" in s|S|sim|SIM|y|Y|yes|YES) ;; *) log 'Cancelado; nenhum pacote foi alterado.'; exit 0 ;; esac

apt_packages=()
for selection in "${selections[@]}"; do
  case "$selection" in
    essentials) apt_packages+=(git curl wget build-essential) ;;
    codecs) apt_packages+=(mint-meta-codecs) ;;
    flatpak) apt_packages+=(flatpak) ;;
    tray-icons) apt_packages+=(gnome-shell-extension-appindicator) ;;
    zsh) apt_packages+=(git zsh) ;;
    ssh-client) apt_packages+=(openssh-client) ;;
    ssh-server) apt_packages+=(openssh-server) ;;
  esac
done
if ((${#apt_packages[@]} > 0)); then
  log 'Instalando pacotes selecionados.'
  sudo apt-get update
  sudo apt-get install -y "${apt_packages[@]}"
fi

for selection in "${selections[@]}"; do
  case "$selection" in
    upgrade)
      log 'Aplicando atualizacoes do sistema.'
      sudo apt-get update
      sudo apt-get upgrade -y
      ;;
    flatpak)
      log 'Adicionando Flathub no escopo do usuario.'
      flatpak remote-add --user --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
      ;;
    zsh)
      log 'Configurando Zsh e Oh My Zsh.'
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
      zsh_path="$(command -v zsh)"
      chsh -s "$zsh_path" || printf 'Zsh foi instalado; nao consegui alterar o shell padrao. Rode: chsh -s %s\n' "$zsh_path"
      printf 'Zsh sera usado como shell padrao no proximo login.\n'
      ;;
    ssh-server)
      log 'Habilitando o servidor OpenSSH para iniciar junto com o sistema.'
      sudo systemctl enable --now ssh
      ;;
    tray-icons)
      if [[ "${XDG_CURRENT_DESKTOP:-}" == *GNOME* ]] && command -v gnome-extensions >/dev/null; then
        gnome-extensions enable ubuntu-appindicators@ubuntu.com || printf 'Pacote instalado. Se a extensao ainda nao aparecer, encerre e reabra a sessao GNOME e habilite ubuntu-appindicators@ubuntu.com.\n'
      else
        printf 'Pacote instalado. A extensao so vale para uma sessao GNOME; habilite ubuntu-appindicators@ubuntu.com nela.\n'
      fi
      ;;
  esac
done

log 'Concluido.'
