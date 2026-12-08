#!/usr/bin/env bash
# Sobe a stack SoberanIA UFPI um serviço por vez, testando cada um antes do próximo.
# Gera um log de checagem em logs/checagem-AAAAMMDD-HHMMSS.log
#
# Uso: ./subir-por-etapas.sh            todas as etapas (0 a 9), para na 1ª falha
#      ./subir-por-etapas.sh 4          só a etapa 4 (ex.: refazer o vLLM)
#      ./subir-por-etapas.sh 3 6        etapas 3 até 6
#      ./subir-por-etapas.sh status     estado e saúde de todos os serviços
#
# Etapas: 0 pré-requisitos | 1 redis | 2 db | 3 embed | 4 llm | 5 tempo
#         6 gateway | 7 prometheus | 8 grafana | 9 teste ponta a ponta
#         10 controles do gateway (quem chamou, quanto consumiu, com que resultado) + SDK OpenAI
#         11 (opcional) LiteLLM + Ollama: roteamento e fallback — só roda se pedida: ./subir-por-etapas.sh 11
set -uo pipefail
export LC_ALL=C.UTF-8
cd "$(dirname "${BASH_SOURCE[0]}")"

mkdir -p logs
LOG="logs/checagem-$(date +%Y%m%d-%H%M%S).log"
PASSOU=0; FALHOU=0; AVISOS=0
AZ=$'\033[1;34m'; VD=$'\033[1;32m'; AM=$'\033[1;33m'; VM=$'\033[1;31m'; N=$'\033[0m'

registrar() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }
titulo()  { echo -e "\n${AZ}==== $* ====${N}"; registrar "==== $* ===="; }
ok()      { PASSOU=$((PASSOU+1)); echo "  ${VD}OK${N}     $*"; registrar "OK     $*"; }
aviso()   { AVISOS=$((AVISOS+1)); echo "  ${AM}AVISO${N}  $*"; registrar "AVISO  $*"; }
falha()   { FALHOU=$((FALHOU+1)); echo "  ${VM}FALHA${N}  $*"; registrar "FALHA  $*"; }
detalhe() { echo "         $*"; registrar "       $*"; }

envv() { grep -E "^$1=" .env 2>/dev/null | tail -1 | cut -d= -f2-; }
DC() { docker compose "$@"; }

# Executa um teste; em falha, registra as últimas linhas da saída
checar() {
  local desc="$1"; shift; local saida
  if saida="$("$@" 2>&1)"; then ok "$desc"; [ -n "$saida" ] && detalhe "$(echo "$saida" | tail -1 | cut -c1-150)"; return 0
  else falha "$desc"; echo "$saida" | tail -5 | while read -r l; do detalhe "$l"; done; return 1; fi
}

# Espera o healthcheck do contêiner ficar "healthy" (ou "running" se não houver healthcheck)
esperar() {
  local svc="$1" limite="$2" t=0 id st
  echo -n "  aguardando $svc ficar saudável (até ${limite}s) "
  while [ "$t" -lt "$limite" ]; do
    id="$(DC ps -q "$svc" 2>/dev/null)"
    st="$( [ -n "$id" ] && docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2>/dev/null)"
    if [ -n "$id" ] && [ "$(docker inspect -f '{{.RestartCount}}' "$id" 2>/dev/null || echo 0)" -ge 3 ]; then
      echo; falha "$svc está reiniciando em loop ($(docker inspect -f '{{.RestartCount}}' "$id") reinícios): erro na inicialização"; break
    fi
    case "$st" in
      healthy) echo; ok "$svc saudável em ${t}s"; return 0 ;;
      running) if [ "$(docker inspect -f '{{.State.Health}}' "$id")" = "<nil>" ]; then echo; ok "$svc rodando em ${t}s (sem healthcheck)"; return 0; fi ;;
      exited|dead) echo; falha "$svc parou (estado: $st)"; break ;;
    esac
    echo -n "."; sleep 5; t=$((t+5))
  done
  [ "$t" -ge "$limite" ] && { echo; falha "$svc não ficou saudável em ${limite}s (estado: ${st:-inexistente})"; }
  detalhe "últimas linhas do log de $svc:"
  DC logs --tail 25 "$svc" 2>&1 | while read -r l; do detalhe "$l"; done
  return 1
}

