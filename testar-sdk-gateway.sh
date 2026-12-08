#!/usr/bin/env bash
# Cria (uma vez) a .venv com o SDK da OpenAI e roda testar_sdk_gateway.py.
# Uso: ./testar-sdk-gateway.sh                 # roteiro completo
#      ./testar-sdk-gateway.sh "Sua pergunta"
#      ./testar-sdk-gateway.sh --conversa      # chat interativo
set -euo pipefail
PASTA="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV="$PASTA/.venv"

if [ ! -x "$VENV/bin/python" ]; then
  echo "Criando o ambiente virtual em $VENV (só na primeira vez)…"
  python3 -m venv "$VENV" || { echo "Instale o venv: sudo apt install -y python3-venv"; exit 1; }
fi
"$VENV/bin/python" -c 'import openai' 2>/dev/null || {
  echo "Instalando o SDK da OpenAI…"
  "$VENV/bin/pip" install -q --upgrade pip
  "$VENV/bin/pip" install -q "openai>=1.40"
}
exec "$VENV/bin/python" "$PASTA/testar_sdk_gateway.py" "$@"
