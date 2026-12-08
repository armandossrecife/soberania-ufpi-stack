#!/usr/bin/env bash
# Abre o assistente de terminal da Resolução 177/2012 (chatbot/chat_res177.py),
# que usa o RAG da stack: pgvector para a busca e o gateway para a geração.
# Uso: ./chat-177.sh        (rode na raiz do soberania-ufpi-stack)
# Dentro do chat: /historico, /historico N, /limpar, /ajuda, /sair
set -euo pipefail

PASTA="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHAT="$PASTA/chatbot"
ENV_FILE="$PASTA/.env"
VENV="$CHAT/.venv"

erro() { echo -e "\033[1;31mERRO: $*\033[0m" >&2; exit 1; }
porta_aberta() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
ler_env() { grep -E "^$1=" "$ENV_FILE" | tail -1 | cut -d= -f2- | tr -d '"'"'"; }

[ -f "$ENV_FILE" ] || erro ".env não encontrado em $PASTA (rode ./preparar-stack.sh)"
for f in chat_res177.py chatbot_177.py requirements.txt; do
  [ -f "$CHAT/$f" ] || erro "chatbot/$f não encontrado"
done
curl -sf --max-time 5 localhost:8080/healthz >/dev/null || erro "gateway fora em localhost:8080 (./subir-por-etapas.sh status)"
porta_aberta 5432 || erro "PostgreSQL fora em 127.0.0.1:5432 (docker compose ps db)"

# ambiente Python: criado uma vez; reinstala só se requirements.txt mudar
if [ ! -x "$VENV/bin/python" ]; then
  echo "Criando a .venv (só na primeira vez)…"
  python3 -m venv "$VENV" || erro "instale o venv: sudo apt install -y python3-venv"
fi
MARCA="$VENV/.requirements.sha"; SHA="$(sha256sum "$CHAT/requirements.txt" | cut -d' ' -f1)"
if [ "$(cat "$MARCA" 2>/dev/null)" != "$SHA" ]; then
  echo "Instalando dependências…"
  "$VENV/bin/pip" install -q --upgrade pip
  "$VENV/bin/pip" install -q -r "$CHAT/requirements.txt"
  echo "$SHA" > "$MARCA"
fi

# variáveis do .env (a senha é codificada para não quebrar o endereço do banco)
GATEWAY_KEY="$(ler_env GATEWAY_KEY)"; PG_PASS="$(ler_env PG_PASS)"
PG_USER="$(ler_env PG_USER)"; PG_DB="$(ler_env PG_DB)"; SERVED_NAME="$(ler_env SERVED_NAME)"
[ -n "$GATEWAY_KEY" ] && [ -n "$PG_PASS" ] || erro "GATEWAY_KEY ou PG_PASS vazias no .env"
SENHA="$(python3 -c 'import sys, urllib.parse as u; print(u.quote(sys.argv[1], safe=""))' "$PG_PASS")"
export GATEWAY_KEY GATEWAY_URL="http://localhost:8080/v1" SERVED_NAME="${SERVED_NAME:-ufpi-chat}"
export PG_DSN="postgresql://${PG_USER:-rag}:$SENHA@127.0.0.1:5432/${PG_DB:-soberania}"
export PYTHONUNBUFFERED=1

cd "$CHAT"
if porta_aberta 4317; then
  # traces para o Tempo: cada pergunta vira um trace chat.turn → busca → gateway
  export OTEL_SERVICE_NAME=chatbot-177 OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4317 \
         OTEL_EXPORTER_OTLP_INSECURE=true OTEL_TRACES_EXPORTER=otlp \
         OTEL_METRICS_EXPORTER=none OTEL_LOGS_EXPORTER=none
  exec "$VENV/bin/opentelemetry-instrument" "$VENV/bin/python" chat_res177.py
fi
exec "$VENV/bin/python" chat_res177.py
