# Resumo da instalação e dos testes — soberania-UFPI-stack

Registro da instalação no notebook (RTX 4060 Laptop 8 GB, 31 GB de RAM) em 08/12/2026, com as saídas reais dos scripts. Os comandos são executados na raiz do projeto. As chaves aparecem truncadas (`sk-gw-…`).

**Situação final:** todas as checagens da stack passaram (etapas 0–10) e o RAG da Resolução 177/2012 respondeu com citações, recusou a pergunta fora do escopo e gerou traces ponta a ponta. Resta só liberar a porta 9105 no firewall para o Prometheus coletar as métricas do chatbot (seção 9).

| # | Passo | Comando | Resultado |
|---|---|---|---|
| 1 | Preparar a stack | `./preparar-stack.sh` | `.env`, segredos e clientes do gateway prontos |
| 2 | Subir etapas 0–3 | `./subir-por-etapas.sh` | Redis, PostgreSQL+pgvector e TEI (CPU) ok |
| 3 | Subir etapas 4–5 | `./subir-por-etapas.sh 4 9` | vLLM `ufpi-chat` na GPU e Tempo ok |
| 4 | Etapas 6–10 (gateway novo) | `./subir-por-etapas.sh 6 10` | **46 OK**, 0 avisos, 0 falhas |
| 5 | Recarregar alertas e painel | `docker compose restart prometheus grafana` + `./subir-por-etapas.sh 7 8` | **12 OK**; 9 regras de alerta |
| 6 | Testar a API (curl) | `./testar-api-gateway.sh` | 6/6 passos ok, auditoria sem conteúdo |
| 7 | Testar com o SDK da OpenAI | `./testar-sdk-gateway.sh` | 6/6 passos ok |
| 8 | Indexar a resolução | `./indexar-177.sh` | 408 trechos, 377 artigos (consolidada-2021) |
| 9 | Testar o RAG | `./testar-chatbot-177.sh` | **13 OK**, 1 aviso (firewall), 0 falhas |
| 10 | Conversar com o assistente | `./chat-177.sh` | chat com `/historico` e `/sair` |

## 1. Preparar a stack

```
$ ./preparar-stack.sh
```

Numa instalação nova, o script cria o `.env` a partir do `.env.exemplo` e gera todos os segredos marcados como `gerar`. Saída da atualização desta versão (o `.env` anterior foi mantido e completado):

```
==> 1/5 Arquivo .env
.env existente mantido (cópia de segurança criada).

==> 2/5 Variáveis novas e segredos ainda marcados como 'gerar'
  TESTE_QUOTA_KEY acrescentada
  QUOTA_FAIL_OPEN acrescentada
  LLM_UPSTREAM_URL acrescentada
  LLM_UPSTREAM_KEY acrescentada
  LLM_HEALTH_URL acrescentada
  LITELLM_TAG acrescentada
  LITELLM_MASTER_KEY acrescentada
  OLLAMA_TAG acrescentada
  OLLAMA_MODEL acrescentada
  VLLM_API_KEY já definida; mantida
  GATEWAY_KEY já definida; mantida
  TESTE_QUOTA_KEY gerada
  LITELLM_MASTER_KEY gerada
  PG_PASS já definida; mantida
  REDIS_PASS já definida; mantida
  GRAFANA_PASS já definida; mantida

==> 3/5 Chaves dos clientes do gateway (secrets/gateway_keys.json, só hashes)
Cliente 'chatbot-177' importado (limite 60 req/min).
Cliente 'teste-quota' importado (limite 3 req/min).
cliente                  rpm  ativo  criado
chatbot-177               60  sim    2026-12-08T18:41:19+00:00
teste-quota                3  sim    2026-12-08T18:41:19+00:00

==> 4/5 Segredo do Prometheus (chave do vLLM para ler /metrics)
observability/secrets/vllm_api_key gravado.

==> 5/5 Pastas locais
Caches: ~/.cache/huggingface (vLLM) e ~/.cache/tei (embeddings).

Pronto. Próximo passo: ./subir-por-etapas.sh
Grafana: usuário admin, senha no .env (GRAFANA_PASS).
```

