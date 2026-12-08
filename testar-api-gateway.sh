#!/usr/bin/env bash
# Testa a API compatível com OpenAI SEMPRE pelo gateway (porta 8080), com a
# chave de cliente GATEWAY_KEY do .env. Não usa a chave do vLLM.
#
# Uso: ./testar-api-gateway.sh                       # pergunta padrão
#      ./testar-api-gateway.sh "Quantas faltas reprovam um aluno?"
#      CHAVE=sk-outro-cliente ./testar-api-gateway.sh  # testa outro cliente
#      URL=http://outro-host:8080 ./testar-api-gateway.sh
set -euo pipefail
export LC_ALL=C.UTF-8

PASTA="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$PASTA/.env"
URL="${URL:-http://localhost:8080}"
PERGUNTA="${1:-Olá! Quem é você? Responda em duas frases.}"

info() { echo -e "\n\033[1;34m==> $*\033[0m"; }
ok()   { echo -e "\033[1;32mOK\033[0m  $*"; }
aviso(){ echo -e "\033[1;33mAVISO\033[0m $*"; }
erro() { echo -e "\033[1;31mERRO: $*\033[0m" >&2; exit 1; }

[ -f "$ENV_FILE" ] || erro ".env não encontrado em $PASTA. Rode ./preparar-stack.sh antes."
command -v curl >/dev/null    || erro "curl não instalado (sudo apt install -y curl)."
command -v python3 >/dev/null || erro "python3 não instalado."

# Lê só as variáveis necessárias (sem executar o .env)
ler_env() { grep -E "^$1=" "$ENV_FILE" | tail -1 | cut -d= -f2- | tr -d '"'"'"; }
CHAVE="${CHAVE:-$(ler_env GATEWAY_KEY)}"
MODELO="$(ler_env SERVED_NAME)"; MODELO="${MODELO:-ufpi-chat}"
EMBED="$(ler_env EMBED_MODEL)"; EMBED="${EMBED:-intfloat/multilingual-e5-base}"
[ -n "$CHAVE" ] || erro "GATEWAY_KEY vazia no .env."

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
formatar() { python3 -m json.tool --no-ensure-ascii 2>/dev/null || cat; }
json() { # monta o corpo JSON com segurança (aspas e acentos na pergunta)
  MODELO="$MODELO" PERGUNTA="$PERGUNTA" STREAM="$1" python3 -c '
import json, os
c = {"model": os.environ["MODELO"], "temperature": 0.2, "max_tokens": 300,
     "messages": [{"role": "user", "content": os.environ["PERGUNTA"]}]}
if os.environ["STREAM"] == "1":
    c["stream"] = True
    c["stream_options"] = {"include_usage": True}
print(json.dumps(c))'; }
cabecalho() { grep -i "^$1:" "$TMP/cab" | tail -1 | cut -d: -f2- | tr -d ' \r'; }

info "Gateway: $URL | modelo: $MODELO | chave do cliente: ${CHAVE:0:10}…"

# ---------------------------------------------------------------- 1
info "1/6 Saúde do gateway e dos serviços atrás dele (GET /healthz)"
SAUDE="$(curl -s --max-time 5 "$URL/healthz" || true)"
[ -n "$SAUDE" ] || erro "gateway não respondeu em $URL. Veja: docker compose ps gateway"
echo "$SAUDE"
echo "$SAUDE" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if all(d.values()) else 1)' \
  && ok "llm, embed, redis e clientes ok" \
  || aviso "algum serviço não está saudável; os próximos passos podem falhar"

# ---------------------------------------------------------------- 2
info "2/6 Autenticação: chave inválida deve ser recusada (401)"
CODIGO="$(curl -s -o "$TMP/corpo" -w '%{http_code}' "$URL/v1/models" -H "Authorization: Bearer chave-invalida")"
[ "$CODIGO" = "401" ] && ok "HTTP 401: $(cat "$TMP/corpo")" || erro "esperava 401, veio HTTP $CODIGO"

# ---------------------------------------------------------------- 3
info "3/6 Modelos visíveis para este cliente (GET /v1/models)"
CODIGO="$(curl -s -o "$TMP/corpo" -w '%{http_code}' "$URL/v1/models" -H "Authorization: Bearer $CHAVE")"
[ "$CODIGO" = "401" ] && erro "chave do cliente recusada. Confira: ./gerenciar-clientes.sh listar"
[ "$CODIGO" = "200" ] || erro "HTTP $CODIGO: $(cat "$TMP/corpo")"
python3 -c 'import json,sys; print("  ", [m["id"] for m in json.load(open(sys.argv[1]))["data"]])' "$TMP/corpo"

