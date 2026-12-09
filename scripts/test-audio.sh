#!/usr/bin/env bash
# Testa o fone e o microfone no Pi, e mostra o nível captado.
# O Billy é parado durante o teste (ele ocupa o microfone) e religado ao sair.
set -euo pipefail
cd "$(dirname "$0")/.."
wav=/tmp/billy-teste.wav

sudo -n /usr/bin/systemctl stop billy.service
trap 'sudo -n /usr/bin/systemctl start billy.service; rm -f "$wav"' EXIT

echo "1) Tocando um som: você deve ouvir no fone."
aplay -q -D default sounds/speakertest.wav

echo "2) Gravando 6 segundos. FALE AGORA: \"Billy, me conta uma piada\""
arecord -q -D default -f S16_LE -r 48000 -c 1 -d 6 "$wav"

echo "3) Tocando a gravação."
aplay -q -D default "$wav"

# Maior RMS em janelas de 100 ms, na mesma escala do SILENCE_THRESHOLD.
venv/bin/python - "$wav" <<'PY'
import sys, wave
import numpy as np
with wave.open(sys.argv[1]) as w:
    x = np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(float)
n = 4800
rms = [np.sqrt(np.mean(x[i:i + n] ** 2)) for i in range(0, len(x) - n + 1, n)]
print(f"Nível: pico {max(rms):.0f}, ruído de fundo {np.percentile(rms, 10):.0f}, "
      f"amostra máxima {np.abs(x).max():.0f} de 32767")
PY
