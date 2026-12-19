---
name: security
description: Roteador da auditoria de seguranca do mktux-harness. Mostra o estado dos artefatos em .spec/security/ (mapa, inventario, matriz de acesso, sandbox, gates, aprovacao, auditoria, triagem) e avanca um passo da cadeia. Use quando o usuario pedir uma auditoria de seguranca da aplicacao, perguntar em que pe a auditoria esta, ou disser /mktux:security. Nao escreve artefato nenhum por conta propria.
disable-model-invocation: true
---

# mktux — roteador da auditoria de seguranca

Voce e o roteador da auditoria de seguranca. Inspeciona o estado dos
artefatos, reporta, e chama **um** proximo passo. Voce **nunca escreve nem
edita** os artefatos: quem escreve sao as skills `security-*` que voce invoca.

## A cadeia

| Etapa | Skill | Artefatos em `.spec/security/` |
|---|---|---|
| 1 — mapa | `security-recon` | `LIFECYCLE.md`, `enumerate.sh`, `deps-audit.sh`, `SURFACE.md`, `ACCESS.md` |
| 2 — sandbox | `security-sandbox` | `SANDBOX.md`, `sandbox/` (`sandbox.sh`, `compose.yaml`, `.env.sandbox`, `personas.env`, `selftest-mutate.sh`, `APPROVED`) |
| 3 — auditoria | `ralph --audit` (terminal) | `audit/` (`findings/`, `poc/`, `evidence/`, `results/`, `store/`, `deps/`) |
| 4 — triagem | `security-triage` | `REPORT.md`, `DECISIONS.tsv`, `FIXES.md`, `triage/` |

A etapa 3 roda fora da conversa: `ralph --audit`, no terminal, audita o
`SURFACE.md` fase a fase em sessoes frias, roda as provas de conceito no
sandbox aprovado e um verificador independente julga cada check. Rodar de novo
reaproveita as fases cujo codigo nao mudou. A etapa 4 agrupa os achados por
causa raiz, registra a decisao do dev sobre cada um e gera o `FIXES.md`, que o
`ralph` aplica como qualquer plano; a re-auditoria seguinte devolve os
corrigidos como resolvidos.

`.spec/security/` fica fora do git (`.git/info/exclude`): guarda o mapa da
superficie de ataque e provas de conceito funcionais.

## Raiz do plugin

`$CLAUDE_PLUGIN_ROOT` (Claude Code) ou `$PLUGIN_ROOT` (Codex); abaixo,
`<plugin>`. Variavel vazia → localize uma vez:

```bash
find ~/.claude/plugins ~/.codex/plugins -name check-surface.sh -path '*mktux*' 2>/dev/null | head -1
```

## Fluxo

### 1 — Estado

```bash
git rev-parse --is-inside-work-tree || exit 1
for f in LIFECYCLE.md enumerate.sh deps-audit.sh SURFACE.md ACCESS.md; do
  test -f ".spec/security/$f" && echo "presente: $f" || echo "ausente: $f"
done
test -f .spec/security/SURFACE.md && bash <plugin>/scripts/check-surface.sh .spec/security | tail -n 1
sed -n '3p' .spec/security/SURFACE.md 2>/dev/null | grep -oE 'git:[0-9a-f]+'
git rev-parse --short HEAD
for f in SANDBOX.md sandbox/sandbox.sh sandbox/APPROVED; do
  test -f ".spec/security/$f" && echo "presente: $f" || echo "ausente: $f"
done
test -f .spec/security/sandbox/sandbox.sh && bash <plugin>/scripts/check-sandbox.sh .spec/security | tail -n 1
grep -c '^## Phase [0-9]' .spec/security/SURFACE.md 2>/dev/null
ls .spec/security/audit/results/*.tsv 2>/dev/null | wc -l
cat .spec/security/audit/results/*.tsv 2>/dev/null | cut -f2 | sort | uniq -c
for f in REPORT.md DECISIONS.tsv FIXES.md; do
  test -f ".spec/security/$f" && echo "presente: $f" || echo "ausente: $f"
done
test -f .spec/security/REPORT.md && find .spec/security/audit/results -name '*.tsv' -newer .spec/security/REPORT.md 2>/dev/null | head -1
awk -F'\t' '!/^#/ && NF == 8 { n[$2 "/" $8]++ } END { for (k in n) print n[k], k }' .spec/security/DECISIONS.tsv 2>/dev/null
grep -c '^## Phase [0-9]' .spec/security/FIXES.md 2>/dev/null
```

Os dois gates, assim, so leem e conferem: o `check-surface.sh` nunca executa o
`enumerate.sh` nem o `deps-audit.sh`, e o `check-sandbox.sh` sem `--live` nao
sobe container nem roda o `sandbox.sh`. Voce nunca executa nenhum desses
scripts, e nunca passa `--live` nem `--approve`. O `check-triage.sh` nem roda
aqui: o `collect` grava o inventario, e quem o roda e a skill de triagem.

### 2 — Relatorio

Uma tabela so:

| Artefato | Estado |
|---|---|
| `LIFECYCLE.md` | `presente` / `ausente` |
| `enumerate.sh` | idem |
| `deps-audit.sh` | idem |
| `SURFACE.md` | `presente — gate verde` / `presente — gate vermelho` / `ausente` |
| `ACCESS.md` | `presente — <n> celulas sem gabarito` / `ausente` |
| `SANDBOX.md` + `sandbox/` | `aprovado` (`approval=current`) / `aprovacao obsoleta` (`stale`) / `nao aprovado` (`none`) / `gate vermelho` / `ausente` |
| `audit/` | `<n> de <total> fases auditadas — <c> confirmados · <s> suspeitos · <r> rejeitados` / `nao rodada` |
| `REPORT.md` | `presente` / `presente — auditoria mais nova que a triagem` (o `find -newer` imprimiu algo) / `ausente` |
| `DECISIONS.tsv` | `<n> decisoes — <contagem por decisao/status>` / `ausente` |
| `FIXES.md` | `<n> fases` / `ausente` |

