#!/usr/bin/env bash
# Instala o Billy B-Assistant num Raspberry Pi 4 (Raspberry Pi OS Lite 64-bit).
#
# Uso (no Pi, como usuário normal, NÃO como root):
#     bash install-pi4.sh
#
# Idempotente: pode rodar de novo para atualizar ou depois de plugar o mic.
# Não contém nem pede segredos: a chave da OpenAI vai no .env, à mão.
# Não altera /boot/firmware/config.txt.
#
# Variáveis opcionais:
#   REPO_URL      repositório a clonar (padrão: o fork)
#   SKIP_UPGRADE  1 para pular o "apt-get upgrade"

# Tudo dentro de main() para o bash ler o arquivo inteiro antes de executar:
# o passo 3 faz "git pull" e pode reescrever este próprio script.
set -Eeuo pipefail

REPO_URL="${REPO_URL:-https://github.com/CaioGarcia1/billy-b-assistant.git}"
APP_DIR="$HOME/billy-b-assistant"
LOG_FILE="$HOME/billy-install.log"
ASOUND_MARK="# gerenciado por install-pi4.sh"
SUDO_KEEPALIVE=""

step() { printf '\n=== %s ===\n' "$*"; }

# Define CHAVE=valor no .env somente se ela ainda não estiver definida,
# para não desfazer o que foi ajustado à mão ou pela Web UI.
env_default() {
    local key="$1" value="$2" file="$APP_DIR/.env"
    grep -qE "^[[:space:]]*${key}=" "$file" || printf '%s=%s\n' "$key" "$value" >>"$file"
}

# 1. Pacotes apt: os do README, mais git, ALSA e o necessário para compilar
#    o lgpio via pip no Python 3.13.
install_packages() {
    step "1/7 Pacotes apt"
    sudo apt-get update
    if [[ "${SKIP_UPGRADE:-0}" != 1 ]]; then
        sudo DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
    fi
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
        git curl alsa-utils \
        python3 python3-venv python3-pip python3-dev \
        libportaudio2 ffmpeg liblgpio-dev liblgpio1 swig build-essential pkg-config
}

# 2. ALSA: saída no P2 do Pi 4 e, se houver, o primeiro microfone USB.
#    Usa o nome do card (estável) em vez do número (muda entre boots).
#    O README edita /usr/share/alsa/alsa.conf; aqui só /etc/asound.conf,
#    que não é sobrescrito por atualizações de pacote.
configure_alsa() {
    step "2/7 ALSA"
    if [[ -f /etc/asound.conf ]] && ! grep -qF "$ASOUND_MARK" /etc/asound.conf; then
        echo "/etc/asound.conf existe e não é deste script; mantido como está."
        return
    fi
    local mic="" card
    for card in /proc/asound/card[0-9]*; do
        if [[ -e "$card/usbid" ]] && compgen -G "$card/pcm*c" >/dev/null; then
            mic="$(<"$card/id")"
            break
        fi
    done
    {
        echo "$ASOUND_MARK"
        echo 'pcm.speaker { type plug; slave.pcm "plughw:CARD=Headphones,DEV=0" }'
        if [[ -n "$mic" ]]; then
            echo "pcm.mic { type plug; slave.pcm \"plughw:CARD=$mic,DEV=0\" }"
            echo 'pcm.!default { type asym; playback.pcm "speaker"; capture.pcm "mic" }'
        else
            echo 'pcm.!default { type asym; playback.pcm "speaker" }'
        fi
        echo 'ctl.!default { type hw; card Headphones }'
    } | sudo tee /etc/asound.conf >/dev/null
    echo "Saída: P2 (Headphones). Microfone USB: ${mic:-nenhum plugado}."
}

# 3. Código: clona o fork, ou atualiza sem sobrescrever mudanças locais.
fetch_code() {
    step "3/7 Código"
    if [[ -d "$APP_DIR/.git" ]]; then
        git -C "$APP_DIR" pull --ff-only
    else
        git clone "$REPO_URL" "$APP_DIR"
    fi
    git -C "$APP_DIR" log -1 --oneline
}

# 4. Ambiente virtual e dependências Python.
install_python() {
    step "4/7 venv e dependências Python"
    [[ -x "$APP_DIR/venv/bin/python" ]] || python3 -m venv "$APP_DIR/venv"
    local pip=("$APP_DIR/venv/bin/python" -m pip)
    local oww reqs="requirements.txt"
    oww="$("${pip[@]}" show openwakeword 2>/dev/null | awk '/^Version:/{print $2}' || true)"
    # Com a 0.6.0 já instalada, tira o openwakeword da lista: senão o pip a
    # rebaixa para 0.4.0 (a 0.6.0 pede tflite-runtime, que não há no 3.13).
    if [[ "$oww" == 0.6.0 ]]; then
        reqs="$(mktemp)"
        sed -e '/^openwakeword/d' -e "s|^-c |-c $APP_DIR/|" "$APP_DIR/requirements.txt" >"$reqs"
    fi
    # requirements.txt usa caminhos relativos, então roda de dentro do projeto.
    (cd "$APP_DIR" && "${pip[@]}" install -r "$reqs")
    [[ "$reqs" == requirements.txt ]] || rm -f "$reqs"
    # No Python 3.13 o pip pode escolher o openwakeword 0.4.x (README, seção G).
    oww="$("${pip[@]}" show openwakeword 2>/dev/null | awk '/^Version:/{print $2}' || true)"
    if [[ "$oww" == 0.4.* ]]; then
        "${pip[@]}" uninstall -y openwakeword
        "${pip[@]}" install -c "$APP_DIR/dependencies/legacy-constraints.txt" \
            --upgrade onnxruntime requests scikit-learn scipy tqdm ai-edge-litert
        "${pip[@]}" install --no-deps --upgrade openwakeword==0.6.0
    fi
}

