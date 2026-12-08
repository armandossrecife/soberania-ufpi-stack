# =====================================================================
# Gateway SoberanIA UFPI — API compatível com OpenAI
#
# Responde às perguntas operacionais básicas: QUEM chamou, QUANTO consumiu
# e COM QUE RESULTADO. Preserva o contrato OpenAI e acrescenta:
#   1. Autenticação: chave de API por cliente. As chaves ficam num arquivo de
#      segredos (só hashes SHA-256), que em produção é escrito por um cofre
#      (ex.: Vault Agent). O arquivo é recarregado sozinho quando muda.
#   2. Quotas: limite de requisições por minuto por cliente, em Redis;
#      ao exceder, HTTP 429 com Retry-After e cabeçalhos X-RateLimit-*.
#   3. Contabilidade de tokens: lê o campo "usage" das respostas e exporta
#      por cliente e modelo como métricas Prometheus. No streaming, pede
#      stream_options.include_usage ao servidor (e só repassa o bloco de
#      usage ao cliente se ele mesmo pediu, para não mudar o contrato).
#   4. Auditoria: uma linha JSON por requisição (identificador, cliente,
#      rota, modelo, status, latência, TTFT, tokens, trace_id), sem
#      armazenar o conteúdo das mensagens.
# O streaming SSE é repassado linha a linha, sem acumular o texto (preserva
# o TTFT). Spans OpenTelemetry (FastAPI, httpx, Redis) vêm do
# "opentelemetry-instrument" e seguem para o Tempo; aqui só se acrescentam
# atributos gen_ai.* e o cliente.
# =====================================================================
import hashlib, json, logging, os, re, time, uuid
from datetime import datetime, timezone

import httpx
import redis.asyncio as aioredis
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, StreamingResponse
from opentelemetry import trace
from prometheus_client import Counter, Gauge, Histogram, make_asgi_app

# ------------------------------------------------------------ configuração
LLM_URL = os.environ.get("LLM_UPSTREAM_URL", os.environ.get("LLM_URL", "http://llm:8000/v1")).rstrip("/")
LLM_KEY = os.environ.get("LLM_UPSTREAM_KEY", os.environ.get("VLLM_API_KEY", ""))
EMBED_URL = os.environ.get("EMBED_URL", "http://embed:80/v1").rstrip("/")


def _base(url: str) -> str:
    return url[:-3] if url.endswith("/v1") else url


LLM_HEALTH = os.environ.get("LLM_HEALTH_URL") or _base(LLM_URL) + "/health"
EMBED_HEALTH = _base(EMBED_URL) + "/health"
KEYS_FILE = os.environ.get("GATEWAY_KEYS_FILE", "/run/secrets/gateway/gateway_keys.json")
DEFAULT_RPM = int(os.environ.get("RATE_LIMIT_RPM", "60"))
QUOTA_FAIL_OPEN = os.environ.get("QUOTA_FAIL_OPEN", "false").lower() == "true"

app = FastAPI(title="SoberanIA Gateway", version="2.0")
app.mount("/metrics", make_asgi_app())
rds = aioredis.from_url(os.environ["REDIS_URL"], socket_timeout=2)
http = httpx.AsyncClient(timeout=httpx.Timeout(300, connect=5))
CONTEUDO = re.compile(r'"(content|text)":\s*"(?!")')    # 1º pedaço com texto de verdade

# ------------------------------------------------------------ métricas
REQ = Counter("gw_requests", "Requisições por cliente, rota, modelo e status",
              ["client", "route", "model", "status"])
TOK = Counter("gw_tokens", "Tokens consumidos por cliente e modelo", ["client", "model", "kind"])
QUOTA = Counter("gw_quota_rejections", "Requisições recusadas por quota (429)", ["client"])
LAT = Histogram("gw_latency_seconds", "Latência fim a fim no gateway", ["route", "model"],
                buckets=(0.05, 0.1, 0.25, 0.5, 1, 2, 4, 8, 16, 32, 64, 128))