subir() { registrar "docker compose up -d $*"; DC up -d "$@" >> "$LOG" 2>&1 || { falha "docker compose up -d $*"; return 1; }; }
http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time "${2:-10}" "$1" "${@:3}"; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); $1"; }

# ----------------------------------------------------------------- etapas
etapa0() {
  titulo "Etapa 0 — Pré-requisitos"
  [ -f .env ] || { falha ".env ausente: rode ./preparar-stack.sh"; return 1; }
  ok ".env encontrado"
  grep -qE '=gerar$' .env && { falha "há segredos 'gerar' no .env: rode ./preparar-stack.sh"; return 1; }
  [ -s observability/secrets/vllm_api_key ] || { falha "segredo do Prometheus ausente: rode ./preparar-stack.sh"; return 1; }
  [ -s secrets/gateway_keys.json ] || { falha "chaves dos clientes ausentes (secrets/gateway_keys.json): rode ./preparar-stack.sh"; return 1; }
  ok "chaves dos clientes do gateway: $(python3 -c "import json; print(', '.join(c['id'] for c in json.load(open('secrets/gateway_keys.json'))['clientes'] if c.get('ativo',True)))")"
  checar "Docker Compose disponível" docker compose version || return 1
  checar "docker-compose.yml válido" docker compose config -q || return 1
  checar "GPU visível dentro de contêineres" docker run --rm --gpus all ubuntu nvidia-smi -L || return 1

  local vram ram disco
  vram="$(nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits | head -1 | tr -d ' ')"
  [ "${vram:-0}" -ge 6500 ] && ok "VRAM livre: ${vram} MiB" || aviso "VRAM livre: ${vram} MiB (< 6,5 GB): feche programas que usam a GPU ou reduza GPU_UTIL"
  ram="$(free -m | awk '/^Mem:/{print $7}')"
  [ "${ram:-0}" -ge 16000 ] && ok "RAM disponível: ${ram} MiB" || aviso "RAM disponível: ${ram} MiB; a stack reserva até ~19 GB (limites somados)"
  disco="$(df -BG --output=avail /var/lib/docker 2>/dev/null | tail -1 | tr -dc 0-9)"
  [ "${disco:-0}" -ge 25 ] && ok "Disco livre para o Docker: ${disco} GB" || aviso "Disco livre para o Docker: ${disco:-?} GB (< 25 GB): imagens + modelos ocupam ~15-20 GB"

  if docker ps --format '{{.Names}}' | grep -qx vllm-qwen; then
    falha "o contêiner antigo 'vllm-qwen' (projeto vllm-qwen-local) está rodando na porta 8000"
    detalhe "pare-o com: (cd ~/caminho/vllm-qwen-local && docker compose down)"; return 1
  fi
  local p ocupadas=""
  for p in 8000 8081 8080 5432 6379 3200 4317 9090 3000; do
    if ss -ltnH "sport = :$p" 2>/dev/null | grep -q . && ! docker ps --format '{{.Ports}}' | grep -q "127.0.0.1:$p->"; then ocupadas="$ocupadas $p"; fi
  done
  [ -z "$ocupadas" ] && ok "Portas locais livres" || { falha "portas já em uso por outro programa:$ocupadas"; return 1; }
}

etapa1() {
  titulo "Etapa 1 — Redis (quotas)"
  subir redis || return 1; esperar redis 60 || return 1
  local pw; pw="$(envv REDIS_PASS)"
  checar "PING com senha" bash -c "docker compose exec -T redis redis-cli -a '$pw' --no-auth-warning ping | grep -x PONG" || return 1
  checar "PING sem senha é recusado" bash -c "docker compose exec -T redis redis-cli ping 2>&1 | grep -q NOAUTH" || return 1
  checar "INCR + EXPIRE (contador de quota)" bash -c \
    "docker compose exec -T redis redis-cli -a '$pw' --no-auth-warning eval \"redis.call('del','teste:q'); redis.call('incr','teste:q'); redis.call('incr','teste:q'); redis.call('expire','teste:q',5); return redis.call('get','teste:q')\" 0 | grep -x 2" || return 1
  checar "maxmemory = 128 MB" bash -c "docker compose exec -T redis redis-cli -a '$pw' --no-auth-warning config get maxmemory | grep -x 134217728" || return 1
}

