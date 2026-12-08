#!/usr/bin/env python3
"""Assistente de terminal sobre a Resolução nº 177/2012-CEPEX/UFPI.

Usa o serviço de RAG da stack: busca híbrida no pgvector (função buscar() do
chatbot_177.py) + geração pelo gateway (modelo ufpi-chat), com a resposta
aparecendo enquanto é gerada.

Comandos:  /historico [N]  lista as perguntas e respostas (N mostra a resposta completa)
           /limpar         apaga o histórico da sessão
           /ajuda          mostra os comandos
           /sair           encerra (também: sair, Ctrl+D)
Rode pelo ./chat-177.sh na raiz do projeto, que prepara o ambiente.
"""
import os
import socket
import sys
import textwrap
import time
from datetime import datetime

try:
    import readline  # noqa: F401  (setas e histórico de digitação no input)
except ImportError:
    pass

import openai
from opentelemetry import trace

import chatbot_177 as rag            # reaproveita conexão, busca híbrida e prompt

AZUL, VERDE, AMARELO, VERMELHO, CINZA, NEG, FIM = (
    "\033[1;34m", "\033[1;32m", "\033[1;33m", "\033[1;31m", "\033[90m", "\033[1m", "\033[0m")
MODELO = os.environ.get("SERVED_NAME", "ufpi-chat")
LARGURA = 100
tracer = trace.get_tracer("chat-res177")
historico = []          # [{n, hora, pergunta, resposta, artigos, segundos, tokens}]


def ajuda() -> None:
    print(f"""{CINZA}Comandos:
  /historico       lista as perguntas e respostas desta sessão
  /historico N     mostra a resposta completa da pergunta N
  /limpar          apaga o histórico
  /ajuda           mostra esta ajuda
  /sair            encerra (também: sair, Ctrl+D){FIM}""")


def listar_historico(arg: str) -> None:
    if not historico:
        print(f"{CINZA}Nenhuma pergunta feita ainda.{FIM}")
        return
    if arg:
        if not arg.isdigit() or not 1 <= int(arg) <= len(historico):
            print(f"{AMARELO}Use /historico N, com N entre 1 e {len(historico)}.{FIM}")
            return
        h = historico[int(arg) - 1]
        print(f"\n{NEG}#{h['n']} [{h['hora']}] {h['pergunta']}{FIM}")
        print("\n".join(textwrap.fill(par, LARGURA) for par in h["resposta"].split("\n")))
        tok = f" | {h['tokens']} tokens" if h["tokens"] else ""
        print(f"{CINZA}Fontes: {', '.join(h['artigos']) or '—'} | {h['segundos']:.1f}s{tok}{FIM}")
        return
    n = len(historico)
    print(f"\n{NEG}Histórico da sessão ({n} pergunta{'s' if n > 1 else ''}){FIM}")
    for h in historico:
        resumo = " ".join(h["resposta"].split())
        resumo = resumo if len(resumo) <= 160 else resumo[:157] + "…"
        print(f"\n{AZUL}#{h['n']} [{h['hora']}]{FIM} {NEG}{h['pergunta']}{FIM}")
        print(textwrap.indent(textwrap.fill(resumo, LARGURA - 4), "    "))
        print(f"    {CINZA}Fontes: {', '.join(h['artigos']) or '—'} | {h['segundos']:.1f}s{FIM}")
    print(f"\n{CINZA}/historico N mostra a resposta completa.{FIM}")