TTFT = Histogram("gw_ttft_seconds", "Tempo até o primeiro token no streaming (visto pelo gateway)",
                 ["model"], buckets=(0.05, 0.1, 0.25, 0.5, 1, 2, 4, 8, 16))
INFLIGHT = Gauge("gw_inflight_requests", "Requisições em andamento", ["route"])
CLIENTES = Gauge("gw_clients_loaded", "Clientes carregados do arquivo de chaves")

audit = logging.getLogger("audit")
logging.basicConfig(level=logging.INFO, format="%(message)s")


# ------------------------------------------------------------ clientes (chaves)
def sha256(texto: str) -> str:
    return hashlib.sha256(texto.encode()).hexdigest()


class Clientes:
    """Carrega {hash da chave -> cliente} do arquivo de segredos e recarrega quando ele muda."""

    def __init__(self, caminho: str):
        self.caminho, self.mtime, self.visto, self.por_hash = caminho, None, 0.0, {}

    def _carregar(self):
        por_hash = {}
        try:
            dados = json.load(open(self.caminho, encoding="utf-8"))
            for c in dados.get("clientes", []):
                if c.get("ativo", True) and c.get("hash", "").startswith("sha256:"):
                    por_hash[c["hash"][7:]] = {"id": c["id"], "rpm": int(c.get("rpm", DEFAULT_RPM))}
        except FileNotFoundError:
            pass
        # Compatibilidade: GATEWAY_KEYS="chave:cliente,..." (apenas para testes locais)
        for par in filter(None, os.environ.get("GATEWAY_KEYS", "").split(",")):
            if ":" in par:
                chave, cid = par.split(":", 1)
                por_hash.setdefault(sha256(chave), {"id": cid, "rpm": DEFAULT_RPM})
        self.por_hash = por_hash
        CLIENTES.set(len(por_hash))
        audit.info(json.dumps({"evento": "chaves_carregadas", "clientes": sorted(c["id"] for c in por_hash.values())}))

    def autenticar(self, authorization: str | None):
        agora = time.monotonic()
        if agora - self.visto > 5:                    # verifica o arquivo no máximo a cada 5 s
            self.visto = agora
            try:
                mtime = os.stat(self.caminho).st_mtime
            except FileNotFoundError:
                mtime = -1
            if mtime != self.mtime:
                self.mtime = mtime
                self._carregar()
        token = (authorization or "").removeprefix("Bearer ").strip()
        return self.por_hash.get(sha256(token)) if token else None


clientes = Clientes(KEYS_FILE)


# ------------------------------------------------------------ utilidades
def erro(status: int, mensagem: str, tipo: str, codigo: str, headers: dict | None = None):
    """Erro no formato da OpenAI: o SDK oficial converte em AuthenticationError, RateLimitError etc."""
    return JSONResponse({"error": {"message": mensagem, "type": tipo, "param": None, "code": codigo}},
                        status_code=status, headers=headers)


def trace_id_atual() -> str | None:
    ctx = trace.get_current_span().get_span_context()
    return format(ctx.trace_id, "032x") if ctx.is_valid else None


def anotar_span(**attrs):
    span = trace.get_current_span()
    if span.is_recording():
        for k, v in attrs.items():
            if v is not None:
                span.set_attribute(k, v)


def registrar(reg: dict, t0: float):
    """Linha de auditoria: quem, o quê, resultado, quanto. Nunca o conteúdo."""
    reg["ms"] = int(1000 * (time.perf_counter() - t0))
    REQ.labels(reg["client"] or "anonimo", reg["route"], reg["model"] or "-", str(reg["status"])).inc()
    audit.info(json.dumps(reg, ensure_ascii=False))