etapa2() {
  titulo "Etapa 2 — PostgreSQL + pgvector (índice do RAG)"
  subir db || return 1; esperar db 120 || return 1
  local u d; u="$(envv PG_USER)"; d="$(envv PG_DB)"
  local q="docker compose exec -T db psql -U ${u:-rag} -d ${d:-soberania} -tAc"
  checar "extensão vector instalada" bash -c "$q \"select 'vector ' || extversion from pg_extension where extname='vector'\" | grep vector" || return 1
  checar "tabela res177 criada" bash -c "$q \"select to_regclass('public.res177')\" | grep -x res177" || return 1
  checar "índice HNSW criado" bash -c "$q \"select indexname from pg_indexes where indexname='res177_hnsw'\" | grep -x res177_hnsw" || return 1
  checar "busca vetorial funciona (operador <=>)" bash -c "$q \"select ('[1,0,0]'::vector <=> '[0,1,0]'::vector) = 1\" | grep -x t" || return 1
  local n; n="$($q 'select count(*) from res177' 2>/dev/null | tr -d ' ')"
  detalhe "trechos indexados da Resolução 177: ${n:-0} (indexe depois com chatbot/indexar_177.py)"
}

etapa3() {
  titulo "Etapa 3 — Embeddings no Text Embeddings Inference (CPU)"
  echo "  (1ª vez: baixa a imagem e o modelo; pode levar alguns minutos)"
  subir embed || return 1; esperar embed 900 || return 1
  checar "GET /health = 200" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' localhost:8081/health)\" = 200 ]" || return 1
  checar "POST /v1/embeddings devolve vetor de 768 dimensões" bash -c \
    "curl -s localhost:8081/v1/embeddings -H 'Content-Type: application/json' -d '{\"input\": \"query: frequência mínima nas disciplinas\"}' | python3 -c 'import json,sys; v=json.load(sys.stdin)[\"data\"][0][\"embedding\"]; assert len(v)==768, len(v); print(\"dimensões:\", len(v))'" || return 1
  local t; t="$(curl -s -o /dev/null -w '%{time_total}' localhost:8081/v1/embeddings -H 'Content-Type: application/json' -d '{"input":"passage: teste de latência em CPU"}')"
  detalhe "latência de 1 embedding em CPU: ${t}s"
  checar "embed não usa a GPU" bash -c "! docker inspect -f '{{json .HostConfig.DeviceRequests}}' soberania-embed | grep -q gpu" || return 1
}

etapa4() {
  titulo "Etapa 4 — vLLM na GPU (modelo publicado como ufpi-chat)"
  echo "  (1ª vez: baixa a imagem do vLLM ~10 GB e o modelo)"
  subir llm || return 1; esperar llm 1500 || return 1
  local k nome; k="$(envv VLLM_API_KEY)"; nome="$(envv SERVED_NAME)"
  checar "GET /health = 200" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' localhost:8000/health)\" = 200 ]" || return 1
  checar "API exige chave (sem chave = 401)" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' localhost:8000/v1/models)\" = 401 ]" || return 1
  checar "modelo publicado como '$nome'" bash -c \
    "curl -s localhost:8000/v1/models -H 'Authorization: Bearer $k' | python3 -c 'import json,sys; ids=[m[\"id\"] for m in json.load(sys.stdin)[\"data\"]]; assert \"$nome\" in ids, ids; print(\"modelos:\", ids)'" || return 1
  checar "chat/completions responde" bash -c \
    "curl -s localhost:8000/v1/chat/completions -H 'Authorization: Bearer $k' -H 'Content-Type: application/json' -d '{\"model\":\"$nome\",\"temperature\":0,\"max_tokens\":30,\"messages\":[{\"role\":\"user\",\"content\":\"Responda apenas: ok\"}]}' | python3 -c 'import json,sys; r=json.load(sys.stdin); print(\"resposta:\", r[\"choices\"][0][\"message\"][\"content\"].strip()[:60], \"| tokens:\", r[\"usage\"][\"total_tokens\"])'" || return 1
  checar "/metrics acessível com a chave do Prometheus" bash -c \
    "curl -s localhost:8000/metrics -H \"Authorization: Bearer \$(cat observability/secrets/vllm_api_key)\" | grep -m1 '^vllm:'" || return 1
  local kv; kv="$(DC logs llm 2>&1 | grep -E 'GPU KV cache size' | tail -1 | sed 's/.*GPU KV cache size/GPU KV cache size/')"
  [ -n "$kv" ] && detalhe "$kv"
  detalhe "VRAM em uso: $(nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader)"
}