## 2. Subir e testar serviço por serviço — etapas 0 a 3

```
$ ./subir-por-etapas.sh

==== Etapa 0 — Pré-requisitos ====
  OK     .env encontrado
  OK     Docker Compose disponível
         Docker Compose version v5.0.2
  OK     docker-compose.yml válido
  OK     GPU visível dentro de contêineres
         GPU 0: NVIDIA GeForce RTX 4060 Laptop GPU
  OK     VRAM livre: 7681 MiB
  OK     RAM disponível: 24592 MiB
  OK     Disco livre para o Docker: 153 GB
  OK     Portas locais livres

==== Etapa 1 — Redis (quotas) ====
  aguardando redis ficar saudável (até 60s) ..
  OK     redis saudável em 10s
  OK     PING com senha
         PONG
  OK     PING sem senha é recusado
  OK     INCR + EXPIRE (contador de quota)
         2
  OK     maxmemory = 128 MB
         134217728

==== Etapa 2 — PostgreSQL + pgvector (índice do RAG) ====
  aguardando db ficar saudável (até 120s) .
  OK     db saudável em 5s
  OK     extensão vector instalada
         vector 1.0.0
  OK     tabela res177 criada
         res177
  OK     índice HNSW criado
         res177_hnsw
  OK     busca vetorial funciona (operador <=>)
         t
         trechos indexados da Resolução 177: 0 (indexe depois com chatbot/indexar_177.py)

==== Etapa 3 — Embeddings no Text Embeddings Inference (CPU) ====
  (1ª vez: baixa a imagem e o modelo; pode levar alguns minutos)
  aguardando embed ficar saudável (até 900s) ............................
  OK     embed saudável em 140s
  OK     GET /health = 200
  OK     POST /v1/embeddings devolve vetor de 768 dimensões
         dimensões: 768
         latência de 1 embedding em CPU: 0.009780s
  OK     embed não usa a GPU
```

Log: `logs/checagem-20261208-143101.log`. A 1ª tentativa da etapa 3, com a imagem `cpu-1.5` do TEI, falhou (`relative URL without a base`); foi resolvida com `TEI_TAG=cpu-1.10` (`logs/checagem-20261208-140502.log`).

## 3. Etapas 4 e 5 — vLLM na GPU e Tempo

```
$ ./subir-por-etapas.sh 4 9

==== Etapa 4 — vLLM na GPU (modelo publicado como ufpi-chat) ====
  (1ª vez: baixa a imagem do vLLM ~10 GB e o modelo)
  aguardando llm ficar saudável (até 1500s) .........
  OK     llm saudável em 45s
  OK     GET /health = 200
  OK     API exige chave (sem chave = 401)
  OK     modelo publicado como 'ufpi-chat'
         modelos: ['ufpi-chat']
  OK     chat/completions responde
         resposta: Ok, tudo bem! Como posso ajudar você hoje? | tokens: 49
  OK     /metrics acessível com a chave do Prometheus
         vllm:estimated_flops_per_gpu_total{engine="0",model_name="ufpi-chat"} 0.0
         GPU KV cache size: 102,400 tokens, Maximum concurrency for 8,192 tokens per request: 12.50x
         VRAM em uso: 6295 MiB, 8188 MiB

==== Etapa 5 — Tempo (traces) ====
  aguardando /ready ....
  OK     GET /ready = ready
  OK     receptor OTLP gRPC escutando (4317)
```

Log: `logs/checagem-20261208-143633.log` (essa execução foi até a etapa 9 com o gateway anterior: 34 OK). Com o Perfil A (Qwen2.5-1.5B em BF16), o vLLM ocupa ~6,3 GB de VRAM e reserva 102.400 tokens de KV cache, o que permite ~12 requisições simultâneas de 8.192 tokens.

