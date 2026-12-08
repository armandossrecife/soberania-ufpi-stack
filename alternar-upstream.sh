#!/usr/bin/env bash
# Troca o servidor que o gateway usa por trás: vLLM direto ou LiteLLM (com fallback).
# Os clientes não percebem a troca: continuam chamando o gateway com model="ufpi-chat".
# Uso: ./alternar-upstream.sh litellm | vllm
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
definir() { grep -qE "^$1=" .env && sed -i "s|^$1=.*|$1=$2|" .env || echo "$1=$2" >> .env; }
case "${1:-}" in
  litellm)
    docker compose --profile fallback up -d ollama litellm
    definir LLM_UPSTREAM_URL http://litellm:4000/v1
    definir LLM_UPSTREAM_KEY "$(grep -E '^LITELLM_MASTER_KEY=' .env | cut -d= -f2-)"
    definir LLM_HEALTH_URL http://litellm:4000/health/liveliness ;;
  vllm)
    definir LLM_UPSTREAM_URL http://llm:8000/v1
    definir LLM_UPSTREAM_KEY ""
    definir LLM_HEALTH_URL "" ;;
  *) echo "uso: $0 litellm | vllm"; exit 1 ;;
esac
docker compose up -d --force-recreate --no-deps gateway
echo "Gateway agora usa: $(grep -E '^LLM_UPSTREAM_URL=' .env | cut -d= -f2-)"
echo "Confira com: ./subir-por-etapas.sh 10"