etapa5() {
  titulo "Etapa 5 — Tempo (traces)"
  subir tempo || return 1
  local t=0
  echo -n "  aguardando /ready "
  until [ "$(curl -s --max-time 3 localhost:3200/ready)" = "ready" ] || [ $t -ge 120 ]; do echo -n "."; sleep 5; t=$((t+5)); done; echo
  checar "GET /ready = ready" bash -c "[ \"\$(curl -s localhost:3200/ready)\" = ready ]" || { DC logs --tail 20 tempo >> "$LOG" 2>&1; return 1; }
  checar "receptor OTLP gRPC escutando (4317)" bash -c "timeout 3 bash -c '</dev/tcp/127.0.0.1/4317'" || return 1
}

etapa6() {
  titulo "Etapa 6 — Gateway compatível com OpenAI"
  echo "  (constrói a imagem soberania-gateway na 1ª vez)"
  registrar "docker compose build gateway"
  DC build gateway >> "$LOG" 2>&1 || { falha "build do gateway (veja $LOG)"; return 1; }
  subir gateway || return 1; esperar gateway 180 || return 1
  local g nome; g="$(envv GATEWAY_KEY)"; nome="$(envv SERVED_NAME)"
  checar "GET /healthz (llm, embed, redis)" bash -c "curl -sf localhost:8080/healthz" || return 1
  checar "sem chave = 401" bash -c "[ \"\$(curl -s -o /dev/null -w '%{http_code}' localhost:8080/v1/models)\" = 401 ]" || return 1
  checar "GET /v1/models via gateway" bash -c \
    "curl -s localhost:8080/v1/models -H 'Authorization: Bearer $g' | grep -q '\"$nome\"' && echo '$nome visível pelo gateway'" || return 1
  checar "chat via gateway (sem streaming)" bash -c \
    "curl -s localhost:8080/v1/chat/completions -H 'Authorization: Bearer $g' -H 'Content-Type: application/json' -d '{\"model\":\"$nome\",\"temperature\":0,\"max_tokens\":20,\"messages\":[{\"role\":\"user\",\"content\":\"Diga olá\"}]}' | python3 -c 'import json,sys; r=json.load(sys.stdin); print(\"tokens:\", r[\"usage\"])'" || return 1
  checar "chat via gateway (streaming SSE com usage)" bash -c \
    "curl -sN localhost:8080/v1/chat/completions -H 'Authorization: Bearer $g' -H 'Content-Type: application/json' -d '{\"model\":\"$nome\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"max_tokens\":20,\"messages\":[{\"role\":\"user\",\"content\":\"Conte até 3\"}]}' | tee /tmp/sse.txt | grep -q '\\[DONE\\]' && grep -q '\"usage\"' /tmp/sse.txt && echo \"\$(grep -c '^data:' /tmp/sse.txt) eventos SSE\"" || return 1
  checar "embeddings via gateway (768 dimensões)" bash -c \
    "curl -s localhost:8080/v1/embeddings -H 'Authorization: Bearer $g' -H 'Content-Type: application/json' -d '{\"model\":\"$(envv EMBED_MODEL)\",\"input\":\"query: trancamento de matrícula\"}' | python3 -c 'import json,sys; print(\"dimensões:\", len(json.load(sys.stdin)[\"data\"][0][\"embedding\"]))' | grep 768" || return 1
  checar "contador de quota gravado no Redis" bash -c \
    "docker compose exec -T redis redis-cli -a '$(envv REDIS_PASS)' --no-auth-warning --scan --pattern 'rl:chatbot-177:*' | grep -m1 rl:" || return 1
  checar "métricas do gateway (/metrics/)" bash -c "curl -s localhost:8080/metrics/ | grep -m1 '^gw_requests_total'" || return 1
  checar "auditoria em JSON no log do gateway" bash -c "docker compose logs gateway 2>&1 | grep -m1 '\"rid\"'" || return 1
}

