#!/usr/bin/env bash
# Gerencia as chaves de API dos clientes do gateway (secrets/gateway_keys.json).
# O arquivo guarda só o hash SHA-256 de cada chave; a chave aparece UMA vez, na criação.
# O gateway recarrega o arquivo sozinho em até ~5 s (não precisa reiniciar).
# Em produção, este arquivo seria escrito por um cofre de segredos (ex.: Vault Agent).
#
# Uso: ./gerenciar-clientes.sh listar
#      ./gerenciar-clientes.sh adicionar <id-do-cliente> [rpm]   (gera e mostra a chave)
#      ./gerenciar-clientes.sh importar  <id-do-cliente> <chave> [rpm]
#      ./gerenciar-clientes.sh rpm       <id-do-cliente> <novo-rpm>
#      ./gerenciar-clientes.sh revogar   <id-do-cliente>
#      ./gerenciar-clientes.sh reativar  <id-do-cliente>
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
ARQ="secrets/gateway_keys.json"
mkdir -p secrets
python3 - "$ARQ" "$@" <<'PY'
import hashlib, json, os, secrets, sys, tempfile
from datetime import datetime, timezone
arq, args = sys.argv[1], sys.argv[2:]
dados = json.load(open(arq)) if os.path.exists(arq) else {"clientes": []}
cl = {c["id"]: c for c in dados["clientes"]}
agora = datetime.now(timezone.utc).isoformat(timespec="seconds")

def salvar():
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(arq) or ".")
    with os.fdopen(fd, "w") as f:
        json.dump({"clientes": list(cl.values())}, f, ensure_ascii=False, indent=2)
    os.chmod(tmp, 0o644)                  # o gateway roda como outro usuário no contêiner
    os.replace(tmp, arq)                  # troca atômica: o gateway nunca lê arquivo pela metade

def h(chave): return "sha256:" + hashlib.sha256(chave.encode()).hexdigest()
def falha(msg): print("ERRO:", msg, file=sys.stderr); sys.exit(1)

cmd = args[0] if args else "listar"
if cmd == "listar":
    print(f"{'cliente':22} {'rpm':>5}  {'ativo':5}  criado")
    for c in cl.values():
        print(f"{c['id']:22} {c.get('rpm',60):>5}  {'sim' if c.get('ativo',True) else 'não':5}  {c.get('criado','')}")
elif cmd in ("adicionar", "importar"):
    if len(args) < 2: falha("informe o id do cliente")
    cid = args[1]
    if cid in cl and cl[cid].get("ativo", True): falha(f"cliente '{cid}' já existe (use revogar antes)")
    chave = args[2] if cmd == "importar" else "sk-gw-" + secrets.token_hex(24)
    rpm = int(args[3] if cmd == "importar" and len(args) > 3 else (args[2] if cmd == "adicionar" and len(args) > 2 else 60))
    cl[cid] = {"id": cid, "hash": h(chave), "rpm": rpm, "ativo": True, "criado": agora}
    salvar()
    print(f"Cliente '{cid}' {'importado' if cmd == 'importar' else 'criado'} (limite {rpm} req/min).")
    if cmd == "adicionar":
        print(f"Chave (guarde agora; ela não fica salva em lugar nenhum):\n{chave}")
elif cmd == "rpm":
    if len(args) < 3 or args[1] not in cl: falha("uso: rpm <cliente> <n>")
    cl[args[1]]["rpm"] = int(args[2]); salvar(); print(f"'{args[1]}' agora com {args[2]} req/min.")
elif cmd in ("revogar", "reativar"):
    if len(args) < 2 or args[1] not in cl: falha("cliente inexistente")
    cl[args[1]]["ativo"] = cmd == "reativar"; salvar(); print(f"'{args[1]}' {'reativado' if cmd == 'reativar' else 'revogado'}.")
else:
    falha(f"comando desconhecido: {cmd}")
PY
