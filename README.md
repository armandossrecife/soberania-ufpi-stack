# Soberania-UFPI: stack local como exemplo de hospedagem de LLM, inferência, aplicações e monitoramento

Implementa no notebook a arquitetura da Fase 4 do paper *Hospedagem e Operacionalização de LLMs Soberanas*:

| Serviço | Imagem | Papel | Porta (127.0.0.1) | CPU / RAM máx. |
|---|---|---|---|---|
| `llm` | `vllm/vllm-openai:v0.35.0` | geração na **GPU**, modelo publicado como **`ufpi-chat`** | 8000 | 8 / 12 GB |
| `embed` | `text-embeddings-inference:cpu-1.10` | embeddings `multilingual-e5-base` em **CPU** | 8081 | 6 / 3 GB |
| `db` | `pgvector/pgvector:pg16` | índice do RAG (tabela `res177`) | 5432 | 2 / 1 GB |
| `redis` | `redis:7.4-alpine` | contadores de quota (128 MB, sem disco) | 6379 | 0,5 / 256 MB |
| `gateway` | build local | API OpenAI: chave por cliente, quota, tokens, auditoria, `/healthz` | 8080 | 2 / 512 MB |
| `litellm` *(opcional)* | `ghcr.io/berriai/litellm` | roteamento entre modelos e fallback (perfil `fallback`) | 4000 | 2 / 1,5 GB |
| `ollama` *(opcional)* | `ollama/ollama` | modelo reserva `qwen2.5:1.5b-instruct` em **CPU** (perfil `fallback`) | — | 4 / 3 GB |
| `tempo` | `grafana/tempo:2.6.1` | traces OpenTelemetry (OTLP 4317/4318) | 3200 | 1 / 1 GB |
| `prometheus` | `prom/prometheus:v2.55.1` | métricas e regras de alerta (7 dias) | 9090 | 1 / 1 GB |
| `grafana` | `grafana/grafana:11.3.0` | painel "SoberanIA - UFPI — LLM em produção" | 3000 | 1 / 512 MB |

**Orçamento do notebook** (32 threads, 31 GB RAM, RTX 4060 8 GB): limites somados de 21,5 CPUs e ~19 GB de RAM, deixando ~10 GB para o sistema e a área de trabalho. Só o `llm` usa a GPU; com o Perfil A ele reserva 85% da VRAM (~6,5 GB).

## Arquivos do projeto

| Arquivo | Para que serve |
|---|---|
| `preparar-stack.sh` | cria/atualiza o `.env`, gera chaves e senhas, cadastra os clientes do gateway, grava o segredo do Prometheus |
| `subir-por-etapas.sh` | sobe a stack serviço por serviço, com testes de saúde e log de checagem (etapas 0–11) |
| `gerenciar-clientes.sh` | adiciona, revoga e reativa clientes do gateway e muda o limite de cada um |
| `alternar-upstream.sh` | troca o que fica atrás do gateway: vLLM direto ou LiteLLM |
| `baixar-modelo-embeddings.sh` | plano B do TEI: baixa o modelo de embeddings para uma pasta local |
| `testar-api-gateway.sh` | testa a API pelo gateway com `curl` (saúde, 401, models, chat, streaming, embeddings, auditoria) |
| `testar-sdk-gateway.sh` + `testar_sdk_gateway.py` | mesmo teste com o SDK oficial da OpenAI; `--conversa` abre um chat simples |
| `indexar-177.sh` | indexa a Resolução 177/2012 no pgvector (`--reindexar`, `--status`) |
| `chat-177.sh` | assistente de terminal sobre a resolução, com histórico (`chatbot/chat_res177.py`) |
| `testar-chatbot-177.sh` | teste automático do RAG: perguntas, citações, métricas, auditoria e traces |
| `chatbot/` | `indexar_177.py`, `chatbot_177.py` (busca híbrida + geração), `chat_res177.py`, texto em `dados/` |
| `gateway/` | código do gateway (`main.py`), `Dockerfile` e dependências |
| `testes/teste_sdk_gateway.py` | teste usado pela etapa 10 (roda num contêiner Python temporário) |
| `utilidades/limpar_res177.py` | gera `resolucao_177_2012.txt` a partir do texto extraído do PDF da resolução |
| `observability/`, `grafana/`, `litellm/`, `db/init/` | configurações do Prometheus/Tempo, painel do Grafana, LiteLLM e esquema do banco |

## Passo a passo

```bash
# 0) Pare a instância antiga, se estiver rodando (usa a mesma porta 8000)
cd ~/Projetos/Soberania/vllm-qwen-local && docker compose down

# 1) Prepare a stack: cria .env, gera chaves e senhas, grava o segredo do Prometheus
cd ~/Projetos/Soberania/soberania-stack
./preparar-stack.sh

# 2) Suba e teste serviço por serviço (para na primeira falha)
./subir-por-etapas.sh
```