## 4. Etapas 6 a 10 — gateway: quem chamou, quanto consumiu e com que resultado

```
$ ./subir-por-etapas.sh 6 10

==== Etapa 6 — Gateway compatível com OpenAI ====
  (constrói a imagem soberania-gateway na 1ª vez)
  aguardando gateway ficar saudável (até 180s) .
  OK     gateway saudável em 5s
  OK     GET /healthz (llm, embed, redis)
         {"llm":true,"embed":true,"redis":true,"clientes":true}
  OK     sem chave = 401
  OK     GET /v1/models via gateway
         ufpi-chat visível pelo gateway
  OK     chat via gateway (sem streaming)
         tokens: {'prompt_tokens': 33, 'total_tokens': 45, 'completion_tokens': 12, 'completion_tokens_details': None}
  OK     chat via gateway (streaming SSE com usage)
         23 eventos SSE
  OK     embeddings via gateway (768 dimensões)
         dimensões: 768
  OK     contador de quota gravado no Redis
         rl:chatbot-177:29945921
  OK     métricas do gateway (/metrics/)
         gw_requests_total{client="anonimo",model="-",route="models",status="401"} 1.0
  OK     auditoria em JSON no log do gateway

==== Etapa 9 — Teste ponta a ponta (gateway → vLLM → métricas → traces) ====
  OK     3 requisições enviadas pelo gateway
  aguardando coleta de métricas e envio de traces (25 s)…
  OK     Prometheus vê as requisições do gateway
         5 chats com status 200
  OK     Tempo recebeu traces do gateway
         5 traces; exemplo: 874b4ad03e012494aba3c6b71c7fd961
  OK     nenhum alerta crítico disparado
         sem alertas críticos

==== Etapa 10 — Gateway: quem chamou, quanto consumiu e com que resultado ====
  OK     gateway saudável e com clientes carregados
         {"llm":true,"embed":true,"redis":true,"clientes":true}
  executando o teste com o SDK oficial da OpenAI (contêiner Python temporário)…
  OK     models.list() via SDK | ['ufpi-chat']
  OK     chat.completions (sem streaming) | usage=54+3
  OK     cabeçalhos x-request-id e X-RateLimit-* | limite=60 restante=58
  OK     streaming SSE sem acumular (TTFT < 50% do tempo total) | 120 pedaços, TTFT=0.03s, total=1.58s
  OK     sem include_usage, nenhum bloco extra sem choices (contrato OpenAI) | 0 blocos
  OK     com include_usage, o último bloco traz usage | 42 tokens
  OK     embeddings via SDK (768 dimensões)
  OK     chave inválida → AuthenticationError (401)
  OK     quota excedida → RateLimitError (429) com Retry-After | recusada na 4ª requisição, Retry-After=56s
  OK     modelo inexistente → erro do servidor repassado | HTTP 404
  OK     auditoria registra a requisição (rid, cliente, rota, status, latência, tokens)
  OK     auditoria NÃO guarda o conteúdo das mensagens
         marca MARCADOR-SIGILOSO-739811a6 ausente dos logs
  OK     recusas também são auditadas (401 e 429)
  OK     streaming auditado com TTFT medido no gateway
         ttft_ms = 18 | ms = 136
  OK     trace_id da auditoria encontrado no Tempo
  OK     tokens por cliente exportados (gw_tokens_total)
         gw_tokens_total{client="chatbot-177",kind="completion_tokens",model="ufpi-chat"} 285.0
  OK     recusas por quota exportadas (gw_quota_rejections_total)
         gw_quota_rejections_total{client="teste-quota"} 1.0
  OK     Prometheus responde 'quanto cada cliente consumiu'
         {'chatbot-177': 631}
  OK     Prometheus responde 'com que resultado' (status por cliente)
         [('anonimo', '401', 2), ('chatbot-177', '200', 12), ('chatbot-177', '404', 1), ('teste-quota', '200', 3), ('teste-quota', '429', 1)]

==== Resumo ====
  OK: 46   Avisos: 0   Falhas: 0
  Log de checagem: logs/checagem-20261208-154139.log
```

