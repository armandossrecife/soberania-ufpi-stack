#!/usr/bin/env bash
# Testa o chatbot da Resolução 177/2012 rodando no host (fora do Docker),
# sempre pelo gateway, com métricas (porta 9105) e traces OTel para o Tempo.
#
# Uso: ./testar-chatbot-177.sh                    # prepara, indexa se preciso e faz 3 perguntas de teste
#      ./testar-chatbot-177.sh "pergunta 1" "pergunta 2"   # perguntas suas
#      ./testar-chatbot-177.sh --interativo       # prepara e abre o chat no terminal
#      ./testar-chatbot-177.sh --reindexar        # apaga e refaz o índice antes do teste
# Log da execução: logs/chatbot-AAAAMMDD-HHMMSS.log
set -uo pipefail
export LC_ALL=C.UTF-8

PASTA="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHAT="$PASTA/chatbot"
ENV_FILE="$PASTA/.env"
DADOS="$CHAT/dados/resolucao_177_2012.txt"
VENV="$CHAT/.venv"
PROMPT="Pergunta (ENTER sai)> "
mkdir -p "$PASTA/logs"
LOG="$PASTA/logs/chatbot-$(date +%Y%m%d-%H%M%S).log"

INTERATIVO=0; REINDEXAR=0; PERGUNTAS=(); PADRAO=0
for a in "$@"; do
  case "$a" in
    --interativo) INTERATIVO=1 ;;
    --reindexar)  REINDEXAR=1 ;;
    -h|--help)    sed -n '2,9p' "$0"; exit 0 ;;
    *)            PERGUNTAS+=("$a") ;;
  esac
done
[ ${#PERGUNTAS[@]} -eq 0 ] && PADRAO=1 && PERGUNTAS=(
  "Qual é a frequência mínima exigida para aprovação em uma disciplina?"
  "Como funciona o trancamento de matrícula?"
  "Qual é a capital da França?"            # fora do escopo: deve responder que não encontrou base
)

N_OK=0; N_AV=0; N_FA=0
info()  { echo -e "\n\033[1;34m==> $*\033[0m"; echo "==> $*" >> "$LOG"; }
ok()    { echo -e "  \033[1;32mOK\033[0m     $*";  echo "  OK     $*" >> "$LOG"; N_OK=$((N_OK+1)); }
aviso() { echo -e "  \033[1;33mAVISO\033[0m  $*"; echo "  AVISO  $*" >> "$LOG"; N_AV=$((N_AV+1)); }
falha() { echo -e "  \033[1;31mFALHA\033[0m  $*"; echo "  FALHA  $*" >> "$LOG"; N_FA=$((N_FA+1)); }
det()   { echo "         $*"; echo "         $*" >> "$LOG"; }
parar() { falha "$*"; resumo; exit 1; }
resumo() {
  echo -e "\n\033[1m==== Resumo ====\033[0m"
  echo "  OK: $N_OK   Avisos: $N_AV   Falhas: $N_FA"
  echo "  Log: ${LOG#$PASTA/}"
  echo "==== Resumo: OK $N_OK | Avisos $N_AV | Falhas $N_FA ====" >> "$LOG"
}
porta_aberta() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
ler_env() { grep -E "^$1=" "$ENV_FILE" | tail -1 | cut -d= -f2- | tr -d '"'"'"; }

echo "Teste do chatbot da Resolução 177/2012 — $(date '+%d/%m/%Y %H:%M:%S')" | tee "$LOG"

# ---------------------------------------------------------------- 1
info "1/6 Pré-requisitos"
[ -f "$ENV_FILE" ] || parar ".env não encontrado; rode ./preparar-stack.sh"
for f in chatbot_177.py indexar_177.py requirements.txt; do
  [ -f "$CHAT/$f" ] || parar "chatbot/$f não encontrado"
done
command -v python3 >/dev/null || parar "python3 não instalado"
python3 -c 'import venv, ensurepip' 2>/dev/null || parar "falta o venv: sudo apt install -y python3-venv"
if [ ! -s "$DADOS" ]; then
  for alt in "$PASTA/resolucao_177_2012.txt" "$HOME/Downloads/resolucao_177_2012.txt"; do
    [ -s "$alt" ] && { cp "$alt" "$DADOS"; det "texto copiado de $alt"; break; }
  done
fi
[ -s "$DADOS" ] || parar "coloque o texto da resolução em chatbot/dados/resolucao_177_2012.txt"
ok "arquivos e texto da resolução ($(grep -c '^Art\.' "$DADOS") artigos em ${DADOS#$PASTA/})"

GATEWAY_KEY="$(ler_env GATEWAY_KEY)"; PG_PASS="$(ler_env PG_PASS)"
PG_USER="$(ler_env PG_USER)"; PG_USER="${PG_USER:-rag}"
PG_DB="$(ler_env PG_DB)";     PG_DB="${PG_DB:-soberania}"
EMBED_MODEL="$(ler_env EMBED_MODEL)"; EMBED_MODEL="${EMBED_MODEL:-intfloat/multilingual-e5-base}"
[ -n "$GATEWAY_KEY" ] && [ -n "$PG_PASS" ] || parar "GATEWAY_KEY ou PG_PASS vazias no .env"
# senha codificada para URL (caracteres especiais não quebram o DSN)
PG_DSN="postgresql://$PG_USER:$(python3 -c 'import sys,urllib.parse as u; print(u.quote(sys.argv[1], safe=""))' "$PG_PASS")@127.0.0.1:5432/$PG_DB"
export GATEWAY_KEY PG_DSN EMBED_MODEL GATEWAY_URL="http://localhost:8080/v1"
export OTEL_SERVICE_NAME=chatbot-177 OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4317 \
       OTEL_EXPORTER_OTLP_INSECURE=true OTEL_TRACES_EXPORTER=otlp \
       OTEL_METRICS_EXPORTER=none OTEL_LOGS_EXPORTER=none PYTHONUNBUFFERED=1

# ---------------------------------------------------------------- 2
info "2/6 Serviços da stack acessíveis a partir do host"
SAUDE="$(curl -s --max-time 5 localhost:8080/healthz || true)"
if echo "$SAUDE" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d["llm"] and d["embed"] and d["clientes"] else 1)' 2>/dev/null; then
  ok "gateway em localhost:8080 com llm e embed saudáveis"
