# Testa o gateway com o SDK oficial da OpenAI (base_url apontando para o gateway).
# Variáveis: U (URL do gateway /v1), K (chave do chatbot-177), KQ (chave do teste-quota), M (modelo)
# Saída: uma linha "OK ..." ou "FALHA ..." por verificação; código de saída 1 se houver falha.
import os, sys, time, uuid
import openai
from openai import OpenAI

U = os.environ.get("U", "http://127.0.0.1:8080/v1")
M = os.environ.get("M", "ufpi-chat")
c = OpenAI(base_url=U, api_key=os.environ["K"], max_retries=0)
falhas = 0

def verificar(nome, cond, detalhe=""):
    global falhas
    print(("OK    " if cond else "FALHA ") + nome + (f" | {detalhe}" if detalhe else ""), flush=True)
    falhas += 0 if cond else 1

# 1) contrato básico
ids = [m.id for m in c.models.list().data]
verificar("models.list() via SDK", M in ids, str(ids))

marca = "MARCADOR-SIGILOSO-" + uuid.uuid4().hex[:8]
r = c.chat.completions.with_raw_response.create(
    model=M, temperature=0, max_tokens=30,
    messages=[{"role": "user", "content": f"Repita apenas: ok. ({marca})"}])
resp = r.parse()
verificar("chat.completions (sem streaming)", bool(resp.choices[0].message.content),
          f"usage={resp.usage.prompt_tokens}+{resp.usage.completion_tokens}")
verificar("cabeçalhos x-request-id e X-RateLimit-*",
          bool(r.headers.get("x-request-id")) and r.headers.get("x-ratelimit-limit") is not None,
          f"rid={r.headers.get('x-request-id')} limite={r.headers.get('x-ratelimit-limit')} restante={r.headers.get('x-ratelimit-remaining')}")
print("MARCA " + marca)
print("RID " + r.headers.get("x-request-id", ""))

# 2) streaming: chega aos pedaços (TTFT bem menor que o tempo total) e respeita o contrato
t0, ttft, n, sem_choices = time.time(), None, 0, 0
for ch in c.chat.completions.create(model=M, stream=True, max_tokens=120, temperature=0.7,
        messages=[{"role": "user", "content": "Explique em 5 frases o que é um gateway de API."}]):
    if not ch.choices:
        sem_choices += 1
    elif ch.choices[0].delta.content:
        n += 1
        ttft = ttft or time.time() - t0
total = time.time() - t0
verificar("streaming SSE sem acumular (TTFT < 50% do tempo total)", ttft is not None and n >= 3 and ttft < total * 0.5,
          f"{n} pedaços, TTFT={ttft:.2f}s, total={total:.2f}s")
verificar("sem include_usage, nenhum bloco extra sem choices (contrato OpenAI)", sem_choices == 0, f"{sem_choices} blocos")
ult = list(c.chat.completions.create(model=M, stream=True, max_tokens=10, stream_options={"include_usage": True},
                                     messages=[{"role": "user", "content": "Diga oi"}]))[-1]
verificar("com include_usage, o último bloco traz usage", ult.usage is not None,
          f"{ult.usage.total_tokens if ult.usage else None} tokens")

# 3) embeddings
e = c.embeddings.create(model="intfloat/multilingual-e5-base", input="query: trancamento de matrícula")
verificar("embeddings via SDK (768 dimensões)", len(e.data[0].embedding) == 768)

# 4) erros no formato OpenAI → exceções tipadas do SDK
try:
    OpenAI(base_url=U, api_key="chave-errada", max_retries=0).models.list()
    verificar("chave inválida → AuthenticationError (401)", False)
except openai.AuthenticationError as ex:
    verificar("chave inválida → AuthenticationError (401)", ex.status_code == 401, str(ex.body)[:80])

q = OpenAI(base_url=U, api_key=os.environ["KQ"], max_retries=0)
recusada = None
for i in range(7):                                     # limite do teste-quota: 3 req/min
    try:
        q.models.list()
    except openai.RateLimitError as ex:
        recusada = (i + 1, ex.response.headers.get("retry-after")); break
verificar("quota excedida → RateLimitError (429) com Retry-After", recusada is not None and recusada[1] is not None,
          f"recusada na {recusada[0]}ª requisição, Retry-After={recusada[1]}s" if recusada else "nenhuma recusa")

try:
    c.chat.completions.create(model="modelo-inexistente", messages=[{"role": "user", "content": "x"}], max_tokens=5)
    verificar("modelo inexistente → erro do servidor repassado", False)
except openai.APIStatusError as ex:
    verificar("modelo inexistente → erro do servidor repassado", ex.status_code in (400, 404), f"HTTP {ex.status_code}")

sys.exit(1 if falhas else 0)
