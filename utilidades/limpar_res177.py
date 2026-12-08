# Converte o texto extraído do PDF da Resolução nº 177/2012-CEPEX/UFPI
# (versão consolidada PREG, 20/04/2021) em resolucao_177_2012.txt, pronto
# para o indexar_177.py: um bloco por artigo, cabeçalhos de página e números
# de página removidos, linhas quebradas unidas, notas da PREG anexadas ao artigo
# em que são citadas e a localização (Título/Capítulo/Seção) registrada.
import re, sys

entrada, saida = sys.argv[1], sys.argv[2]
L = open(entrada, encoding="utf-8", errors="replace").read().replace("\r", "").split("\n")
ini = next(i for i, l in enumerate(L) if l.startswith("RESOLUÇÃO Nº177/12-CEPEX"))
fim = next(i for i, l in enumerate(L) if l.startswith("Teresina, 20 de abril de 2021"))
corpo = L[ini + 2: fim + 1]                       # pula "RESOLUÇÃO..." e "(CONSOLIDADA...)"

# 1) separa texto normativo e notas de rodapé; guarda a página de cada linha e nota
texto, notas, pag_nota, nota_atual, em_nota, pag = [], {}, {}, None, False, 0
anterior = ""
for l in corpo:
    if re.fullmatch(r"\d{1,3}", l.strip()):
        if anterior == "":                        # número de página (sempre após linha vazia)
            em_nota = False; pag += 1; anterior = l; continue
        if em_nota:                               # nota de rodapé sem texto no PDF (ex.: 78, 90)
            nota_atual = int(l.strip()); notas[nota_atual] = ""; pag_nota[nota_atual] = pag
            anterior = l; continue
    anterior = l
    if l == " ":                                 # separador do rodapé
        em_nota = True; continue
    if em_nota:
        m = re.match(r"^(\d{1,3}) (.*)", l)
        if m:
            nota_atual = int(m.group(1))
            notas[nota_atual] = re.sub(r"^Nota explicativa da PREG:\s*", "", m.group(2).strip())
            pag_nota[nota_atual] = pag
        elif nota_atual is not None and l.strip():
            notas[nota_atual] += " " + l.strip()
        continue
    if l.strip():
        texto.append((l.rstrip(), pag))
notas = {n: re.sub(r"\s{2,}", " ", t).strip() for n, t in notas.items()}

# 2) une linhas quebradas em unidades (artigo, parágrafo, inciso, alínea, títulos)
INICIO = re.compile(r"^(Art\. ?\d+|§ ?\d+|Parágrafo único|[IVXLC]+ ?[-–]|[a-z]\) |\(Redação|\(Incluíd|\(Revogad|\(Acrescid|\(Alterad|\(Arts\.|"
                    r"TÍTULO [IVXLC]+|CAPÍTULO [IVXLC]+|Seção [IVXLC]+|Subseção [IVXLC]+|Teresina,)")
unidades = []                                    # [texto, {páginas}]
for l, p in texto:
    l = l.strip()
    if INICIO.match(l) or not unidades:
        unidades.append([l, {p}])
    elif l.startswith("A Resolução nº 065/17-CEPEX está disponível") or l == "www.ufpi.br/preg":
        unidades[-1][0] += " " + l; unidades[-1][1].add(p)
    else:
        unidades[-1][0] += " " + l; unidades[-1][1].add(p)
for u in unidades:
    u[0] = re.sub(r"\s{2,}", " ", u[0])
    if u[0].startswith("(Arts. 367 a 377"):
        u[0] = ("Art. 367 a Art. 377 — Derrogados pela Resolução nº 065/17-CEPEX, que regula a revalidação "
                "de diplomas de cursos de graduação expedidos no exterior (texto disponível na página "
                "eletrônica da PREG: www.ufpi.br/preg).")