else
  parar "gateway indisponível ou com serviços fora (${SAUDE:-sem resposta}). Rode ./subir-por-etapas.sh status"
fi
porta_aberta 5432 && ok "PostgreSQL em 127.0.0.1:5432" || parar "PostgreSQL fora em 127.0.0.1:5432 (docker compose ps db)"
if porta_aberta 4317; then ok "Tempo recebendo OTLP em localhost:4317"
else aviso "porta 4317 fechada: o chatbot roda, mas sem traces"; export OTEL_TRACES_EXPORTER=none; fi
if porta_aberta 9105; then
  parar "porta 9105 já em uso (outro chatbot_177.py aberto?). Feche-o antes do teste."
fi

# ---------------------------------------------------------------- 3
info "3/6 Ambiente Python do chatbot (chatbot/.venv)"
[ -x "$VENV/bin/python" ] || { det "criando a .venv (só na primeira vez)…"; python3 -m venv "$VENV" >> "$LOG" 2>&1 || parar "falha ao criar a .venv"; }
MARCA="$VENV/.requirements.sha"
SHA="$(sha256sum "$CHAT/requirements.txt" | cut -d' ' -f1)"
if [ "$(cat "$MARCA" 2>/dev/null)" != "$SHA" ]; then
  det "instalando dependências (pode levar 1–2 min)…"
  "$VENV/bin/pip" install -q --upgrade pip >> "$LOG" 2>&1
  "$VENV/bin/pip" install -q -r "$CHAT/requirements.txt" >> "$LOG" 2>&1 || parar "pip install falhou (veja o log)"
  echo "$SHA" > "$MARCA"
fi
"$VENV/bin/python" -c 'import openai, psycopg, pgvector, numpy, prometheus_client, opentelemetry' 2>>"$LOG" \
  && ok "dependências instaladas ($("$VENV/bin/python" -c 'import openai; print("openai", openai.__version__)'))" \
  || parar "dependências incompletas; apague chatbot/.venv e rode de novo"

# ---------------------------------------------------------------- 4
info "4/6 Índice da resolução no pgvector (tabela res177)"
cd "$CHAT"
contar() { "$VENV/bin/python" -c 'import os,psycopg; c=psycopg.connect(os.environ["PG_DSN"]); print(c.execute("SELECT count(*) FROM res177").fetchone()[0])' 2>>"$LOG"; }
ANTES="$(contar || echo 0)"
if [ "$REINDEXAR" = 1 ] || [ "${ANTES:-0}" = 0 ]; then
  det "indexando ${DADOS#$PASTA/} pelo gateway (embeddings em lotes)…"
  ARGS=("$DADOS"); [ "$REINDEXAR" = 1 ] && ARGS+=(--reindexar)
  "$VENV/bin/python" indexar_177.py "${ARGS[@]}" 2>&1 | tee -a "$LOG" | sed 's/^/         /' \
    || parar "indexação falhou (veja o log)"
