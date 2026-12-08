#!/usr/bin/env python3
"""Teste da stack SoberanIA com o SDK oficial da OpenAI, sempre pelo gateway.

O SDK não sabe que existe um gateway: basta apontar base_url para ele e usar a
chave do cliente (GATEWAY_KEY do .env). Quotas, auditoria e contabilidade de
tokens acontecem no gateway, sem nada especial no código da aplicação.

Uso:
  python testar_sdk_gateway.py                       # roteiro completo
  python testar_sdk_gateway.py "Sua pergunta"        # roteiro com outra pergunta
  python testar_sdk_gateway.py --conversa            # chat interativo no terminal
Variáveis opcionais: GATEWAY_URL (padrão http://localhost:8080/v1) e CHAVE
(chave de outro cliente; padrão GATEWAY_KEY do .env).
"""
import os
import sys
import time
from pathlib import Path

try:
    import openai
    from openai import OpenAI
except ImportError:
    sys.exit("Instale o SDK: pip install openai  (ou use ./testar-sdk-gateway.sh, que cria a .venv)")

PASTA = Path(__file__).resolve().parent
VERDE, AZUL, AMARELO, VERMELHO, FIM = "\033[1;32m", "\033[1;34m", "\033[1;33m", "\033[1;31m", "\033[0m"


def ler_env(caminho: Path) -> dict:
    """Lê KEY=valor do .env sem executá-lo (ignora comentários e aspas)."""
    valores = {}
    if caminho.exists():
        for linha in caminho.read_text(encoding="utf-8").splitlines():
            linha = linha.strip()
            if linha and not linha.startswith("#") and "=" in linha:
                k, v = linha.split("=", 1)
                valores[k.strip()] = v.strip().strip("'\"")
    return valores


ENV = ler_env(PASTA / ".env")
BASE_URL = os.environ.get("GATEWAY_URL", "http://localhost:8080/v1")
CHAVE = os.environ.get("CHAVE") or ENV.get("GATEWAY_KEY", "")
MODELO = ENV.get("SERVED_NAME", "ufpi-chat")
MODELO_EMBED = ENV.get("EMBED_MODEL", "intfloat/multilingual-e5-base")
SISTEMA = ("Você é o assistente acadêmico da UFPI. Responda em português, "
           "de forma objetiva e cordial.")

if not CHAVE:
    sys.exit(f"GATEWAY_KEY não encontrada em {PASTA / '.env'} (rode ./preparar-stack.sh) nem na variável CHAVE.")

# O cliente: só base_url e api_key mudam em relação à API da OpenAI.
cliente = OpenAI(base_url=BASE_URL, api_key=CHAVE, max_retries=0, timeout=120)


def titulo(texto: str) -> None:
    print(f"\n{AZUL}==> {texto}{FIM}")


def ok(texto: str) -> None:
    print(f"{VERDE}OK{FIM}  {texto}")


# ------------------------------------------------------------------ passos
def listar_modelos() -> None:
    titulo("1/6 Modelos disponíveis (models.list)")
    ids = [m.id for m in cliente.models.list()]
    ok(f"{ids}")
    if MODELO not in ids:
        print(f"{AMARELO}AVISO{FIM} o modelo '{MODELO}' não está na lista")


def chat_simples(pergunta: str) -> None:
    titulo("2/6 Chat sem streaming (chat.completions.create)")
    print(f"Pergunta: {pergunta}")
    inicio = time.perf_counter()
    # with_raw_response dá acesso aos cabeçalhos que o gateway acrescenta.
    bruto = cliente.chat.completions.with_raw_response.create(
        model=MODELO, temperature=0.2, max_tokens=300,
        messages=[{"role": "system", "content": SISTEMA},
                  {"role": "user", "content": pergunta}])
    r = bruto.parse()
    dur = time.perf_counter() - inicio
    print(f"\nResposta:\n{r.choices[0].message.content.strip()}\n")
    u = r.usage
    print(f"Tokens: entrada={u.prompt_tokens} saída={u.completion_tokens} total={u.total_tokens}"
          f" | tempo: {dur:.2f}s | {u.completion_tokens / dur:.1f} tokens/s")
    h = bruto.headers
    print(f"x-request-id: {h.get('x-request-id', '—')} | quota: restam "
          f"{h.get('x-ratelimit-remaining', '?')} de {h.get('x-ratelimit-limit', '?')} req/min")


def chat_streaming(pergunta: str) -> None:
    titulo("3/6 Chat com streaming e include_usage (texto aparece enquanto é gerado)")
    inicio = time.perf_counter()
    ttft, pedacos, uso = None, 0, None
    fluxo = cliente.chat.completions.create(
        model=MODELO, temperature=0.2, max_tokens=300, stream=True,
        stream_options={"include_usage": True},
        messages=[{"role": "system", "content": SISTEMA},
                  {"role": "user", "content": pergunta}])
    print("Resposta:")
    for bloco in fluxo:
        if bloco.usage:               # último bloco: choices vazio, só usage
            uso = bloco.usage
        for escolha in bloco.choices:
            texto = escolha.delta.content or ""
            if texto:
                if ttft is None:
                    ttft = time.perf_counter() - inicio
                pedacos += 1
                print(texto, end="", flush=True)
    total = time.perf_counter() - inicio
    print(f"\n\nPedaços: {pedacos} | TTFT: {ttft or 0:.2f}s | tempo total: {total:.2f}s")
    if uso:
        print(f"Tokens (include_usage): entrada={uso.prompt_tokens} saída={uso.completion_tokens}"
              f" | {uso.completion_tokens / total:.1f} tokens/s")


