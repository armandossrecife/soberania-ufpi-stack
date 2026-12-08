#!/usr/bin/env bash
# Indexa a Resolução 177/2012 no pgvector (tabela res177), pelo gateway.
# Rode na raiz do soberania-ufpistack (ou de qualquer lugar: o script acha a pasta).
#
# Uso: ./indexar-177.sh                 # indexa só se a tabela estiver vazia
#      ./indexar-177.sh --reindexar     # apaga e indexa de novo
#      ./indexar-177.sh outro.txt [--reindexar]   # outro arquivo de texto
#      ./indexar-177.sh --status        # só mostra quantos trechos há no índice
set -euo pipefail

PASTA="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHAT="$PASTA/chatbot"
ENV_FILE="$PASTA/.env"
VENV="$CHAT/.venv"

info() { echo -e "\n\033[1;34m==> $*\033[0m"; }
ok()   { echo -e "\033[1;32mOK\033[0m  $*"; }
erro() { echo -e "\033[1;31mERRO: $*\033[0m" >&2; exit 1; }
porta_aberta() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
ler_env() { grep -E "^$1=" "$ENV_FILE" | tail -1 | cut -d= -f2- | tr -d '"'"'"; }

# ---- argumentos
REINDEXAR=""; STATUS=0; ARQ="$CHAT/dados/resolucao_177_2012.txt"
for a in "$@"; do
  case "$a" in
    --reindexar) REINDEXAR="--reindexar" ;;
    --status)    STATUS=1 ;;
    -h|--help)   sed -n '2,8p' "$0"; exit 0 ;;
    *)           ARQ="$(realpath "$a")" ;;
  esac
done

# ---- 1. conferências
info "1/4 Conferindo arquivos e serviços"
[ -f "$ENV_FILE" ] || erro ".env não encontrado em $PASTA (rode ./preparar-stack.sh)"
[ -f "$CHAT/indexar_177.py" ] || erro "chatbot/indexar_177.py não encontrado"
if [ "$STATUS" = 0 ]; then
  [ -s "$ARQ" ] || erro "texto não encontrado: $ARQ (coloque-o em chatbot/dados/resolucao_177_2012.txt)"
  ok "texto: ${ARQ#$PASTA/} ($(grep -c '^Art\.' "$ARQ") artigos)"
fi
curl -sf --max-time 5 localhost:8080/healthz >/dev/null || erro "gateway fora em localhost:8080 (./subir-por-etapas.sh status)"
ok "gateway em localhost:8080"
porta_aberta 5432 || erro "PostgreSQL fora em 127.0.0.1:5432 (docker compose ps db)"
ok "PostgreSQL em 127.0.0.1:5432"

# ---- 2. ambiente Python (criado uma vez; reinstala só se requirements.txt mudar)
info "2/4 Ambiente Python (chatbot/.venv)"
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
ok "dependências prontas"

# ---- 3. variáveis do .env
info "3/4 Variáveis lidas do .env"
GATEWAY_KEY="$(ler_env GATEWAY_KEY)"; PG_PASS="$(ler_env PG_PASS)"
PG_USER="$(ler_env PG_USER)"; PG_USER="${PG_USER:-rag}"
PG_DB="$(ler_env PG_DB)";     PG_DB="${PG_DB:-soberania}"
EMBED_MODEL="$(ler_env EMBED_MODEL)"; EMBED_MODEL="${EMBED_MODEL:-intfloat/multilingual-e5-base}"
[ -n "$GATEWAY_KEY" ] || erro "GATEWAY_KEY vazia no .env"
[ -n "$PG_PASS" ]     || erro "PG_PASS vazia no .env"
# senha codificada para URL: caracteres especiais não quebram o DSN
SENHA="$(python3 -c 'import sys, urllib.parse as u; print(u.quote(sys.argv[1], safe=""))' "$PG_PASS")"
export GATEWAY_KEY EMBED_MODEL GATEWAY_URL="http://localhost:8080/v1"
export PG_DSN="postgresql://$PG_USER:$SENHA@127.0.0.1:5432/$PG_DB"
ok "GATEWAY_KEY ${GATEWAY_KEY:0:10}… | banco $PG_DB (usuário $PG_USER) | embeddings $EMBED_MODEL"

contar() {
  "$VENV/bin/python" - <<'PY'
import os, psycopg
c = psycopg.connect(os.environ["PG_DSN"])
n, a = c.execute("SELECT count(*), count(DISTINCT artigo) FROM res177").fetchone()
v = c.execute("SELECT string_agg(DISTINCT coalesce(versao, '—'), ', ') FROM res177").fetchone()[0]
print(f"{n} trechos, {a} artigos" + (f" (versão: {v})" if n else ""))
PY
}

if [ "$STATUS" = 1 ]; then
  info "Índice atual"; echo "  $(contar)"; exit 0
fi

# ---- 4. indexação (o indexar_177.py roda dentro de chatbot/)
info "4/4 Indexando ${REINDEXAR:+(reindexação completa)}"
echo "Antes: $(contar)"
cd "$CHAT"
"$VENV/bin/python" indexar_177.py "$ARQ" $REINDEXAR
echo "Depois: $(contar)"
echo -e "\n\033[1;32mIndexação concluída.\033[0m Teste o chatbot com: ./testar-chatbot-177.sh"