O `subir-por-etapas.sh` executa as etapas abaixo. Cada uma só começa se a anterior passou, e tudo fica registrado em `logs/checagem-AAAAMMDD-HHMMSS.log`.

| Etapa | Serviço | O que é testado |
|---|---|---|
| 0 | pré-requisitos | `.env` e segredos, `docker compose config`, GPU no Docker, VRAM/RAM/disco livres, portas livres, contêiner antigo parado |
| 1 | redis | healthcheck, PING com e sem senha, INCR+EXPIRE, `maxmemory` |
| 2 | db | healthcheck, extensão `vector`, tabela `res177`, índice HNSW, operador `<=>` |
| 3 | embed | `/health`, `/v1/embeddings` com 768 dimensões, latência em CPU, sem GPU |
| 4 | llm | `/health`, 401 sem chave, modelo `ufpi-chat` em `/v1/models`, chat, `/metrics`, KV cache e VRAM |
| 5 | tempo | `/ready`, receptor OTLP na 4317 |
| 6 | gateway | build, `/healthz` (llm+embed+redis), 401, models, chat normal e em streaming com `usage`, embeddings, contador no Redis, métricas, auditoria |
| 7 | prometheus | alvos `vllm`, `gateway`, `tempo` (e `embed`) up, regras carregadas, consulta PromQL |
| 8 | grafana | `/api/health`, fontes Prometheus e Tempo, painel provisionado |
| 9 | ponta a ponta | 3 chats pelo gateway aparecem no Prometheus e como traces no Tempo; nenhum alerta crítico |
| 10 | controles do gateway | SDK oficial da OpenAI (models, chat, streaming com TTFT, `include_usage`, embeddings, `AuthenticationError`, `RateLimitError` com `Retry-After`), auditoria sem conteúdo, 401/429 auditados, `trace_id` da auditoria achado no Tempo, tokens e status por cliente no Prometheus |
| 11 | *(opcional, só se pedida)* LiteLLM + Ollama | modelos `ufpi-chat` e `ufpi-chat-cpu`, chamadas pelos dois, fallback simulado e, se ativado, gateway → LiteLLM |

Comandos úteis:

```bash
./subir-por-etapas.sh 4        # refaz só a etapa 4 (ex.: depois de trocar o modelo)
./subir-por-etapas.sh 6 9      # da etapa 6 até a 9
./subir-por-etapas.sh status   # estado, CPU/RAM de cada contêiner e GPU
docker compose logs -f llm     # logs de um serviço
docker compose down            # para tudo (volumes de dados são mantidos)
```

## Parando todos os serviços

```bash
docker compose stop
```

## Gateway: quem chamou, quanto consumiu e com que resultado

Todo acesso passa pelo gateway (`gateway/main.py`), que preserva o contrato OpenAI e acrescenta quatro funções:

| Função | Como funciona | Onde ver |
|---|---|---|
| **Autenticação** | chave de API **por cliente**. `secrets/gateway_keys.json` guarda só o hash SHA-256 de cada chave e é recarregado a quente (≤ 5 s). Em produção, quem escreve esse arquivo é o cofre de segredos (ex.: Vault Agent) | `./gerenciar-clientes.sh listar` |
| **Quotas** | limite de requisições por minuto **por cliente** em Redis. Ao exceder: HTTP 429 com `Retry-After` e cabeçalhos `X-RateLimit-*`. Redis fora → 503 (ou passa, com `QUOTA_FAIL_OPEN=true`) | `gw_quota_rejections_total` |
| **Contabilidade de tokens** | lê o `usage` das respostas e exporta por cliente e modelo. No streaming, pede `stream_options.include_usage` ao servidor e só repassa esse bloco final se o cliente pediu (o contrato não muda) | `gw_tokens_total{client,model,kind}` |
| **Auditoria** | uma linha JSON por requisição, inclusive recusas: `rid`, `client`, `route`, `model`, `stream`, `status`, `ms`, `ttft_ms`, tokens, `trace_id`, `ip`. **Nunca** o conteúdo das mensagens | `docker compose logs gateway` |

O streaming SSE é repassado linha a linha, sem acumular o texto, o que preserva o TTFT (medido também no gateway: `gw_ttft_seconds`). Os spans OpenTelemetry (FastAPI, httpx, Redis), com atributos `gen_ai.*` e o cliente, vão para o Tempo. O `trace_id` da auditoria abre o trace no Grafana (Explore → Tempo). A linha "Gateway" do painel no Grafana responde às três perguntas por cliente.

Gerenciar clientes:

```bash
./gerenciar-clientes.sh adicionar app-secretaria 30   # gera a chave (mostrada uma única vez), 30 req/min
./gerenciar-clientes.sh rpm app-secretaria 120         # muda o limite
./gerenciar-clientes.sh revogar app-secretaria         # bloqueia (vale em até 5 s)
./gerenciar-clientes.sh listar
```

Consultas úteis no Prometheus:

```promql
sum by (client) (increase(gw_tokens_total[1d]))                # quanto cada cliente consumiu hoje
sum by (client, status) (increase(gw_requests_total[1h]))      # com que resultado
```

### Roteamento e fallback com LiteLLM (opcional)

O LiteLLM é um proxy com o mesmo contrato OpenAI. Ele fica **atrás** do gateway, no lugar do vLLM: as chaves, quotas e a auditoria continuam no gateway. O `litellm/config.yaml` define dois modelos: `ufpi-chat`, no vLLM (GPU), e `ufpi-chat-cpu`, no Ollama (CPU, até 3 GB de RAM). O fallback é `ufpi-chat → ufpi-chat-cpu`.

```bash
./subir-por-etapas.sh 11           # sobe e testa LiteLLM + Ollama
./alternar-upstream.sh litellm     # gateway passa a usar o LiteLLM (clientes não mudam nada)
./subir-por-etapas.sh 10           # confere os controles com o novo upstream
./alternar-upstream.sh vllm        # volta ao vLLM direto
```

## Usando a API (sempre pelo gateway)

Os dois scripts de teste usam a `GATEWAY_KEY` do `.env` (cliente `chatbot-177`); para testar outro cliente, passe `CHAVE=<chave>`:

```bash
./testar-api-gateway.sh                    # curl: saúde, 401, models, chat, streaming (TTFT), embeddings, auditoria
./testar-api-gateway.sh "Sua pergunta"
./testar-sdk-gateway.sh                    # SDK da OpenAI (cria a .venv na 1ª vez)
./testar-sdk-gateway.sh --conversa         # chat simples, sem RAG
```

Chamada direta com `curl`:

```bash
source <(grep -E '^GATEWAY_KEY=' .env | sed 's/^/export /')
curl -s localhost:8080/v1/chat/completions -H "Authorization: Bearer $GATEWAY_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model": "ufpi-chat", "messages": [{"role": "user", "content": "Olá!"}]}'
```

Os clientes usam só `model: "ufpi-chat"`. Trocar o checkpoint (Perfil B no `.env`), aplicar um LoRA (`--enable-lora` em `EXTRA_ARGS`, adaptador em `./adapters`) ou quantizar não muda nenhuma aplicação. Depois de editar o `.env`: `./subir-por-etapas.sh 4`.

Com o SDK oficial da OpenAI, basta apontar `base_url` para o gateway:

```python
from openai import OpenAI
cliente = OpenAI(base_url="http://localhost:8080/v1", api_key="<chave do cliente>")
r = cliente.chat.completions.create(model="ufpi-chat", messages=[{"role": "user", "content": "Olá!"}])
```

## Atualizando uma instalação anterior

```bash
cp .env /tmp/env-soberania.bak
unzip -o ~/Downloads/soberania-stack.zip -d ..   # o .env e os segredos não vêm no zip
./preparar-stack.sh                              # acrescenta variáveis novas e cria secrets/gateway_keys.json
docker compose restart prometheus grafana        # recarrega alertas e painel (arquivos montados)
./subir-por-etapas.sh 6 10                       # reconstrói o gateway e testa tudo de novo
```

Não é preciso parar os contêineres: só o gateway é recriado, e o vLLM continua com o modelo carregado. O Prometheus e o Grafana precisam do `restart` porque leem `prometheus.yml`, `alertas.yml` e o painel de arquivos montados, que o `up -d` não recarrega.

## Chatbot da Resolução 177/2012 (RAG, no host)

O chatbot roda no host (fora do Docker), usa o cliente `chatbot-177` do gateway para embeddings e geração e o PostgreSQL+pgvector para a busca. A busca é híbrida: vetorial (HNSW) e textual (`tsvector` em português), combinadas por Reciprocal Rank Fusion, com limiar de similaridade. As respostas citam os artigos como `[Art. N]`; sem base, o chatbot diz que não encontrou.

```bash
# 1) Texto da resolução (versão consolidada PREG, 20/04/2021): já vem em chatbot/dados/.
#    Para regerá-lo a partir do texto extraído do PDF:
#    python3 utilidades/limpar_res177.py texto-extraido.txt chatbot/dados/resolucao_177_2012.txt

# 2) Indexar (uma vez; ~26 requisições de embeddings em lotes de 16)
./indexar-177.sh                 # indexa só se a tabela res177 estiver vazia
./indexar-177.sh --status        # 408 trechos, 377 artigos (versão: consolidada-2021)
./indexar-177.sh --reindexar     # apaga e indexa de novo (ex.: texto atualizado)

# 3) Conversar
./chat-177.sh                    # comandos: /historico, /historico N, /limpar, /ajuda, /sair

# 4) Testar de ponta a ponta (log em logs/chatbot-*.log)
./testar-chatbot-177.sh                    # 3 perguntas: 2 sobre a resolução e 1 fora do escopo
./testar-chatbot-177.sh "Sua pergunta"
./testar-chatbot-177.sh --interativo       # chatbot_177.py original, no terminal
```