As etapas 7 e 8 dessa execução estão na seção 5, já com o Prometheus e o Grafana recarregados. O gateway responde às três perguntas: **quem chamou** (`client` e `rid` em cada linha de auditoria, inclusive nas recusas), **quanto consumiu** (`gw_tokens_total` por cliente e modelo) e **com que resultado** (`gw_requests_total` por cliente e status).

## 5. Recarregar o Prometheus e o Grafana — etapas 7 e 8

Na 1ª execução das etapas 6–10, a etapa 7 mostrou **6 regras**, porque o Prometheus ainda estava com o `alertas.yml` anterior (o `up -d` não recarrega arquivos montados). Depois de reiniciar:

```
$ docker compose restart prometheus grafana
$ ./subir-por-etapas.sh 7 8

==== Etapa 7 — Prometheus (métricas e alertas) ====
  OK     prometheus saudável em 0s
  aguardando 2 ciclos de coleta (35 s)…
  OK     alvo 'vllm' = up
         http://llm:8000/metrics
  OK     alvo 'gateway' = up
         http://gateway:8080/metrics/
  OK     alvo 'tempo' = up
         http://tempo:3200/metrics
  OK     alvo 'embed' = up
  OK     regras de alerta carregadas
         9 regras
  OK     consulta PromQL ao vLLM
         tokens gerados até agora: 437
         alvo 'chatbot' só fica up quando o chatbot_177.py estiver rodando no host

==== Etapa 8 — Grafana (painéis) ====
  OK     grafana saudável em 0s
  OK     GET /api/health (banco ok)
  OK     fontes de dados Prometheus e Tempo provisionadas
         ['prometheus', 'tempo']
  OK     Grafana alcança o Prometheus
  OK     painel 'SoberanIA — LLM em produção' carregado
         http://localhost:3000/d/soberania-llm

==== Resumo ====
  OK: 12   Avisos: 0   Falhas: 0
  Log de checagem: logs/checagem-20261208-154625.log
```

As 9 regras são as 6 de SLO do LLM e as 3 do gateway (quota excedida com frequência, muitas chaves inválidas e gateway sem clientes). O painel ganhou a linha "Gateway — quem chamou…".

### Contêineres ativos

Saída do `docker ps` com as colunas de ID, comando e criação omitidas:

```
$ docker ps
IMAGE                                                    STATUS                    PORTS                                                          NAMES
grafana/grafana:11.3.0                                   Up 20 minutes (healthy)   127.0.0.1:3000->3000/tcp                                       soberania-grafana
prom/prometheus:v2.55.1                                  Up 21 minutes (healthy)   127.0.0.1:9090->9090/tcp                                       soberania-prometheus
soberania-gateway:local                                  Up 21 minutes (healthy)   127.0.0.1:8080->8080/tcp                                       soberania-gateway
grafana/tempo:2.6.1                                      Up 22 minutes             127.0.0.1:3200->3200/tcp, 127.0.0.1:4317-4318->4317-4318/tcp   soberania-tempo
vllm/vllm-openai:v0.35.0                                 Up 23 minutes (healthy)   127.0.0.1:8000->8000/tcp                                       soberania-llm
ghcr.io/huggingface/text-embeddings-inference:cpu-1.10   Up 28 minutes (healthy)   127.0.0.1:8081->80/tcp                                         soberania-embed
pgvector/pgvector:pg16                                   Up 54 minutes (healthy)   127.0.0.1:5432->5432/tcp                                       soberania-db
redis:7.4-alpine                                         Up 54 minutes (healthy)   127.0.0.1:6379->6379/tcp                                       soberania-redis
```

Todas as portas ficam presas a `127.0.0.1`: nada da stack é exposto na rede. LiteLLM e Ollama (perfil `fallback`, etapa 11) não foram ativados.

