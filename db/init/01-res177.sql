-- Executado apenas na primeira criação do volume pgdata
CREATE EXTENSION IF NOT EXISTS vector;

CREATE TABLE IF NOT EXISTS res177 (
    id      serial PRIMARY KEY,
    artigo  text NOT NULL,
    texto   text NOT NULL,
    emb     vector(768) NOT NULL,                 -- multilingual-e5-base
    tsv     tsvector GENERATED ALWAYS AS (to_tsvector('portuguese', texto)) STORED,
    versao  text DEFAULT 'consolidada-2018',
    criado  timestamptz DEFAULT now()
);
CREATE INDEX IF NOT EXISTS res177_hnsw ON res177 USING hnsw (emb vector_cosine_ops);
CREATE INDEX IF NOT EXISTS res177_tsv  ON res177 USING gin (tsv);

-- Eventos de qualidade (feedback, respostas sem evidência) para o painel
CREATE TABLE IF NOT EXISTS eventos_qualidade (
    id        bigserial PRIMARY KEY,
    trace_id  text,
    tipo      text NOT NULL,                      -- 'sem_evidencia' | 'feedback_pos' | 'feedback_neg'
    criado    timestamptz DEFAULT now()
);