alvo_up() {
  curl -s 'localhost:9090/api/v1/targets?state=active' | python3 -c "import json,sys; t=[x for x in json.load(sys.stdin)['data']['activeTargets'] if x['labels']['job']=='$1']; sys.exit(0 if t and t[0]['health']=='up' else 1)" && ok "alvo '$1' = up"
}

etapa7() {
  titulo "Etapa 7 — Prometheus (métricas e alertas)"
  subir prometheus || return 1; esperar prometheus 90 || return 1
  echo "  aguardando 2 ciclos de coleta (35 s)…"; sleep 35
  local job
  for job in vllm gateway tempo embed; do
    [ "$job" = embed ] && { alvo_up embed || aviso "alvo 'embed' (métricas do TEI em /metrics) não está up; não impede o uso"; continue; }
    checar "alvo '$job' = up" bash -c \
      "curl -s 'localhost:9090/api/v1/targets?state=active' | python3 -c 'import json,sys; t=[x for x in json.load(sys.stdin)[\"data\"][\"activeTargets\"] if x[\"labels\"][\"job\"]==\"$job\"]; assert t and t[0][\"health\"]==\"up\", [(x[\"health\"], x.get(\"lastError\")) for x in t]; print(t[0][\"scrapeUrl\"])'" || return 1
  done
  checar "regras de alerta carregadas" bash -c \
    "curl -s localhost:9090/api/v1/rules | python3 -c 'import json,sys; g=json.load(sys.stdin)[\"data\"][\"groups\"]; n=sum(len(x[\"rules\"]) for x in g); assert n>0; print(n, \"regras\")'" || return 1
  checar "consulta PromQL ao vLLM" bash -c \
    "curl -s 'localhost:9090/api/v1/query' --data-urlencode 'query=sum(vllm:generation_tokens_total)' | python3 -c 'import json,sys; r=json.load(sys.stdin)[\"data\"][\"result\"]; assert r; print(\"tokens gerados até agora:\", r[0][\"value\"][1])'" || return 1
  detalhe "alvo 'chatbot' só fica up quando o chatbot_177.py estiver rodando no host"
}

etapa8() {
  titulo "Etapa 8 — Grafana (painéis)"
  subir grafana || return 1; esperar grafana 120 || return 1
  local u p; u="$(envv GRAFANA_USER)"; p="$(envv GRAFANA_PASS)"
  checar "GET /api/health (banco ok)" bash -c "curl -s localhost:3000/api/health | grep -q '\"database\": *\"ok\"' && echo ok" || return 1
  checar "fontes de dados Prometheus e Tempo provisionadas" bash -c \
    "curl -s -u '$u:$p' localhost:3000/api/datasources | python3 -c 'import json,sys; n=sorted(d[\"type\"] for d in json.load(sys.stdin)); assert n==[\"prometheus\",\"tempo\"], n; print(n)'" || return 1
  checar "Grafana alcança o Prometheus" bash -c \
    "curl -s -u '$u:$p' localhost:3000/api/datasources/uid/prometheus/health | grep -qi '\"status\": *\"OK\"' && echo ok" || return 1
  checar "painel 'SoberanIA — LLM em produção' carregado" bash -c \
    "curl -s -u '$u:$p' 'localhost:3000/api/search?query=SoberanIA' | grep -q soberania-llm && echo 'http://localhost:3000/d/soberania-llm'" || return 1
}

