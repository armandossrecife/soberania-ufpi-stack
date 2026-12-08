#!/usr/bin/env bash
# Prepara a stack: cria o .env a partir do .env.exemplo, gera senhas/chaves,
# grava o segredo do Prometheus e cria as pastas locais.
# Uso: ./preparar-stack.sh            (rode na pasta do projeto)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

info() { echo -e "\n\033[1;34m==> $*\033[0m"; }
ok()   { echo -e "\033[1;32m$*\033[0m"; }
erro() { echo -e "\033[1;31mERRO: $*\033[0m" >&2; exit 1; }

for f in docker-compose.yml .env.exemplo gateway/main.py db/init/01-res177.sql observability/prometheus.yml gerenciar-clientes.sh; do
  [ -f "$f" ] || erro "$f não encontrado. Rode o script na pasta do projeto."
done

info "1/5 Arquivo .env"
if [ -f .env ]; then
  cp .env ".env.bak.$(date +%Y%m%d%H%M%S)"; ok ".env existente mantido (cópia de segurança criada)."
else
  cp .env.exemplo .env; ok ".env criado a partir de .env.exemplo."
fi

info "2/5 Variáveis novas e segredos ainda marcados como 'gerar'"
# acrescenta ao .env as variáveis do .env.exemplo que ainda não existem (atualização de versões antigas)
while IFS= read -r linha; do
  var="${linha%%=*}"
  [[ "$linha" =~ ^[A-Z_]+= ]] || continue
  grep -qE "^$var=" .env || { echo "$linha" | sed 's/[[:space:]]*#.*$//' >> .env; echo "  $var acrescentada"; }
done < .env.exemplo
sed -i 's/^\([A-Z_]*=[^#]*[^[:space:]#]\)[[:space:]]\+#.*$/\1/' .env   # remove comentários no fim das linhas
gerar() { head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
for VAR in VLLM_API_KEY GATEWAY_KEY TESTE_QUOTA_KEY LITELLM_MASTER_KEY PG_PASS REDIS_PASS GRAFANA_PASS; do
  if grep -qE "^$VAR=(gerar)?[[:space:]]*$" .env; then
    case $VAR in
      VLLM_API_KEY)       V="sk-vllm-$(gerar)" ;;
      GATEWAY_KEY|TESTE_QUOTA_KEY) V="sk-gw-$(gerar)" ;;
      LITELLM_MASTER_KEY) V="sk-litellm-$(gerar)" ;;
      *)                  V="$(gerar)" ;;
    esac
    sed -i "s|^$VAR=.*|$VAR=$V|" .env; echo "  $VAR gerada"
  else
    echo "  $VAR já definida; mantida"
  fi
done
chmod 600 .env

info "3/5 Chaves dos clientes do gateway (secrets/gateway_keys.json, só hashes)"
envv() { grep -E "^$1=" .env | tail -1 | cut -d= -f2-; }
mkdir -p secrets
existe() { [ -f secrets/gateway_keys.json ] && python3 -c "import json,sys; sys.exit(0 if any(c['id']=='$1' for c in json.load(open('secrets/gateway_keys.json'))['clientes']) else 1)"; }
existe chatbot-177 || ./gerenciar-clientes.sh importar chatbot-177 "$(envv GATEWAY_KEY)" "$(envv RATE_LIMIT_RPM)"
existe teste-quota || ./gerenciar-clientes.sh importar teste-quota "$(envv TESTE_QUOTA_KEY)" 3
./gerenciar-clientes.sh listar

info "4/5 Segredo do Prometheus (chave do vLLM para ler /metrics)"
mkdir -p observability/secrets
grep -E '^VLLM_API_KEY=' .env | cut -d= -f2- | tr -d '\n' > observability/secrets/vllm_api_key
chmod 644 observability/secrets/vllm_api_key        # o Prometheus roda como "nobody" no contêiner
ok "observability/secrets/vllm_api_key gravado."

info "5/5 Pastas locais"
mkdir -p "$HOME/.cache/huggingface" "$HOME/.cache/tei" logs adapters chatbot/dados
chmod +x ./*.sh 2>/dev/null || true
ok "Caches: ~/.cache/huggingface (vLLM) e ~/.cache/tei (embeddings)."

echo -e "\n\033[1;32mPronto.\033[0m Próximo passo: ./subir-por-etapas.sh"
echo "Grafana: usuário $(grep '^GRAFANA_USER=' .env | cut -d= -f2-), senha no .env (GRAFANA_PASS)."