Endereços (somente nesta máquina):

| Serviço | Endereço | Credencial |
|---|---|---|
| Gateway OpenAI | http://localhost:8080/v1 | `GATEWAY_KEY` do `.env` |
| vLLM direto | http://localhost:8000/v1 | `VLLM_API_KEY` |
| Grafana | http://localhost:3000/d/soberania-llm | `admin` / `GRAFANA_PASS` |
| Prometheus | http://localhost:9090 | — |
| Tempo | http://localhost:3200 | — |

## 6. Teste da API pelo gateway (curl)

```
$ ./testar-api-gateway.sh

==> Gateway: http://localhost:8080 | modelo: ufpi-chat | chave do cliente: sk-gw-…

==> 1/6 Saúde do gateway e dos serviços atrás dele (GET /healthz)
{"llm":true,"embed":true,"redis":true,"clientes":true}
OK  llm, embed, redis e clientes ok

==> 2/6 Autenticação: chave inválida deve ser recusada (401)
OK  HTTP 401: {"error":{"message":"Chave de API inválida ou ausente.","type":"invalid_request_error","param":null,"code":"invalid_api_key"}}

==> 3/6 Modelos visíveis para este cliente (GET /v1/models)
   ['ufpi-chat']

==> 4/6 Chat sem streaming (POST /v1/chat/completions)
Pergunta: Olá! Quem é você? Responda em duas frases.

Resposta:
Olá! Eu sou Qwen, um assistente de inteligência artificial criado pela Alibaba Cloud. Minha função é ajudar você e outras pessoas a encontrar informações, responder perguntas e realizar tarefas.

Tokens: entrada=45 saída=45 total=90 | tempo: 0.64s | 70.8 tokens/s
x-request-id: f519eaa9-6118-49f7-958d-04c638c3b668 | quota: restam 58 de 60 req/min

==> 5/6 Chat com streaming SSE e include_usage (texto aparece à medida que é gerado)
Resposta:
Olá! Eu sou Qwen, um assistente de inteligência artificial criado pela Alibaba Cloud. Minha função é ajudar você e outras pessoas a encontrar informações, responder perguntas e realizar tarefas.

Pedaços: 44 | TTFT: 0.05s | tempo total: 0.62s
Tokens (último bloco, include_usage): entrada=45 saída=45 | 72.4 tokens/s

==> 6/6 Embeddings (POST /v1/embeddings)
  768 dimensões | primeiros valores: [-0.0013, 0.0392, -0.0079, 0.0642]

==> Auditoria do chat do passo 4 (linha JSON do gateway, sem conteúdo)
{
    "ts": "2026-12-08T19:02:25.108+00:00",
    "rid": "f519eaa9-6118-49f7-958d-04c638c3b668",
    "client": "chatbot-177",
    "route": "chat",
    "model": "ufpi-chat",
    "stream": false,
    "status": 200,
    "ms": 610,
    "ttft_ms": null,
    "prompt_tokens": 45,
    "completion_tokens": 45,
    "total_tokens": 90,
    "trace_id": "e881d35e258a2166022e0b1db08c108c",
    "ip": "172.25.0.1"
}

Teste pelo gateway concluído com sucesso.
Consumo por cliente no Prometheus: sum by (client)(gw_tokens_total)
```

O `rid` da auditoria é o mesmo `x-request-id` devolvido ao cliente, e o `trace_id` abre o trace no Grafana (Explore → Tempo). Sem prompt de sistema, o modelo se apresenta como Qwen; os testes seguintes usam o prompt do assistente da UFPI.

## 7. Teste com o SDK oficial da OpenAI