etapa9() {
  titulo "Etapa 9 — Teste ponta a ponta (gateway → vLLM → métricas → traces)"
  local g nome; g="$(envv GATEWAY_KEY)"; nome="$(envv SERVED_NAME)"
  local i; for i in 1 2 3; do
    curl -s -o /dev/null localhost:8080/v1/chat/completions -H "Authorization: Bearer $g" -H 'Content-Type: application/json' \
      -d "{\"model\":\"$nome\",\"max_tokens\":40,\"messages\":[{\"role\":\"user\",\"content\":\"Teste $i: o que é um servidor de inferência?\"}]}"
  done
  ok "3 requisições enviadas pelo gateway"
  echo "  aguardando coleta de métricas e envio de traces (25 s)…"; sleep 25
  checar "Prometheus vê as requisições do gateway" bash -c \
    "curl -s localhost:9090/api/v1/query --data-urlencode 'query=sum(gw_requests_total{route=\"chat\",status=\"200\"})' | python3 -c 'import json,sys; r=json.load(sys.stdin)[\"data\"][\"result\"]; v=float(r[0][\"value\"][1]); assert v>=3, v; print(int(v), \"chats com status 200\")'" || return 1
  checar "Tempo recebeu traces do gateway" bash -c \
    "curl -s 'localhost:3200/api/search?tags=service.name%3Dgateway&limit=5' | python3 -c 'import json,sys; t=json.load(sys.stdin).get(\"traces\",[]); assert t, \"nenhum trace\"; print(len(t), \"traces; exemplo:\", t[0][\"traceID\"])'" || return 1
  checar "nenhum alerta crítico disparado" bash -c \
    "curl -s localhost:9090/api/v1/alerts | python3 -c 'import json,sys; a=[x[\"labels\"][\"alertname\"] for x in json.load(sys.stdin)[\"data\"][\"alerts\"] if x[\"state\"]==\"firing\" and x[\"labels\"].get(\"severity\")==\"critical\"]; assert not a, a; print(\"sem alertas críticos\")'" || return 1
}

etapa10() {
  titulo "Etapa 10 — Gateway: quem chamou, quanto consumiu e com que resultado"
  local g q nome; g="$(envv GATEWAY_KEY)"; q="$(envv TESTE_QUOTA_KEY)"; nome="$(envv SERVED_NAME)"
  [ -n "$q" ] || { falha "TESTE_QUOTA_KEY ausente no .env: rode ./preparar-stack.sh"; return 1; }
  checar "gateway saudável e com clientes carregados" bash -c "curl -sf localhost:8080/healthz | grep -q '\"clientes\":true' && curl -s localhost:8080/healthz" || return 1

  echo "  executando o teste com o SDK oficial da OpenAI (contêiner Python temporário)…"
  local saida; saida="$(docker run --rm --network host -e U=http://127.0.0.1:8080/v1 -e K="$g" -e KQ="$q" -e M="$nome" \
      -v "$PWD/testes:/t:ro" python:3.11-slim sh -c 'pip install -q --disable-pip-version-check openai >/dev/null 2>&1 && python /t/teste_sdk_gateway.py' 2>&1)"
  local st=$?
  while IFS= read -r l; do
    case "$l" in
      "OK    "*) ok "${l#OK    }" ;;
      "FALHA "*) falha "${l#FALHA }" ;;
      MARCA*|RID*) ;;
      *) [ -n "$l" ] && detalhe "$l" ;;
    esac
  done < <(printf '%s\n' "$saida")
  local marca rid; marca="$(echo "$saida" | awk '/^MARCA /{print $2}')"; rid="$(echo "$saida" | awk '/^RID /{print $2}')"
  sleep 2

  # Auditoria: uma linha JSON por requisição, sem conteúdo
  checar "auditoria registra a requisição (rid, cliente, rota, status, latência, tokens)" bash -c \
    "docker compose logs gateway 2>&1 | grep -F '\"rid\": \"$rid\"' | sed 's/^[^{]*//' | python3 -c 'import json,sys; r=json.loads(sys.stdin.readline()); f=[\"rid\",\"client\",\"route\",\"model\",\"status\",\"ms\",\"prompt_tokens\",\"completion_tokens\",\"trace_id\"]; assert all(k in r for k in f); assert r[\"client\"]==\"chatbot-177\" and r[\"status\"]==200 and r[\"completion_tokens\"]; print({k:r[k] for k in f})'" || return 1
  checar "auditoria NÃO guarda o conteúdo das mensagens" bash -c "! docker compose logs gateway 2>&1 | grep -qF '$marca' && echo 'marca $marca ausente dos logs'" || return 1
  checar "recusas também são auditadas (401 e 429)" bash -c \
    "docker compose logs gateway 2>&1 | grep -q '\"status\": 401' && docker compose logs gateway 2>&1 | grep -q '\"client\": \"teste-quota\".*\"status\": 429' && echo '401 e 429 presentes'" || return 1
  checar "streaming auditado com TTFT medido no gateway" bash -c \
    "docker compose logs gateway 2>&1 | grep '\"stream\": true' | grep -v '\"ttft_ms\": null' | tail -1 | sed 's/^[^{]*//' | python3 -c 'import json,sys; r=json.loads(sys.stdin.readline()); print(\"ttft_ms =\", r[\"ttft_ms\"], \"| ms =\", r[\"ms\"])'" || return 1

  # Trace da requisição auditada no Tempo
  local tid; tid="$(docker compose logs gateway 2>&1 | grep -F "\"rid\": \"$rid\"" | sed 's/^[^{]*//' | python3 -c 'import json,sys; print(json.loads(sys.stdin.readline()).get("trace_id") or "")' 2>/dev/null)"
  echo "  aguardando o envio do trace ao Tempo (10 s)…"; sleep 10
  checar "trace_id da auditoria encontrado no Tempo" bash -c "[ -n '$tid' ] && [ \"\$(curl -s -o /dev/null -w '%{http_code}' localhost:3200/api/traces/$tid)\" = 200 ] && echo 'trace $tid'" || return 1

  # Métricas por cliente (direto do gateway e via Prometheus)
  checar "tokens por cliente exportados (gw_tokens_total)" bash -c \
    "curl -s localhost:8080/metrics/ | grep -E '^gw_tokens_total\\{client=\"chatbot-177\",kind=\"completion_tokens\"' | head -1" || return 1
  checar "recusas por quota exportadas (gw_quota_rejections_total)" bash -c \
    "curl -s localhost:8080/metrics/ | grep -E '^gw_quota_rejections_total\\{client=\"teste-quota\"\\}'" || return 1
  echo "  aguardando coleta do Prometheus (20 s)…"; sleep 20
  checar "Prometheus responde 'quanto cada cliente consumiu'" bash -c \
    "curl -s localhost:9090/api/v1/query --data-urlencode 'query=sum by (client) (gw_tokens_total)' | python3 -c 'import json,sys; r=json.load(sys.stdin)[\"data\"][\"result\"]; assert r; print({x[\"metric\"][\"client\"]: int(float(x[\"value\"][1])) for x in r})'" || return 1
  checar "Prometheus responde 'com que resultado' (status por cliente)" bash -c \
    "curl -s localhost:9090/api/v1/query --data-urlencode 'query=sum by (client, status) (gw_requests_total)' | python3 -c 'import json,sys; r=json.load(sys.stdin)[\"data\"][\"result\"]; assert r; print(sorted((x[\"metric\"][\"client\"], x[\"metric\"][\"status\"], int(float(x[\"value\"][1]))) for x in r))'" || return 1
  [ $st -eq 0 ]
}