fi
DEPOIS="$(contar || echo 0)"
[ "${DEPOIS:-0}" -gt 0 ] && ok "$DEPOIS trechos indexados" || parar "tabela res177 vazia após a indexação"

if [ "$INTERATIVO" = 1 ]; then
  info "Chat interativo (ENTER vazio ou Ctrl+D encerra; métricas em localhost:9105)"
  exec "$VENV/bin/opentelemetry-instrument" "$VENV/bin/python" chatbot_177.py
fi

# ---------------------------------------------------------------- 5
info "5/6 Perguntas de teste ao chatbot (${#PERGUNTAS[@]})"
INICIO_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; INICIO_EPOCH="$(date +%s)"
TMP="$(mktemp -d)"; FIFO="$TMP/entrada"; SAIDA="$TMP/saida"; mkfifo "$FIFO"
"$VENV/bin/opentelemetry-instrument" "$VENV/bin/python" chatbot_177.py < "$FIFO" > "$SAIDA" 2>&1 &
PID=$!
exec 3>"$FIFO"                       # mantém a entrada aberta até o fim das checagens
encerrar() { exec 3>&- 2>/dev/null; kill "$PID" 2>/dev/null; rm -rf "$TMP"; }
trap encerrar EXIT
prompts() { grep -o "$PROMPT" "$SAIDA" 2>/dev/null | wc -l; }
trecho()  { python3 -c 'import sys; print(open(sys.argv[1], encoding="utf-8", errors="replace").read().split(sys.argv[2])[int(sys.argv[3])].strip())' "$SAIDA" "$PROMPT" "$1"; }