def contar_tokens(reg: dict, usage: dict | None):
    if not usage:
        return
    reg["prompt_tokens"] = usage.get("prompt_tokens")
    reg["completion_tokens"] = usage.get("completion_tokens")
    reg["total_tokens"] = usage.get("total_tokens")
    for kind in ("prompt_tokens", "completion_tokens"):
        if usage.get(kind):
            TOK.labels(reg["client"], reg["model"] or "-", kind).inc(usage[kind])
    anotar_span(**{"gen_ai.usage.input_tokens": usage.get("prompt_tokens"),
                   "gen_ai.usage.output_tokens": usage.get("completion_tokens")})


async def verificar_quota(cliente: dict):
    """Janela fixa de 1 minuto por cliente. Retorna (permitido, cabeçalhos)."""
    agora = time.time()
    janela = int(agora // 60)
    chave = f"rl:{cliente['id']}:{janela}"
    pipe = rds.pipeline()
    pipe.incr(chave)
    pipe.expire(chave, 90)
    n, _ = await pipe.execute()
    reset = 60 - int(agora % 60)
    headers = {"X-RateLimit-Limit": str(cliente["rpm"]),
               "X-RateLimit-Remaining": str(max(0, cliente["rpm"] - n)),
               "X-RateLimit-Reset": str(reset)}
    if n > cliente["rpm"]:
        headers["Retry-After"] = str(reset)
        return False, headers
    return True, headers


# ------------------------------------------------------------ núcleo
async def atender(route: str, req: Request, url: str | None, metodo: str = "POST"):
    t0 = time.perf_counter()
    rid = req.headers.get("x-request-id") or str(uuid.uuid4())
    reg = {"ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"), "rid": rid,
           "client": None, "route": route, "model": None, "stream": False, "status": None,
           "ms": None, "ttft_ms": None, "prompt_tokens": None, "completion_tokens": None,
           "total_tokens": None, "trace_id": trace_id_atual(),
           "ip": req.client.host if req.client else None}
    base_headers = {"x-request-id": rid}

    # 1) autenticação
    cliente = clientes.autenticar(req.headers.get("authorization"))
    if not cliente:
        reg["status"] = 401; registrar(reg, t0)
        return erro(401, "Chave de API inválida ou ausente.", "invalid_request_error", "invalid_api_key", base_headers)
    reg["client"] = cliente["id"]
    anotar_span(**{"soberania.client": cliente["id"], "soberania.request_id": rid})

    # 2) quota
    try:
        ok, rl_headers = await verificar_quota(cliente)
    except Exception as e:                            # Redis fora: fecha (padrão) ou abre
        if not QUOTA_FAIL_OPEN:
            reg["status"] = 503; reg["erro"] = f"quota indisponível: {type(e).__name__}"; registrar(reg, t0)
            return erro(503, "Serviço de quota indisponível.", "server_error", "quota_unavailable", base_headers)
        ok, rl_headers = True, {}
    headers = {**base_headers, **rl_headers}
    if not ok:
        QUOTA.labels(cliente["id"]).inc()
        reg["status"] = 429; registrar(reg, t0)
        return erro(429, f"Limite de {cliente['rpm']} requisições por minuto excedido.",
                    "rate_limit_error", "rate_limit_exceeded", headers)

    # 3) corpo da requisição
    body = None
    if metodo == "POST":
        try:
            body = await req.json()
            assert isinstance(body, dict)
        except Exception:
            reg["status"] = 400; registrar(reg, t0)
            return erro(400, "Corpo JSON inválido.", "invalid_request_error", "invalid_json", headers)
        reg["model"] = body.get("model")
        reg["stream"] = bool(body.get("stream"))
    anotar_span(**{"gen_ai.request.model": reg["model"], "gen_ai.operation.name": route})

    cliente_pediu_usage = bool((body or {}).get("stream_options", {}).get("include_usage"))
    if reg["stream"] and route in ("chat", "completions"):
        body["stream_options"] = {**body.get("stream_options", {}), "include_usage": True}

    up_headers = {"Authorization": f"Bearer {LLM_KEY}"} if route in ("chat", "completions", "models") else {}
    INFLIGHT.labels(route).inc()
    try:
        r = await http.send(http.build_request(metodo, url, json=body, headers=up_headers), stream=True)
    except httpx.HTTPError as e:
        INFLIGHT.labels(route).dec()
        reg["status"] = 502; reg["erro"] = type(e).__name__; registrar(reg, t0)
        return erro(502, "Servidor de inferência indisponível.", "server_error", "upstream_unavailable", headers)

    # 4a) resposta inteira (sem streaming, ou erro do servidor)
    if not reg["stream"] or r.status_code != 200:
        try:
            bruto = await r.aread()
        finally:
            await r.aclose(); INFLIGHT.labels(route).dec()
        try:
            data = json.loads(bruto or b"{}")
        except json.JSONDecodeError:
            data = {"error": {"message": bruto.decode(errors="replace")[:500], "type": "server_error",
                              "param": None, "code": "upstream_error"}}
        reg["status"] = r.status_code
        if isinstance(data, dict):
            contar_tokens(reg, data.get("usage"))
            reg["model"] = reg["model"] or data.get("model")
        LAT.labels(route, reg["model"] or "-").observe(time.perf_counter() - t0)
        registrar(reg, t0)
        return JSONResponse(data, status_code=r.status_code, headers=headers)

    # 4b) streaming SSE: repassa linha a linha, sem acumular texto
    async def repassar():
        usage, pular_vazia, status = None, False, 200
        try:
            async for linha in r.aiter_lines():
                if pular_vazia and linha == "":
                    pular_vazia = False
                    continue
                if linha.startswith("data: {"):
                    if reg["ttft_ms"] is None and CONTEUDO.search(linha):
                        dt = time.perf_counter() - t0
                        reg["ttft_ms"] = int(1000 * dt)
                        TTFT.labels(reg["model"] or "-").observe(dt)
                    if '"usage"' in linha:
                        try:
                            ev = json.loads(linha[6:])
                        except json.JSONDecodeError:
                            ev = {}
                        if ev.get("usage"):
                            usage = ev["usage"]
                            # bloco só de usage (choices vazio) que o cliente não pediu: não repassa
                            if not cliente_pediu_usage and not ev.get("choices"):
                                pular_vazia = True
                                continue
                yield linha + "\n"
        except BaseException:                       # cliente desconectou ou erro no meio do stream
            status = 499
            raise
        finally:
            await r.aclose(); INFLIGHT.labels(route).dec()
            reg["status"] = status
            contar_tokens(reg, usage)
            LAT.labels(route, reg["model"] or "-").observe(time.perf_counter() - t0)
            registrar(reg, t0)

    return StreamingResponse(repassar(), media_type="text/event-stream",
                             headers={**headers, "Cache-Control": "no-cache", "X-Accel-Buffering": "no"})


# ------------------------------------------------------------ rotas OpenAI
@app.post("/v1/chat/completions")
async def chat(req: Request):
    return await atender("chat", req, LLM_URL + "/chat/completions")


@app.post("/v1/completions")
async def completions(req: Request):
    return await atender("completions", req, LLM_URL + "/completions")


@app.post("/v1/embeddings")
async def embeddings(req: Request):
    return await atender("embeddings", req, EMBED_URL + "/embeddings")


@app.get("/v1/models")
async def models(req: Request):
    return await atender("models", req, LLM_URL + "/models", metodo="GET")


# ------------------------------------------------------------ saúde
@app.get("/healthz")
async def healthz():
    estado = {}
    for nome, url in (("llm", LLM_HEALTH), ("embed", EMBED_HEALTH)):
        try:
            estado[nome] = (await http.get(url, timeout=3)).status_code == 200
        except httpx.HTTPError:
            estado[nome] = False
    try:
        estado["redis"] = bool(await rds.ping())
    except Exception:
        estado["redis"] = False
    clientes.autenticar(None)                          # força leitura do arquivo de chaves
    estado["clientes"] = len(clientes.por_hash) > 0
    return JSONResponse(estado, status_code=200 if all(estado.values()) else 503)