# ---------------------------------------------------------------- 4
info "4/6 Chat sem streaming (POST /v1/chat/completions)"
echo "Pergunta: $PERGUNTA"
INICIO=$(date +%s.%N)
CODIGO="$(curl -s -D "$TMP/cab" -o "$TMP/corpo" -w '%{http_code}' "$URL/v1/chat/completions" \
  -H "Authorization: Bearer $CHAVE" -H "Content-Type: application/json" -d "$(json 0)")"
FIM=$(date +%s.%N)
[ "$CODIGO" = "429" ] && erro "quota excedida (429). Retry-After: $(cabecalho retry-after)s"
[ "$CODIGO" = "200" ] || erro "HTTP $CODIGO: $(cat "$TMP/corpo")"
RID="$(cabecalho x-request-id)"
INICIO="$INICIO" FIM="$FIM" python3 -c '
import json, os, sys
r = json.load(open(sys.argv[1])); u = r.get("usage") or {}
dur = float(os.environ["FIM"]) - float(os.environ["INICIO"])
print("\nResposta:\n" + r["choices"][0]["message"]["content"].strip())
ct = u.get("completion_tokens") or 0
print("\nTokens: entrada=%s saída=%s total=%s | tempo: %.2fs | %.1f tokens/s"
      % (u.get("prompt_tokens"), ct, u.get("total_tokens"), dur, ct / dur if dur > 0 else 0))' "$TMP/corpo"
echo "x-request-id: ${RID:-—} | quota: restam $(cabecalho x-ratelimit-remaining) de $(cabecalho x-ratelimit-limit) req/min"

# ---------------------------------------------------------------- 5
info "5/6 Chat com streaming SSE e include_usage (texto aparece à medida que é gerado)"
INICIO=$(date +%s.%N)
curl -sN "$URL/v1/chat/completions" -H "Authorization: Bearer $CHAVE" \
  -H "Content-Type: application/json" -d "$(json 1)" \
| INICIO="$INICIO" python3 -u -c '
import json, os, sys, time
ini = float(os.environ["INICIO"]); ttft = None; pedacos = 0; uso = None
print("Resposta:")
for linha in iter(sys.stdin.readline, ""):
    linha = linha.strip()
    if not linha.startswith("data:"):
        continue
    dado = linha[5:].strip()
    if dado == "[DONE]":
        break
    ev = json.loads(dado)
    if "error" in ev:
        sys.exit("\nERRO no streaming: %s" % ev["error"])
    if ev.get("usage"):
        uso = ev["usage"]
    for c in ev.get("choices") or []:
        txt = (c.get("delta") or {}).get("content") or ""
        if txt:
            if ttft is None:
                ttft = time.time() - ini
            pedacos += 1
            print(txt, end="", flush=True)
total = time.time() - ini
print("\n\nPedaços: %d | TTFT: %s | tempo total: %.2fs"
      % (pedacos, "%.2fs" % ttft if ttft is not None else "—", total))
if uso:
    ct = uso.get("completion_tokens") or 0
    print("Tokens (último bloco, include_usage): entrada=%s saída=%s | %.1f tokens/s"
          % (uso.get("prompt_tokens"), ct, ct / total if total > 0 else 0))
else:
    print("AVISO: o último bloco não trouxe usage")
if pedacos == 0:
    sys.exit("ERRO: nenhum texto recebido no streaming")'

# ---------------------------------------------------------------- 6
info "6/6 Embeddings (POST /v1/embeddings)"
CODIGO="$(curl -s -o "$TMP/corpo" -w '%{http_code}' "$URL/v1/embeddings" \
  -H "Authorization: Bearer $CHAVE" -H "Content-Type: application/json" \
  -d "{\"model\":\"$EMBED\",\"input\":[\"query: limite de faltas para aprovação\"]}")"
[ "$CODIGO" = "200" ] || erro "HTTP $CODIGO: $(cat "$TMP/corpo")"
python3 -c '
import json, sys
r = json.load(open(sys.argv[1])); v = r["data"][0]["embedding"]
print("  %d dimensões | primeiros valores: %s" % (len(v), [round(x, 4) for x in v[:4]]))' "$TMP/corpo"

# ---------------------------------------------------------------- auditoria
if [ -n "${RID:-}" ] && command -v docker >/dev/null && [ -f "$PASTA/docker-compose.yml" ]; then
  info "Auditoria do chat do passo 4 (linha JSON do gateway, sem conteúdo)"
  sleep 1
  LINHA="$(cd "$PASTA" && docker compose logs --no-log-prefix gateway 2>/dev/null | grep -F "\"rid\": \"$RID\"" | tail -1 || true)"
  if [ -n "$LINHA" ]; then echo "$LINHA" | formatar; else aviso "linha de auditoria não encontrada (rid $RID)"; fi
fi

echo; echo -e "\033[1;32mTeste pelo gateway concluído com sucesso.\033[0m"
echo "Consumo por cliente no Prometheus: sum by (client)(gw_tokens_total)"