for i in "${!PERGUNTAS[@]}"; do
  Q="${PERGUNTAS[$i]}"; n=$((i + 1))
  echo -e "\n  \033[1mPergunta $n:\033[0m $Q"; echo "  Pergunta $n: $Q" >> "$LOG"
  T0=$(date +%s.%N)
  printf '%s\n' "$Q" >&3
  # o chatbot imprime o próximo prompt quando termina de responder
  for _ in $(seq 1 360); do
    [ "$(prompts)" -ge $((n + 1)) ] && break
    kill -0 "$PID" 2>/dev/null || break
    sleep 0.5
  done
  DT=$(awk -v a="$T0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}')
  if [ "$(prompts)" -lt $((n + 1)) ]; then
    cat "$SAIDA" >> "$LOG"; tail -15 "$SAIDA" | sed 's/^/         /'
    parar "o chatbot não respondeu (encerrou ou passou de 180 s)"
  fi
  R="$(trecho "$n")"
  echo "$R" | fold -s -w 100 | sed 's/^/    │ /'; echo "$R" >> "$LOG"
  if grep -q "Não encontrei" <<<"$R"; then
    if [ "$PADRAO" = 1 ] && [ "$n" -eq 3 ]; then ok "fora do escopo: recusou por falta de base (${DT}s)"
    else aviso "sem evidência na resolução (${DT}s); talvez o limiar de similaridade esteja alto"; fi
  elif grep -qE '\[Art\. ?[0-9]+' <<<"$R"; then
    CIT="$(grep -oE '\[Art\. ?[0-9]+[^]]*\]' <<<"$R" | sort -u | head -4 | tr '\n' ' ')"
    if [ "$PADRAO" = 1 ] && [ "$n" -eq 3 ]; then aviso "pergunta fora do escopo foi respondida (${DT}s); calibre o limiar em buscar()"
    else ok "respondeu citando $CIT(${DT}s)"; fi
  else
    if [ "$PADRAO" = 1 ] && [ "$n" -eq 3 ]; then aviso "pergunta fora do escopo respondida sem citação (${DT}s)"
    else aviso "respondeu sem citar artigos no formato [Art. N] (${DT}s)"; fi
  fi
done

# ---------------------------------------------------------------- 6
info "6/6 Observabilidade: métricas, Prometheus, auditoria e traces"
MET="$(curl -s --max-time 3 localhost:9105/metrics || true)"
PERG="$(awk '$1=="rag_perguntas_total"{print int($2)}' <<<"$MET")"
SEMEV="$(awk '$1=="rag_sem_evidencia_total"{print int($2)}' <<<"$MET")"
[ "${PERG:-0}" -eq "${#PERGUNTAS[@]}" ] \
  && ok "métricas do chatbot em localhost:9105: ${PERG} perguntas, ${SEMEV:-0} sem evidência" \
  || falha "rag_perguntas_total=${PERG:-—}, esperado ${#PERGUNTAS[@]}"

det "aguardando o Prometheus coletar o alvo 'chatbot' (até 35 s)…"
UP=""
for _ in $(seq 1 7); do
  UP="$(curl -s --max-time 3 localhost:9090/api/v1/query --data-urlencode 'query=up{job="chatbot"}' \
        | python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "")' 2>/dev/null)"
  [ "$UP" = "1" ] && break; sleep 5
done
if [ "$UP" = "1" ]; then ok "Prometheus coleta o chatbot (up{job=\"chatbot\"} = 1)"
else aviso "Prometheus não alcança host.docker.internal:9105; se usar ufw: sudo ufw allow from 172.16.0.0/12 to any port 9105"; fi

if command -v docker >/dev/null; then
  AUD="$(cd "$PASTA" && docker compose logs --no-log-prefix --since "$INICIO_ISO" gateway 2>/dev/null \
         | grep -F '"client": "chatbot-177"' || true)"
  if [ -n "$AUD" ]; then
    RES="$(python3 -c '
import json, sys, collections
c = collections.Counter(); tok = 0
for l in sys.stdin:
    try: d = json.loads(l[l.index("{"):])
    except Exception: continue
    c[(d.get("route"), d.get("status"))] += 1; tok += d.get("total_tokens") or 0
print(", ".join(f"{r} {s}: {n}" for (r, s), n in sorted(c.items(), key=str)), "| tokens:", tok)' <<<"$AUD")"
    ok "gateway auditou as chamadas do chatbot-177"; det "$RES"
  else
    aviso "nenhuma linha de auditoria do chatbot-177 desde $INICIO_ISO"
  fi
fi

# encerra o chatbot com ENTER vazio: na saída normal o OTel envia os spans pendentes
printf '\n' >&3; exec 3>&-
for _ in $(seq 1 20); do kill -0 "$PID" 2>/dev/null || break; sleep 0.5; done
kill "$PID" 2>/dev/null
cat "$SAIDA" >> "$LOG"

if [ "$OTEL_TRACES_EXPORTER" = otlp ]; then
  det "aguardando o Tempo indexar os traces (8 s)…"; sleep 8
  BUSCA="$(curl -s --max-time 5 -G localhost:3200/api/search \
          --data-urlencode 'q={resource.service.name="chatbot-177"}' \
          --data-urlencode "start=$INICIO_EPOCH" --data-urlencode "end=$(( $(date +%s) + 5 ))" \
          --data-urlencode "limit=50" || true)"
  read -r NTR TID <<<"$(python3 -c '
import json, sys
t = json.load(sys.stdin).get("traces") or []
v = [x for x in t if x.get("rootTraceName") == "chat.turn"] or t
print(len(t), v[0]["traceID"] if v else "-")' <<<"$BUSCA" 2>/dev/null || echo "0 -")"
  if [ "${NTR:-0}" -gt 0 ]; then
    ok "Tempo recebeu ${NTR} traces do chatbot-177"
    SERV="$(curl -s --max-time 5 "localhost:3200/api/traces/$TID" | python3 -c '
import json, sys
d = json.load(sys.stdin); s = set()
for b in d.get("batches") or d.get("resourceSpans") or []:
    for a in b.get("resource", {}).get("attributes", []):
        if a["key"] == "service.name": s.add(a["value"].get("stringValue"))
print(" + ".join(sorted(s)))' 2>/dev/null)"
    det "trace $TID: ${SERV:-?}"
    grep -q gateway <<<"$SERV" && ok "trace ponta a ponta: chatbot → gateway no mesmo trace" \
      || aviso "trace do chatbot não inclui os spans do gateway (propagação via httpx inativa)"
  else
    aviso "nenhum trace do chatbot-177 no Tempo (confira a porta 4317 e o log)"
  fi
fi

resumo
echo "  Painel: http://localhost:3000/d/soberania-llm   |   chat: ./testar-chatbot-177.sh --interativo"
[ "$N_FA" -eq 0 ]
