# Chatbot de terminal sobre a Resolução 177/2012 — python chatbot_177.py
import os, psycopg, numpy as np
from pgvector.psycopg import register_vector
from openai import OpenAI
from opentelemetry import trace
from prometheus_client import Counter, start_http_server

tracer = trace.get_tracer("chatbot-177")       # rodar com opentelemetry-instrument
PERG = Counter("rag_perguntas_total", "Perguntas"); SEM = Counter("rag_sem_evidencia_total", "Sem evidência")
api = OpenAI(base_url=os.environ.get("GATEWAY_URL", "http://localhost:8080/v1"),
             api_key=os.environ["GATEWAY_KEY"])
db = psycopg.connect(os.environ["PG_DSN"]); register_vector(db)
SYS = ("Você responde dúvidas sobre o Regulamento dos Cursos de Graduação da UFPI "
       "(Resolução nº 177/2012-CEPEX). Use apenas os trechos fornecidos, cite os "
       "artigos como [Art. N] e, se não houver base, diga que não encontrou.")

def buscar(q, k=4, pool=20, limiar=0.80):     # limiar: calibrar com perguntas reais
    with tracer.start_as_current_span("rag.embed"):
        v = np.array(api.embeddings.create(model="intfloat/multilingual-e5-base",
                                           input=f"query: {q}").data[0].embedding)
    with tracer.start_as_current_span("rag.search") as sp:
        den = db.execute("SELECT id, 1-(emb<=>%s) FROM res177 ORDER BY emb<=>%s LIMIT %s",
                         (v, v, pool)).fetchall()
        lex = db.execute("""SELECT id FROM res177, plainto_tsquery('portuguese',%s) t
                 WHERE tsv @@ t ORDER BY ts_rank(tsv,t) DESC LIMIT %s""", (q, pool)).fetchall()
        rrf = {}                                    # Reciprocal Rank Fusion
        for lst in (den, lex):
            for r, row in enumerate(lst): rrf[row[0]] = rrf.get(row[0], 0) + 1 / (60 + r)
        sim = {i: s for i, s in den}
        ids = [i for i in sorted(rrf, key=rrf.get, reverse=True) if sim.get(i, 1) >= limiar][:k]
        sp.set_attribute("rag.hits", len(ids))
    return db.execute("SELECT artigo, texto FROM res177 WHERE id = ANY(%s)", (ids,)).fetchall()

def responder(q, hist):
    PERG.inc()
    with tracer.start_as_current_span("chat.turn"):
        trechos = buscar(q)
        if not trechos:
            SEM.inc(); return "Não encontrei base na Res. 177/2012."
        ctx = "\n\n".join(f"[{a}] {t}" for a, t in trechos)
        msgs = [{"role": "system", "content": SYS}, *hist[-6:],
                {"role": "user", "content": f"TRECHOS:\n{ctx}\n\nPERGUNTA: {q}"}]
        with tracer.start_as_current_span("llm.generate"):
            out = ""
            for ch in api.chat.completions.create(model="ufpi-chat", messages=msgs,
                                                  temperature=0.1, max_tokens=500, stream=True):
                d = ch.choices[0].delta.content if ch.choices else None
                if d: print(d, end="", flush=True); out += d
        print(); return out

if __name__ == "__main__":
    start_http_server(9105)                         # métricas do chatbot
    hist = []
    while True:
        try:
            q = input("\nPergunta (ENTER sai)> ").strip()
        except EOFError:                            # Ctrl+D ou fim da entrada redirecionada
            break
        if not q:
            break
        r = responder(q, hist)
        if r.startswith("Não encontrei"): print(r)
        hist += [{"role": "user", "content": q}, {"role": "assistant", "content": r}]