Depois da tabela: as linhas `SUMMARY` dos gates, verbatim, e — quando o `git:`
do carimbo do `SURFACE.md` difere do `HEAD` — uma linha dizendo que o codigo
mudou desde o mapa e que entradas novas so entram re-rodando o recon.

### 3 — Proximo passo

Escolha **exatamente uma** acao — vence a primeira regra que casar. Diga em uma
linha qual skill vai chamar e por que, e chame. Dali em diante a skill invocada
e dona da conversa e dos arquivos.

1. **`SURFACE.md` ou `ACCESS.md` ausente** → invoque `security-recon`.
2. **Gate vermelho** → invoque `security-recon`; ela retoma pelo gate e
   corrige com o agent.
3. **`deps_audit=none` ou `deps_audit=invalid` no `SUMMARY`** → invoque
   `security-recon` e diga que ela oferece adicionar a auditoria de
   dependencias sem regerar o resto.
4. **Celulas sem gabarito (`open_cells` acima de zero) e `sandbox/sandbox.sh`
   ausente** → uma pergunta ao dev: responder agora (`security-recon`, retoma
   no CP1b) ou seguir com elas abertas (`security-sandbox`). Celula `?` nao
   bloqueia — a auditoria reporta a entrada como *sem gabarito*. Invoque a que
   o dev escolher.
5. **`sandbox/sandbox.sh` ausente** → invoque `security-sandbox`.
6. **Gate do sandbox vermelho, ou `approval` diferente de `current` no
   `SUMMARY` dele** → invoque `security-sandbox`; ela retoma pelo gate e leva
   ao CP2.
7. **Tudo verde e aprovado, auditoria nao rodada** (nenhum results) → nao
   invoque nada. Diga para rodar, num terminal fora desta sessao (o run e longo
   e roda sozinho):

   ```bash
   ralph --audit --dashboard            # tudo
   ralph --audit --to 3 --dashboard     # um pedaco, para conferir antes
   ```

   Run interrompido retoma do ponto: as fases ja auditadas saem do store.
8. **Auditoria incompleta, e `REPORT.md` ausente ou mais velho que os results**
   → uma pergunta ao dev: completar a auditoria antes (no terminal,
   `ralph --audit --dashboard`, que retoma do ponto) ou triar o que ja foi
   auditado agora (`security-triage`; os achados das fases que faltam entram
   numa triagem seguinte). Invoque a skill se o dev escolher triar.
9. **Auditoria completa, e `REPORT.md` ausente ou mais velho que os results** →
   invoque `security-triage`.
10. **Triagem em dia e `FIXES.md` presente** → nao invoque nada. Diga para rodar
    no terminal, nesta ordem: `ralph .spec/security/FIXES.md --dashboard`
    (aplica as correcoes, um commit por fase), `ralph --audit --dashboard`
    (re-auditoria incremental) e `/mktux:security-triage` (os corrigidos voltam
    como resolvidos).
11. **Triagem em dia, sem `FIXES.md`** → nao invoque nada. Reporte o placar, as
    decisoes e onde estao os achados (`.spec/security/REPORT.md`,
    `audit/findings/`, `audit/evidence/`). Auditoria incompleta → `ralph
    --audit` a completa. Com o codigo mudado desde o mapa, acrescente que
    re-rodar `/mktux:security-recon` atualiza o inventario e que `ralph --audit`
    de novo reanalisa so o que mudou. O `security-auditor` do
    `/mktux:review-phases` ja usa o `ACCESS.md` como gabarito de autorizacao.

**Como invocar.** As skills `security*` so entram a pedido do dev: ficam fora da
lista de skills da sessao e a engine barra a chamada por nome feita por voce
(`disable-model-invocation` no Claude Code, `agents/openai.yaml` no Codex). O
pedido que abriu este roteador cobre a etapa seguinte. Leia o arquivo inteiro e
cumpra-o como se o dev a tivesse chamado:

- `security-recon` → `<plugin>/skills/security-recon/SKILL.md`
- `security-sandbox` → `<plugin>/skills/security-sandbox/SKILL.md`
- `security-triage` → `<plugin>/skills/security-triage/SKILL.md`

Onde o arquivo diz `$ARGUMENTS`, use o contexto que o dev passou ao roteador, ou
vazio. Arquivo ilegivel → recomende a skill pelo nome (`/mktux:security-recon`,
`/mktux:security-sandbox` ou `/mktux:security-triage`): nunca deixe o dev sem
proximo passo.

## Regras

- **Nao escreve nada.** Nenhum Write, nenhum Edit, em nenhum artefato.
- **Um salto por execucao** — no maximo uma skill `security-*` invocada.
- **Nunca executa script gerado** — `enumerate.sh` e `deps-audit.sh` rodam so
  dentro da skill de recon, e o `sandbox.sh` so pelo gate live da skill de
  sandbox, sempre depois de lidos.
- **Nunca roda o `ralph`** — a auditoria e do dev, no terminal.
- **Nao mexe em git** — nunca `add`, `commit` ou `reset`.