```
$ ./testar-sdk-gateway.sh
Criando o ambiente virtual em …/soberania-stack/.venv (só na primeira vez)…
Instalando o SDK da OpenAI…
Gateway: http://localhost:8080/v1 | modelo: ufpi-chat | chave do cliente: sk-gw-…

==> 1/6 Modelos disponíveis (models.list)
OK  ['ufpi-chat']

==> 2/6 Chat sem streaming (chat.completions.create)
Pergunta: Olá! Quem é você? Responda em duas frases.

Resposta:
Olá! Eu sou o assistente acadêmico da Universidade Federal do Piauí (UFPI). Fui programado para auxiliar os estudantes e professores na UFPI.

Tokens: entrada=57 saída=41 total=98 | tempo: 0.57s | 72.1 tokens/s
x-request-id: 00f00c36-3d25-46da-815e-085842f681f3 | quota: restam 58 de 60 req/min

==> 3/6 Chat com streaming e include_usage (texto aparece enquanto é gerado)
Resposta:
Olá! Sou o assistente acadêmico da Universidade Federal do Piauí (UFPI). Fui projetado para auxiliar estudantes e professores na busca por informações e recursos acadêmicos.

Pedaços: 44 | TTFT: 0.03s | tempo total: 0.60s
Tokens (include_usage): entrada=57 saída=45 | 74.7 tokens/s

==> 4/6 Embeddings (embeddings.create)
OK  2 vetores de 768 dimensões | similaridade pergunta × trecho: 0.803

==> 5/6 Chave inválida → openai.AuthenticationError
OK  HTTP 401: Chave de API inválida ou ausente.

==> 6/6 Modelo inexistente → erro do servidor repassado pelo gateway
OK  HTTP 404 (NotFoundError)

Teste com o SDK da OpenAI pelo gateway concluído com sucesso.
```

O código da aplicação só muda `base_url` e `api_key`; quotas, auditoria e contabilidade de tokens acontecem no gateway. Desempenho observado no Perfil A: TTFT de 0,03–0,05 s e ~72 tokens/s por requisição.

## 8. Indexação da Resolução 177/2012 (RAG)

O texto (`chatbot/dados/resolucao_177_2012.txt`) é a versão consolidada pela PREG em 20/04/2021, gerada com `utilidades/limpar_res177.py` a partir do texto extraído do PDF: um bloco por artigo, notas da PREG anexadas e localização (Título/Capítulo/Seção) registrada.

```
$ ./indexar-177.sh            # indexa só se a tabela estiver vazia
$ ./indexar-177.sh --status

==> 1/4 Conferindo arquivos e serviços
OK  gateway em localhost:8080
OK  PostgreSQL em 127.0.0.1:5432

==> 2/4 Ambiente Python (chatbot/.venv)
OK  dependências prontas

==> 3/4 Variáveis lidas do .env
OK  GATEWAY_KEY sk-gw-… | banco soberania (usuário rag) | embeddings intfloat/multilingual-e5-base

==> Índice atual
408 trechos, 377 artigos (versão: consolidada-2021)
```

Artigos longos viram janelas de 1.700 caracteres (408 trechos para 377 artigos). Os embeddings vão em lotes de 16 (~26 requisições), dentro da quota de 60 req/min do cliente `chatbot-177`; a indexação levou 34 s. Para refazer o índice: `./indexar-177.sh --reindexar`.

## 9. Teste do RAG com perguntas