Os scripts criam `chatbot/.venv` na primeira vez (e reinstalam só se `chatbot/requirements.txt` mudar), leem `GATEWAY_KEY` e `PG_PASS` do `.env` e enviam traces ao Tempo quando a porta 4317 está aberta. Cada pergunta vira um trace `chat.turn` (com `rag.embed` e `rag.search`; no `chatbot_177.py`, também `llm.generate`), ligado aos spans do gateway pela instrumentação do `httpx`. Enquanto o chatbot roda, as métricas `rag_perguntas_total` e `rag_sem_evidencia_total` ficam em `localhost:9105` (alvo `chatbot` do Prometheus).

O limiar de similaridade (`limiar=0.80` em `buscar()`, no `chatbot_177.py`) vale para os dois chatbots. Com o `multilingual-e5-base`, ele recusou a pergunta fora do escopo e respondeu às duas da resolução no teste de 08/12/2026; recalibre com perguntas reais se aparecerem recusas indevidas.

Passo a passo manual equivalente (de dentro de `chatbot/`):

```bash
cd chatbot && python3 -m venv .venv && source .venv/bin/activate && pip install -r requirements.txt
export GATEWAY_KEY=$(grep ^GATEWAY_KEY= ../.env | cut -d= -f2-)
export PG_DSN="postgresql://rag:$(grep ^PG_PASS= ../.env | cut -d= -f2-)@127.0.0.1:5432/soberania"
export OTEL_SERVICE_NAME=chatbot-177 OTEL_EXPORTER_OTLP_ENDPOINT=http://localhost:4317 \
       OTEL_TRACES_EXPORTER=otlp OTEL_METRICS_EXPORTER=none OTEL_LOGS_EXPORTER=none
python indexar_177.py               # --reindexar para refazer
opentelemetry-instrument python chatbot_177.py
```

## Versionamento (GitHub)

O `.gitignore` deixa de fora o `.env` e suas cópias, `secrets/*`, `observability/secrets/*`, `logs/`, as `.venv`, os pesos de modelos e o texto em `chatbot/dados/` (para versionar o texto da resolução, que é público, apague as duas linhas indicadas no próprio arquivo). Antes do primeiro commit, confira com `git status` que não aparecem `.env`, `secrets/gateway_keys.json` nem `observability/secrets/vllm_api_key`. Não compartilhe o zip da pasta de trabalho: ele leva esses arquivos.

## Problemas comuns
- **Etapa 0 falha na porta 8000:** a instância antiga (`vllm-qwen`) está ativa; pare-a.
- **Etapa 4 com `CUDA out of memory`:** reduza `MAX_MODEL_LEN` ou `GPU_UTIL` no `.env` e rode `./subir-por-etapas.sh 4`.
- **Etapa 3 lenta:** a 1ª execução baixa a imagem e o modelo de embeddings; os pesos ficam em `~/.cache/tei`.
- **Etapa 3 com `relative URL without a base`:** imagem do TEI antiga (1.5) incompatível com os redirecionamentos atuais do Hugging Face. Use `TEI_TAG=cpu-1.10` ou o plano B: `./baixar-modelo-embeddings.sh` e `EMBED_MODEL=/modelos/multilingual-e5-base` no `.env`.
- **Etapa 7 mostra menos regras do que o `alertas.yml` tem (ex.: 6 em vez de 9):** o Prometheus está com o arquivo antigo; `docker compose restart prometheus grafana`.
- **`testar-chatbot-177.sh` avisa que o Prometheus não alcança `host.docker.internal:9105`:** o firewall bloqueia o acesso dos contêineres ao host; com ufw: `sudo ufw allow from 172.16.0.0/12 to any port 9105`. O chatbot funciona mesmo assim; só o alvo `chatbot` fica down.
- **Scripts dizem `.env não encontrado`:** eles devem ficar na raiz do projeto, ao lado do `.env` (não dentro de `chatbot/`).
- **`429` durante a indexação:** o cliente `chatbot-177` tem 60 req/min; o `indexar_177.py` envia lotes de 16 e o SDK espera o `Retry-After`. Se mudar `LOTE_EMBED`, mantenha-o ≤ 32 (limite do TEI).
- **Senha do Grafana:** `GRAFANA_PASS` no `.env` (usuário `admin`).