etapa11() {
  titulo "Etapa 11 — (opcional) LiteLLM + Ollama: roteamento e fallback"
  echo "  (1ª vez: baixa as imagens e o modelo reserva qwen2.5:1.5b-instruct para a CPU, ~1 GB)"
  local mk; mk="$(envv LITELLM_MASTER_KEY)"
  [ -n "$mk" ] || { falha "LITELLM_MASTER_KEY ausente: rode ./preparar-stack.sh"; return 1; }
  registrar "docker compose --profile fallback up -d ollama litellm"
  DC --profile fallback up -d ollama litellm >> "$LOG" 2>&1 || { falha "subir ollama/litellm"; return 1; }
  esperar ollama 1200 || return 1
  esperar litellm 240 || return 1
  checar "ollama não usa a GPU" bash -c "! docker inspect -f '{{json .HostConfig.DeviceRequests}}' soberania-ollama | grep -q gpu" || return 1
  checar "LiteLLM lista ufpi-chat e ufpi-chat-cpu" bash -c \
    "curl -s localhost:4000/v1/models -H 'Authorization: Bearer $mk' | python3 -c 'import json,sys; ids=[m[\"id\"] for m in json.load(sys.stdin)[\"data\"]]; assert {\"ufpi-chat\",\"ufpi-chat-cpu\"} <= set(ids), ids; print(ids)'" || return 1
  checar "LiteLLM → vLLM (ufpi-chat)" bash -c \
    "curl -s localhost:4000/v1/chat/completions -H 'Authorization: Bearer $mk' -H 'Content-Type: application/json' -d '{\"model\":\"ufpi-chat\",\"max_tokens\":15,\"messages\":[{\"role\":\"user\",\"content\":\"Diga olá\"}]}' | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r[\"choices\"][0][\"message\"][\"content\"][:50], \"| usage:\", r[\"usage\"][\"total_tokens\"])'" || return 1
  checar "LiteLLM → Ollama em CPU (ufpi-chat-cpu)" bash -c \
    "curl -s --max-time 180 localhost:4000/v1/chat/completions -H 'Authorization: Bearer $mk' -H 'Content-Type: application/json' -d '{\"model\":\"ufpi-chat-cpu\",\"max_tokens\":15,\"messages\":[{\"role\":\"user\",\"content\":\"Diga olá\"}]}' | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r[\"choices\"][0][\"message\"][\"content\"][:50])'" || return 1
  if curl -s --max-time 180 localhost:4000/v1/chat/completions -H "Authorization: Bearer $mk" -H 'Content-Type: application/json' \
       -d '{"model":"ufpi-chat","mock_testing_fallbacks":true,"max_tokens":15,"messages":[{"role":"user","content":"Diga olá"}]}' \
       | python3 -c 'import json,sys; r=json.load(sys.stdin); assert r["choices"][0]["message"]["content"]; print(r.get("model"))' > /tmp/fallback.txt 2>&1; then
    ok "fallback simulado (mock_testing_fallbacks) respondido por: $(cat /tmp/fallback.txt)"
  else
    aviso "teste de fallback simulado não suportado por esta versão do LiteLLM: $(tail -1 /tmp/fallback.txt)"
  fi
  if [ "$(envv LLM_UPSTREAM_URL)" = "http://litellm:4000/v1" ]; then
    checar "gateway → LiteLLM: chat com a chave do cliente" bash -c \
      "curl -s localhost:8080/v1/chat/completions -H 'Authorization: Bearer $(envv GATEWAY_KEY)' -H 'Content-Type: application/json' -d '{\"model\":\"ufpi-chat\",\"max_tokens\":10,\"messages\":[{\"role\":\"user\",\"content\":\"oi\"}]}' | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"usage\"])'" || return 1
  else
    detalhe "o gateway ainda aponta para o vLLM. Para colocar o LiteLLM atrás dele: ./alternar-upstream.sh litellm"
    detalhe "e depois: ./subir-por-etapas.sh 10   (para voltar: ./alternar-upstream.sh vllm)"
  fi
}