# 3) estrutura em artigos com localização (Título > Capítulo > Seção > Subseção)
loc = {"TÍTULO": "", "CAPÍTULO": "", "Seção": "", "Subseção": ""}
artigos, atual, notas_titulo = [], None, []
for txt, pags in unidades:
    nivel = next((k for k in loc if txt.startswith(k + " ")), None)
    if nivel:
        m = re.search(r"(?<=[A-Za-zÀ-ÿ])(\d{1,3})$", txt)   # marca de nota no título
        if m and int(m.group(1)) in notas:
            txt = txt[:m.start()]; notas_titulo.append(int(m.group(1)))
        loc[nivel] = txt
        for k in list(loc)[list(loc).index(nivel) + 1:]: loc[k] = ""
        continue
    if txt.startswith("Art.") or atual is None:
        atual = {"linhas": [], "pags": set(), "notas": [], "loc": " > ".join(v for v in loc.values() if v)}
        artigos.append(atual)
    txt = re.sub(r"(?<=curso)\d{1,2}(?=[ ,.;:])", "", txt)   # marca de nota com número errado no PDF
    if txt.startswith("Art.") and notas_titulo:
        atual["notas"] += [n for n in notas_titulo if n not in atual["notas"]]; notas_titulo = []
    atual["linhas"].append(txt); atual["pags"] |= pags

# notas: cada nota está no rodapé da página em que é citada; procura a marca
# (número colado ao fim de uma palavra) nas unidades daquela página
pendentes = []
ja = {n for a in artigos for n in a["notas"]}
for n in sorted(notas):
    if n == 2 or n in ja: continue                          # nota sobre a consolidação: vai no cabeçalho
    pad = re.compile(r"(?<=[A-Za-zÀ-ÿ\)”\"])" + str(n) + r"(?=[\s,.;:)”]|$)")
    candidatos = [a for a in artigos if pag_nota[n] in a["pags"]]
    alvo = None
    for a in candidatos:
        for i, t in enumerate(a["linhas"]):
            if pad.search(t):
                a["linhas"][i] = pad.sub("", t, count=1); alvo = a; break
        if alvo: break
    if alvo is None:                             # marca colada a número de artigo (ex.: "Art. 11442")
        pad2 = re.compile(r"(?<=Art\. )(\d{1,3})" + str(n) + r"(?=[\s,.;:)]|$)")
        for a in candidatos:
            for i, t in enumerate(a["linhas"]):
                m = pad2.search(t)
                if m and int(m.group(1)) <= 388 < int(m.group(1) + str(n)):
                    a["linhas"][i] = t[:m.end(1)] + t[m.end():]; alvo = a; break
            if alvo: break
    if alvo is None and candidatos and notas[n]:
        alvo = candidatos[-1]; pendentes.append(n)
    if alvo is not None and n not in alvo["notas"] and notas[n]:
        alvo["notas"].append(n)

# 4) grava
with open(saida, "w", encoding="utf-8") as f:
    f.write("RESOLUÇÃO Nº 177/2012-CEPEX/UFPI — REGULAMENTO DOS CURSOS REGULARES DE GRADUAÇÃO\n")
    f.write("Versão consolidada pela PREG, atualizada em 20 de abril de 2021.\n")
    f.write("Aviso: " + notas.get(2, "esta consolidação não possui caráter normativo.") + "\n")
    for a in artigos:
        f.write("\n" + "\n".join(a["linhas"]) + "\n")
        if a["loc"]: f.write(f"(Localização: {a['loc']})\n")
        for n in a["notas"]:
            f.write(f"Nota explicativa da PREG: {notas[n]}\n")

nums = [int(re.match(r"Art\. ?(\d+)", a["linhas"][0]).group(1)) for a in artigos if a["linhas"][0].startswith("Art.")]
faltando = sorted(set(range(1, max(nums) + 1)) - set(nums))
repetidos = sorted({n for n in nums if nums.count(n) > 1})
print(f"artigos: {len(nums)} (1..{max(nums)}) | faltando: {faltando} | repetidos: {repetidos}")
print(f"notas vazias no PDF: {[n for n in notas if not notas[n]]}")
print(f"notas: {len(notas)} no rodapé | anexadas: {sum(len(a['notas']) for a in artigos)} | sem marca no texto (anexadas ao artigo da página): {pendentes}")