def embeddings() -> None:
    titulo("4/6 Embeddings (embeddings.create)")
    e = cliente.embeddings.create(model=MODELO_EMBED,
                                  input=["query: limite de faltas para aprovação",
                                         "passage: frequência mínima de 75% nas aulas"])
    a, b = e.data[0].embedding, e.data[1].embedding
    cos = sum(x * y for x, y in zip(a, b)) / (sum(x * x for x in a) ** .5 * sum(y * y for y in b) ** .5)
    ok(f"{len(e.data)} vetores de {len(a)} dimensões | similaridade pergunta × trecho: {cos:.3f}")


def erro_autenticacao() -> None:
    titulo("5/6 Chave inválida → openai.AuthenticationError")
    ruim = OpenAI(base_url=BASE_URL, api_key="sk-chave-invalida", max_retries=0)
    try:
        ruim.models.list()
        print(f"{VERMELHO}FALHA{FIM} o gateway aceitou uma chave inválida")
    except openai.AuthenticationError as e:
        msg = e.body.get("message") if isinstance(e.body, dict) else e.message
        ok(f"HTTP {e.status_code}: {msg}")


def erro_modelo() -> None:
    titulo("6/6 Modelo inexistente → erro do servidor repassado pelo gateway")
    try:
        cliente.chat.completions.create(model="modelo-que-nao-existe",
                                        messages=[{"role": "user", "content": "oi"}], max_tokens=5)
        print(f"{AMARELO}AVISO{FIM} o servidor aceitou um modelo inexistente")
    except openai.APIStatusError as e:
        ok(f"HTTP {e.status_code} ({type(e).__name__})")


# ------------------------------------------------------------------ conversa
def conversa() -> None:
    """Chat interativo com histórico; 'sair' ou Ctrl+D encerra."""
    print(f"Conversa com {MODELO} via {BASE_URL} ('sair' para encerrar)")
    historico = [{"role": "system", "content": SISTEMA}]
    while True:
        try:
            pergunta = input(f"\n{VERDE}Você:{FIM} ").strip()
        except (EOFError, KeyboardInterrupt):
            print()
            break
        if pergunta.lower() in {"sair", "exit", "quit"}:
            break
        if not pergunta:
            continue
        historico.append({"role": "user", "content": pergunta})
        print(f"{AZUL}Assistente:{FIM} ", end="", flush=True)
        resposta, uso = [], None
        try:
            for bloco in cliente.chat.completions.create(
                    model=MODELO, messages=historico, temperature=0.3, max_tokens=500,
                    stream=True, stream_options={"include_usage": True}):
                uso = bloco.usage or uso
                for escolha in bloco.choices:
                    if escolha.delta.content:
                        resposta.append(escolha.delta.content)
                        print(escolha.delta.content, end="", flush=True)
        except openai.RateLimitError as e:
            espera = e.response.headers.get("retry-after", "?")
            print(f"\n{AMARELO}Quota excedida; tente de novo em {espera}s.{FIM}")
            historico.pop()
            continue
        historico.append({"role": "assistant", "content": "".join(resposta)})
        if uso:
            print(f"\n{AMARELO}[{uso.prompt_tokens}+{uso.completion_tokens} tokens]{FIM}", end="")
        print()


# ------------------------------------------------------------------ principal
def main() -> int:
    args = sys.argv[1:]
    print(f"Gateway: {BASE_URL} | modelo: {MODELO} | chave do cliente: {CHAVE[:10]}…")
    try:
        if args and args[0] == "--conversa":
            conversa()
            return 0
        pergunta = " ".join(args) or "Olá! Quem é você? Responda em duas frases."
        listar_modelos()
        chat_simples(pergunta)
        chat_streaming(pergunta)
        embeddings()
        erro_autenticacao()
        erro_modelo()
    except openai.APIConnectionError:
        print(f"{VERMELHO}ERRO{FIM} gateway inacessível em {BASE_URL}. Veja: docker compose ps gateway")
        return 1
    except openai.AuthenticationError:
        print(f"{VERMELHO}ERRO{FIM} chave do cliente recusada. Confira: ./gerenciar-clientes.sh listar")
        return 1
    except openai.RateLimitError as e:
        print(f"{VERMELHO}ERRO{FIM} quota excedida (429); Retry-After: "
              f"{e.response.headers.get('retry-after', '?')}s")
        return 1
    except openai.APIStatusError as e:
        print(f"{VERMELHO}ERRO{FIM} HTTP {e.status_code}: {e.message}")
        return 1
    print(f"\n{VERDE}Teste com o SDK da OpenAI pelo gateway concluído com sucesso.{FIM}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
