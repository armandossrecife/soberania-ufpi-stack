# Indexa a Resolução nº 177/2012-CEPEX/UFPI por artigo (um trecho por artigo;
# artigos longos viram janelas de 1700 caracteres com sobreposição de 200).
# Uso: python indexar_177.py [arquivo.txt] [--reindexar]
#   sem --reindexar, não faz nada se a tabela já tiver trechos (evita duplicar)
# Os embeddings vão em lotes pelo gateway: ~26 requisições em vez de ~400,
# o que cabe na quota de requisições/min do cliente chatbot-177.
import os, re, sys, time
import psycopg
from pgvector.psycopg import register_vector
from openai import OpenAI

GATEWAY = os.environ.get("GATEWAY_URL", "http://localhost:8080/v1")
MODELO = os.environ.get("EMBED_MODEL", "intfloat/multilingual-e5-base")
VERSAO = os.environ.get("RES177_VERSAO", "consolidada-2021")
LOTE = int(os.environ.get("LOTE_EMBED", "16"))       # TEI aceita até 32 por requisição

args = [a for a in sys.argv[1:] if not a.startswith("--")]
reindexar = "--reindexar" in sys.argv
arq = args[0] if args else "dados/resolucao_177_2012.txt"

api = OpenAI(base_url=GATEWAY, api_key=os.environ["GATEWAY_KEY"], max_retries=5)
db = psycopg.connect(os.environ["PG_DSN"], autocommit=True)
db.execute("CREATE EXTENSION IF NOT EXISTS vector"); register_vector(db)
db.execute("""CREATE TABLE IF NOT EXISTS res177 (id serial PRIMARY KEY, artigo text NOT NULL,
  texto text NOT NULL, emb vector(768) NOT NULL, tsv tsvector GENERATED ALWAYS AS
  (to_tsvector('portuguese', texto)) STORED, versao text, criado timestamptz DEFAULT now())""")
db.execute("CREATE INDEX IF NOT EXISTS res177_hnsw ON res177 USING hnsw (emb vector_cosine_ops)")
db.execute("CREATE INDEX IF NOT EXISTS res177_tsv ON res177 USING gin (tsv)")

existentes = db.execute("SELECT count(*) FROM res177").fetchone()[0]
if existentes and not reindexar:
    print(f"{existentes} trechos já indexados; nada a fazer (use --reindexar para refazer).")
    sys.exit(0)

texto = open(arq, encoding="utf-8").read()
trechos = []
for art in (a.strip() for a in re.split(r"\n(?=Art\.\s*\d+)", texto)):
    if not art.startswith("Art."):
        continue                                       # cabeçalho/aviso antes do Art. 1º
    num = re.match(r"Art\.\s*(\d+)", art).group(1)
    for i in range(0, len(art), 1500):
        trechos.append((f"Art. {num}", art[i:i + 1700]))
if not trechos:
    sys.exit(f"Nenhum artigo encontrado em {arq} (as linhas devem começar com 'Art. N').")

inicio = time.time()
linhas = []
for i in range(0, len(trechos), LOTE):
    lote = trechos[i:i + LOTE]
    r = api.embeddings.create(model=MODELO, input=[f"passage: {t}" for _, t in lote])
    for (artigo, t), e in zip(lote, sorted(r.data, key=lambda d: d.index)):
        linhas.append((artigo, t, e.embedding, VERSAO))
    if sys.stdout.isatty():
        print(f"\r  embeddings: {len(linhas)}/{len(trechos)}", end="", flush=True)
if sys.stdout.isatty():
    print()

with db.transaction():                                 # troca o conteúdo de uma vez
    if reindexar:
        db.execute("TRUNCATE res177 RESTART IDENTITY")
    with db.cursor() as cur:
        cur.executemany("INSERT INTO res177 (artigo, texto, emb, versao) VALUES (%s,%s,%s,%s)", linhas)
total = db.execute("SELECT count(*) FROM res177").fetchone()[0]
artigos = db.execute("SELECT count(DISTINCT artigo) FROM res177").fetchone()[0]
print(f"{total} trechos indexados ({artigos} artigos) em {time.time() - inicio:.1f}s")