def perguntar(pergunta: str) -> None:
    inicio = time.perf_counter()
    with tracer.start_as_current_span("chat.turn") as span:
        rag.PERG.inc()
        print(f"{CINZA}buscando na resolução…{FIM}", end="\r", flush=True)
        trechos = rag.buscar(pergunta)
        print(" " * 30, end="\r")
        artigos = sorted({a for a, _ in trechos}, key=lambda a: int(a.split()[-1]))
        span.set_attribute("rag.hits", len(trechos))

        print(f"{VERDE}Assistente:{FIM} ", end="", flush=True)
        if not trechos:
            rag.SEM.inc()
            resposta, tokens = ("Não encontrei base na Resolução 177/2012 para responder. "
                                "Tente reformular a pergunta com termos do regulamento."), None
            print(resposta)
        else:
            ctx = "\n\n".join(f"[{a}] {t}" for a, t in trechos)
            anteriores = []
            for h in historico[-3:]:                      # contexto curto da conversa
                anteriores += [{"role": "user", "content": h["pergunta"]},
                               {"role": "assistant", "content": h["resposta"]}]
            msgs = [{"role": "system", "content": rag.SYS}, *anteriores,
                    {"role": "user", "content": f"TRECHOS:\n{ctx}\n\nPERGUNTA: {pergunta}"}]
            partes, tokens = [], None
            fluxo = rag.api.chat.completions.create(
                model=MODELO, messages=msgs, temperature=0.1, max_tokens=500,
                stream=True, stream_options={"include_usage": True})
            for bloco in fluxo:
                if bloco.usage:
                    tokens = bloco.usage.total_tokens
                for escolha in bloco.choices:
                    texto = escolha.delta.content or ""
                    partes.append(texto)
                    print(texto, end="", flush=True)
            print()
            resposta = "".join(partes).strip()
    dur = time.perf_counter() - inicio
    print(f"{CINZA}Fontes: {', '.join(artigos) or '—'} | {dur:.1f}s"
          f"{f' | {tokens} tokens' if tokens else ''}{FIM}")
    historico.append({"n": len(historico) + 1, "hora": datetime.now().strftime("%H:%M:%S"),
                      "pergunta": pergunta, "resposta": resposta, "artigos": artigos,
                      "segundos": dur, "tokens": tokens})


def iniciar_metricas() -> None:
    """Expõe as métricas na porta 9105 (alvo 'chatbot' do Prometheus), se livre."""
    with socket.socket() as s:
        if s.connect_ex(("127.0.0.1", 9105)) == 0:
            return                                       # outro chatbot já usa a porta
    rag.start_http_server(9105)


def main() -> int:
    iniciar_metricas()
    n = rag.db.execute("SELECT count(*), count(DISTINCT artigo) FROM res177").fetchone()
    if not n[0]:
        print(f"{VERMELHO}O índice está vazio. Rode ./indexar-177.sh na raiz do projeto.{FIM}")
        return 1
    print(f"{NEG}Assistente da Resolução nº 177/2012-CEPEX/UFPI{FIM} "
          f"{CINZA}(Regulamento dos Cursos de Graduação){FIM}")
    print(f"{CINZA}Índice: {n[0]} trechos de {n[1]} artigos | modelo: {MODELO} via gateway{FIM}")
    ajuda()
    while True:
        try:
            entrada = input(f"\n{AZUL}Você:{FIM} ").strip()
        except (EOFError, KeyboardInterrupt):
            print()
            break
        if not entrada:
            continue
        cmd, _, arg = entrada.partition(" ")
        cmd = cmd.lower()
        if cmd in ("/sair", "sair", "/exit", "exit", "/quit", "quit"):
            break
        if cmd in ("/historico", "/histórico", "/h"):
            listar_historico(arg.strip())
        elif cmd == "/limpar":
            historico.clear(); print(f"{CINZA}Histórico apagado.{FIM}")
        elif cmd in ("/ajuda", "/help", "/?"):
            ajuda()
        elif cmd.startswith("/"):
            print(f"{AMARELO}Comando desconhecido: {cmd}. Digite /ajuda.{FIM}")
        else:
            try:
                perguntar(entrada)
            except openai.RateLimitError as e:
                print(f"\n{AMARELO}Quota do cliente excedida; tente em "
                      f"{e.response.headers.get('retry-after', '?')}s.{FIM}")
            except openai.APIConnectionError:
                print(f"\n{VERMELHO}Gateway inacessível em localhost:8080.{FIM}")
            except openai.APIStatusError as e:
                print(f"\n{VERMELHO}Erro do gateway: HTTP {e.status_code}.{FIM}")
            except KeyboardInterrupt:
                print(f"\n{CINZA}(resposta interrompida){FIM}")
    print(f"{CINZA}Sessão encerrada: {len(historico)} pergunta(s).{FIM}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
