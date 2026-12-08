#!/usr/bin/env bash
# Plano B da etapa 3: baixa o modelo de embeddings para ~/.cache/tei-modelos
# usando um contêiner Python temporário (não instala nada no host).
# Depois, no .env:  EMBED_MODEL=/modelos/multilingual-e5-base
# Uso: ./baixar-modelo-embeddings.sh [repo]   (padrão: intfloat/multilingual-e5-base)
set -euo pipefail
REPO="${1:-intfloat/multilingual-e5-base}"
NOME="${REPO##*/}"
DESTINO="$HOME/.cache/tei-modelos"
mkdir -p "$DESTINO"
TOKEN="$(grep -E '^HF_TOKEN=' "$(dirname "$0")/.env" 2>/dev/null | cut -d= -f2- || true)"

echo "==> Baixando $REPO para $DESTINO/$NOME"
docker run --rm -e HF_TOKEN="$TOKEN" -v "$DESTINO":/modelos python:3.11-slim bash -c "
  pip install -q --no-cache-dir huggingface_hub >/dev/null &&
  python - <<PY
from huggingface_hub import snapshot_download
p = snapshot_download('$REPO', local_dir='/modelos/$NOME',
    ignore_patterns=['*.bin', '*.h5', '*.msgpack', '*.ot', 'openvino/*', 'onnx/*'])
print('ok:', p)
PY
  chown -R $(id -u):$(id -g) /modelos/$NOME"

ls -lh "$DESTINO/$NOME" | head -20
echo
echo "Pronto. No .env, use:  EMBED_MODEL=/modelos/$NOME"
echo "Depois: ./subir-por-etapas.sh 3"
