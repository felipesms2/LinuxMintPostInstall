# LinuxMintPostInstall

Assistente local de pós-instalação para Linux Mint. Um script autentica o `sudo` uma vez, instala Podman se necessário, abre uma interface no navegador e aplica as tarefas escolhidas após a confirmação na própria página.

## Como executar

```bash
git clone https://github.com/felipesms2/LinuxMintPostInstall.git
cd LinuxMintPostInstall
./install.sh
```

O script aceita Linux Mint em `x86_64` ou `aarch64`. A interface fica em `http://127.0.0.1:8765`, acessível apenas pelo computador local.

## Arquitetura

- **Podman rootless** roda o container da interface; Docker Engine e Docker Desktop não são instalados.
- **Python `http.server`** atende a página e recebe apenas os identificadores das opções predefinidas.
- A página inicia com as subopções marcadas, oferece marcar todas, desmarcar todas, inverter a seleção, expandir todos os detalhes e recolhê-los. O checkbox do card alterna todas as subopções daquele grupo.
- O container não recebe o socket do Podman, não executa comandos de instalação e não tem acesso à rede do host além da porta local publicada.
- O script solicita a senha do `sudo` uma vez no início e inicia um executor persistente como root no host. Esse processo espera a confirmação da página e executa as tarefas administrativas sem depender do prazo do cache `sudo`.
- O executor valida os identificadores permitidos. Configurações de perfil, como Flathub, Oh My Zsh e extensão GNOME, são aplicadas no usuário que iniciou o instalador.
- A página mostra a revisão da seleção antes de iniciar, uma barra com o andamento por etapas e a saída do instalador em tempo real. O terminal também continua exibindo a saída. Depois de cada lote, a seleção pode ser alterada e outra instalação pode ser confirmada sem reiniciar o app. Durante o lote, ficam bloqueados apenas os itens da etapa que ainda está em execução; os demais são liberados assim que sua etapa termina.
- O container permanece disponível ao fim para manter o resultado e o log acessíveis na página. Ao executar o script de novo, a instância anterior é substituída. A imagem fica no armazenamento local do Podman; remova com `podman rmi localhost/linuxmint-postinstall:local`.

A imagem usa Fedora Minimal 45 e instala Python dentro do container. O build usa o registro público Quay e uma configuração temporária de autenticação vazia, para não aproveitar credenciais locais antigas de Docker Hub. A interface não envia telemetria.

Por padrão, a interface só escuta em `127.0.0.1`. Para acessá-la por uma porta encaminhada de uma VM temporária, use `MINTPOSTINSTALL_BIND_ADDRESS=0.0.0.0 MINTPOSTINSTALL_OPEN_BROWSER=0 ./install.sh` e encaminhe a porta TCP 8765 do host para a porta 8765 da VM. O bind em `0.0.0.0` deve ficar restrito à rede NAT da VM.

## Tarefas disponíveis

- Atualizações do sistema (`apt-get upgrade`)
- Git, curl, wget e build-essential
- Codecs multimídia do Mint (`mint-meta-codecs`)
- Flatpak e o repositório Flathub no escopo do usuário
- Suporte AppIndicator para GNOME
- Zsh, Oh My Zsh e Zsh como shell padrão; um `.zshrc` existente ganha backup datado antes de ser substituído
- Cliente OpenSSH
- Servidor OpenSSH, habilitado e iniciado para aceitar conexões recebidas
- VLC, MPV e FFmpeg
- CopyQ
- Docker Engine (`docker.io`) e Docker Compose v2 (`docker compose`)
- Sessão GNOME on Xorg como padrão para o próximo login; Wayland continua disponível
- `python3-venv`

Cada subopção pode ser escolhida separadamente. A opção de bandeja serve a sessões GNOME e pode exigir sair e entrar novamente para a extensão aparecer. O servidor SSH é iniciado quando selecionado; revise a configuração antes de expô-lo à internet. A opção Docker instala um serviço de sistema; o servidor desta interface continua rodando no Podman.

## Desenvolvimento

```bash
podman build --tag localhost/linuxmint-postinstall:local --file Containerfile .
podman run --rm --publish 127.0.0.1:8765:8080 localhost/linuxmint-postinstall:local
```

A interface grava a seleção em `~/.local/state/linuxmint-postinstall/selections.json` durante a execução do instalador.

## Licença

MIT. Veja [LICENSE](LICENSE).