# 5. .env a partir do .env.example. A chave da OpenAI fica comentada.
configure_env() {
    step "5/7 .env"
    local file="$APP_DIR/.env"
    if [[ ! -f "$file" ]]; then
        install -m 600 "$APP_DIR/.env.example" "$file"
    fi
    chmod 600 "$file"
    [[ -z "$(tail -c1 "$file")" ]] || echo >>"$file"
    env_default BILLY_MODEL modern
    env_default BILLY_PINS new
    # Sem isto o app pegaria a primeira saída listada, que pode ser HDMI.
    env_default SPEAKER_PREFERENCE "bcm2835 Headphones"
    # LED desligado: no Pi 4 o modo PWM (GPIO 18) exige root e conflita com o P2.
    env_default STATUS_LED_ENABLED false
    # Brilho 0 impede a Web UI de religar o LED ao salvar as configurações.
    env_default STATUS_LED_BRIGHTNESS 0
    # O padrão do código é hey_billy.onnx, mas o arquivo do repositório é hey-billy.onnx.
    env_default WAKE_WORD_OPENWAKEWORD_MODEL_PATH hey-billy.onnx
    grep -E '^(BILLY_|SPEAKER_|MIC_|STATUS_LED_)' "$file" || true
}

# 6. Serviços systemd (Billy e Web UI), adaptados do usuário "pi" para o atual.
#    Os serviços de Wi-Fi/hotspot do setup/system/install.sh NÃO são instalados.
install_services() {
    step "6/7 Serviços systemd e sudo da Web UI"
    local unit
    for unit in billy.service billy-webconfig.service; do
        sed -e "s|/home/pi/billy-b-assistant|$APP_DIR|g" \
            -e "s|^User=pi$|User=$USER|" \
            "$APP_DIR/setup/system/$unit" | sudo tee "/etc/systemd/system/$unit" >/dev/null
    done
    # Porta 80 sem root. O README usa setcap no python3.11, que não existe no
    # trixie; a capability no serviço é mais restrita.
    sudo mkdir -p /etc/systemd/system/billy-webconfig.service.d
    printf '[Service]\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n' |
        sudo tee /etc/systemd/system/billy-webconfig.service.d/port80.conf >/dev/null

    # A Web UI chama "sudo" para controlar os serviços e desligar o Pi. Libera
    # sem senha SOMENTE esses comandos, com os argumentos exatos.
    local rules tmp cmd
    rules=()
    for cmd in start stop restart "restart --no-block"; do
        rules+=("/usr/bin/systemctl $cmd billy.service")
        rules+=("/usr/bin/systemctl $cmd billy-webconfig.service")
    done
    rules+=("/usr/sbin/shutdown -h now" "/usr/sbin/shutdown -r now")
    tmp="$(mktemp)"
    for cmd in "${rules[@]}"; do
        echo "$USER ALL=(root) NOPASSWD: $cmd"
    done >"$tmp"
    sudo visudo -cf "$tmp"
    sudo install -m 440 -o root -g root "$tmp" /etc/sudoers.d/020_billy-webui
    rm -f "$tmp"

    # O Billy grava o estado de saúde em /run/user/<uid>, que o systemd apaga
    # quando a última sessão SSH termina. "linger" mantém a pasta existindo.
    sudo loginctl enable-linger "$USER"

    sudo systemctl daemon-reload
    sudo systemctl enable billy.service billy-webconfig.service
    sudo systemctl restart billy-webconfig.service billy.service
}

# 7. Relatório. Não falha a instalação: só mostra o estado.
report() {
    step "7/7 Verificação"
    echo "--- aplay -l"; aplay -l || true
    echo "--- arecord -l"; arecord -l || true
    echo "--- aguardando os serviços"; sleep 30
    local unit
    for unit in billy-webconfig billy; do
        echo "--- $unit"
        systemctl --no-pager --full status "$unit.service" | head -n 20 || true
    done
    echo "--- Web UI"
    curl -sS -o /dev/null -w 'HTTP %{http_code}\n' --max-time 10 http://localhost/ || true
    printf '\nPronto. Web UI: http://%s.local  |  Log: %s\n' "$(hostname)" "$LOG_FILE"
    echo "Falta colocar OPENAI_API_KEY em $APP_DIR/.env"
}

main() {
    if [[ $EUID -eq 0 ]]; then
        echo "Rode como usuário normal; o script chama sudo quando precisa." >&2
        exit 1
    fi
    exec > >(tee "$LOG_FILE") 2>&1
    trap 'echo "ERRO na linha $LINENO: $BASH_COMMAND" >&2' ERR

    # Pede a senha uma vez e a mantém válida durante o pip, que é demorado.
    sudo -v
    (while sleep 50; do sudo -n -v || exit; done) >/dev/null 2>&1 &
    SUDO_KEEPALIVE=$!
    trap 'kill "$SUDO_KEEPALIVE" 2>/dev/null || true' EXIT

    install_packages
    configure_alsa
    fetch_code
    install_python
    configure_env
    install_services
    report
}

main "$@"