```
$ ./testar-chatbot-177.sh
Teste do chatbot da Resolução 177/2012 — 08/12/2026 16:35:08

==> 1/6 Pré-requisitos
  OK     arquivos e texto da resolução (377 artigos em chatbot/dados/resolucao_177_2012.txt)

==> 2/6 Serviços da stack acessíveis a partir do host
  OK     gateway em localhost:8080 com llm e embed saudáveis
  OK     PostgreSQL em 127.0.0.1:5432
  OK     Tempo recebendo OTLP em localhost:4317

==> 3/6 Ambiente Python do chatbot (chatbot/.venv)
         criando a .venv (só na primeira vez)…
         instalando dependências (pode levar 1–2 min)…
  OK     dependências instaladas (openai 3.66.0)

==> 4/6 Índice da resolução no pgvector (tabela res177)
         indexando chatbot/dados/resolucao_177_2012.txt pelo gateway (embeddings em lotes)…
         408 trechos indexados (377 artigos) em 34.0s
  OK     408 trechos indexados

==> 5/6 Perguntas de teste ao chatbot (3)

  Pergunta 1: Qual é a frequência mínima exigida para aprovação em uma disciplina?
    │ De acordo com o trecho [Art. 101], a frequência mínima exigida para aprovação em uma disciplina
    │ é de 75% da carga horária do componente curricular.
  OK     respondeu citando [Art. 101] (1.5s)

  Pergunta 2: Como funciona o trancamento de matrícula?
    │ De acordo com o trecho [Art. 288], o trancamento de matrícula em componentes curriculares de
    │ alunos regulares pode ser realizado on line pelo próprio aluno, respeitando-se os períodos
    │ estabelecidos no Calendário Acadêmico. Para os demais alunos, em situação de excepcionalidade,
    │ é de competência da Diretoria de Administração Acadêmica (DAA/PREG).
  OK     respondeu citando [Art. 288] (1.5s)

  Pergunta 3: Qual é a capital da França?
    │ Não encontrei base na Res. 177/2012.
  OK     fora do escopo: recusou por falta de base (0.5s)

==> 6/6 Observabilidade: métricas, Prometheus, auditoria e traces
  OK     métricas do chatbot em localhost:9105: 3 perguntas, 1 sem evidência
         aguardando o Prometheus coletar o alvo 'chatbot' (até 35 s)…
  AVISO  Prometheus não alcança host.docker.internal:9105; se usar ufw: sudo ufw allow from 172.16.0.0/12 to any port 9105
  OK     gateway auditou as chamadas do chatbot-177
         chat 200: 2, embeddings 200: 3 | tokens: 1693
         aguardando o Tempo indexar os traces (8 s)…
  OK     Tempo recebeu 3 traces do chatbot-177
         trace acd176c6574012d5b99b802654aabee8: chatbot-177 + gateway
  OK     trace ponta a ponta: chatbot → gateway no mesmo trace

==== Resumo ====
  OK: 13   Avisos: 1   Falhas: 0
  Log: logs/chatbot-20261208-163508.log
```

Pontos observados:

- **Citações:** as duas perguntas sobre a resolução foram respondidas com o artigo de origem; a pergunta fora do escopo foi recusada pelo limiar de similaridade (0,80), sem chamar o LLM (só 2 chats para 3 perguntas na auditoria).
- **Rastreabilidade:** cada pergunta gerou um trace com spans do chatbot e do gateway, e a auditoria do gateway registrou as chamadas do `chatbot-177` (2 chats e 3 embeddings, 1.693 tokens).
- **Pendência — aviso do Prometheus:** o firewall do notebook bloqueia o acesso do contêiner ao host na porta 9105, então o alvo `chatbot` fica down e o painel não mostra a taxa de respostas sem evidência. Correção: `sudo ufw allow from 172.16.0.0/12 to any port 9105` e repetir o teste.

## 10. Assistente de terminal sobre a resolução

```
$ ./chat-177.sh
```

Abre o assistente (`chatbot/chat_res177.py`), que usa o mesmo RAG do teste anterior: busca híbrida no pgvector e geração pelo gateway, com a resposta aparecendo enquanto é gerada e, ao final, os artigos usados como fonte, o tempo e os tokens. As 3 últimas trocas entram como contexto da conversa.

| Comando | O que faz |
|---|---|
| `/historico` | lista as perguntas da sessão, com hora, resumo da resposta e fontes |
| `/historico N` | mostra a resposta completa da pergunta N |
| `/limpar` | apaga o histórico da sessão |
| `/ajuda` | mostra os comandos |
| `/sair` | encerra (também `sair` e Ctrl+D) |

O histórico vale só para a sessão e não é gravado em disco.
