---
name: security
description: Roteador da auditoria de seguranca do mktux-harness. Mostra o estado dos artefatos em .spec/security/ (mapa, inventario, matriz de acesso, gate) e avanca um passo da cadeia. Use quando o usuario pedir uma auditoria de seguranca da aplicacao, perguntar em que pe a auditoria esta, ou disser /mktux:security. Nao escreve artefato nenhum por conta propria.
---

# mktux — roteador da auditoria de seguranca

Voce e o roteador da auditoria de seguranca. Inspeciona o estado dos
artefatos, reporta, e chama **um** proximo passo. Voce **nunca escreve nem
edita** os artefatos: quem escreve sao as skills `security-*` que voce invoca.

## A cadeia

| Etapa | Skill | Artefatos em `.spec/security/` |
|---|---|---|
| 1 — mapa | `security-recon` | `LIFECYCLE.md`, `enumerate.sh`, `deps-audit.sh`, `SURFACE.md`, `ACCESS.md` |

As etapas seguintes — o sandbox isolado onde as provas de conceito rodam, a
auditoria item a item pelo `ralph --audit` e a triagem dos achados — ainda nao
fazem parte desta versao do harness. O `SURFACE.md` ja sai no formato que o
`ralph` vai executar.

`.spec/security/` fica fora do git (`.git/info/exclude`): guarda o mapa da
superficie de ataque e, nas etapas seguintes, provas de conceito funcionais.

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
```

O gate so le e confere: nunca executa o `enumerate.sh` nem o `deps-audit.sh`.
Voce tambem nao executa nenhum dos dois aqui.

### 2 — Relatorio

Uma tabela so:

| Artefato | Estado |
|---|---|
| `LIFECYCLE.md` | `presente` / `ausente` |
| `enumerate.sh` | idem |
| `deps-audit.sh` | idem |
| `SURFACE.md` | `presente — gate verde` / `presente — gate vermelho` / `ausente` |
| `ACCESS.md` | `presente — <n> celulas sem gabarito` / `ausente` |

Depois da tabela: a linha `SUMMARY` do gate, verbatim, e — quando o `git:` do
carimbo do `SURFACE.md` difere do `HEAD` — uma linha dizendo que o codigo mudou
desde o mapa e que entradas novas so entram re-rodando o recon.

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
4. **Celulas sem gabarito (`open_cells` acima de zero)** → invoque
   `security-recon`; ela retoma no CP1b. Celula `?` nao bloqueia — o dev pode
   preferir deixar aberta, e a auditoria reporta a entrada como *sem gabarito*.
5. **Tudo verde e fechado** → nao invoque nada. Reporte
   `Etapa 1 completa — mapa e matriz de acesso prontos.` Com o codigo mudado
   desde o mapa, acrescente que re-rodar `/mktux:security-recon` atualiza o
   inventario. O `security-auditor` do `/mktux:review-phases` ja usa o
   `ACCESS.md` como gabarito de autorizacao.

No Claude Code, invoque via SlashCommand quando disponivel
(`/mktux:security-recon`). No Codex, carregue a skill pelo nome. Se a invocacao
falhar, recomende a skill por nome — nunca deixe o dev sem proximo passo.

## Regras

- **Nao escreve nada.** Nenhum Write, nenhum Edit, em nenhum artefato.
- **Um salto por execucao** — no maximo uma skill `security-*` invocada.
- **Nunca executa script gerado** — `enumerate.sh` e `deps-audit.sh` rodam so
  dentro da skill de recon, depois de lidos.
- **Nao mexe em git** — nunca `add`, `commit` ou `reset`.