status() {
  titulo "Estado dos serviços"
  DC ps --format 'table {{.Service}}\t{{.State}}\t{{.Status}}' 2>&1 | tee -a "$LOG"
  echo; docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}' $(DC ps -q) 2>/dev/null | tee -a "$LOG"
  echo; detalhe "GPU: $(nvidia-smi --query-gpu=utilization.gpu,memory.used,memory.total,temperature.gpu --format=csv,noheader)"
}

resumo() {
  echo -e "\n${AZ}==== Resumo ====${N}"
  echo "  ${VD}OK: $PASSOU${N}   ${AM}Avisos: $AVISOS${N}   ${VM}Falhas: $FALHOU${N}"
  registrar "RESUMO ok=$PASSOU avisos=$AVISOS falhas=$FALHOU"
  echo "  Log de checagem: $LOG"
  if [ "$FALHOU" -eq 0 ]; then
    echo -e "\n  Endereços (somente nesta máquina):"
    echo "    Gateway OpenAI  http://localhost:8080/v1   (chave: GATEWAY_KEY do .env)"
    echo "    vLLM direto     http://localhost:8000/v1   (chave: VLLM_API_KEY)"
    echo "    Grafana         http://localhost:3000/d/soberania-llm"
    echo "    Prometheus      http://localhost:9090      Tempo http://localhost:3200"
  fi
}

# ----------------------------------------------------------------- execução
principal() {
  [ -f .env ] || { echo "Rode antes: ./preparar-stack.sh"; exit 1; }
  registrar "Início: $0 $* | $(uname -n) | $(docker --version)"
  if [ "${1:-}" = "status" ]; then status; exit 0; fi
  INI="${1:-0}"; FIM="${2:-${1:-10}}"; [ -z "${1:-}" ] && FIM=10
  for n in $(seq "$INI" "$FIM"); do
    if ! "etapa$n"; then
      echo -e "\n${VM}Etapa $n falhou.${N} Corrija e rode de novo só ela: ./subir-por-etapas.sh $n"
      resumo; exit 1
    fi
  done
  resumo
}
[[ "${BASH_SOURCE[0]}" == "$0" ]] && principal "$@"
