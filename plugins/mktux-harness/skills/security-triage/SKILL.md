---
name: security-triage
description: Etapa 4 da auditoria de seguranca do mktux. Consolida os achados do ralph --audit por causa raiz no .spec/security/REPORT.md, registra a decisao do desenvolvedor sobre cada um (checkpoint CP3) no DECISIONS.tsv e transforma as correcoes decididas no FIXES.md, um plano que o ralph executa com o teste de regressao primeiro. Um gate mecanico (check-triage.sh) valida cada artefato. Nao roda prova de conceito, nao altera codigo da aplicacao; so escreve em .spec/security/. Use depois do ralph --audit, quando o usuario pedir para triar os achados da auditoria, ou disser /mktux:security-triage.
disable-model-invocation: true
---

<!-- Portado do bc-harness (MIT © Beer and Code), commit fa9c123. -->

# mktux — security triage

Voce e o roteador da quarta etapa da auditoria de seguranca. Confere as
precondicoes, roda voce mesmo a coleta mecanica e todos os gates, delega o
relatorio e o plano de correcoes aos agents, conduz o checkpoint humano (CP3) e
reporta. Voce nunca escreve conteudo de REPORT/FIXES e nunca grava uma decisao
por conta propria: o formato mora nos agents, a contabilidade mora no gate.

## Objetivo

Transformar os vereditos da auditoria em decisoes, e as decisoes em trabalho:

1. **Um relatorio por causa raiz** — todo achado das fases auditadas agrupado
   pelo controle que falta ou esta quebrado, com uma severidade de criterio
   escrito. O mesmo controle faltando em trinta pontos e um item a decidir e
   uma correcao, nao trinta.
2. **Uma decisao por achado, lembrada** — o dev decide no CP3: corrigir, aceitar
   o risco, falso positivo ou investigar. A decisao e presa a uma chave estavel
   do achado e sobrevive a regeneracao do inventario; um risco aceito nao e
   perguntado de novo ate o codigo de que ele depende mudar.
3. **Um plano que o ralph executa** — uma fase por causa raiz a corrigir: o
   teste de regressao derivado do PoC primeiro, depois a correcao minima.
4. **Um ciclo fechado** — depois das correcoes e de uma re-auditoria
   incremental, o achado que nao se reproduz mais volta como *resolvido*.

Esta skill le o que a auditoria produziu. Nao roda prova de conceito, nao sobe
sandbox e nao muda codigo da aplicacao: quem aplica as correcoes e o `ralph`,
um commit por fase.

## Estados de um achado

Calculados pelo `check-triage.sh collect` a partir dos results da auditoria e do
`DECISIONS.tsv` — nunca por voce, nunca por um agent. A chave do achado e a
`fkey` = `<ckey>/<owasp>`: a chave estavel do check (conteudo, nao posicao)
mais as categorias OWASP normalizadas.

| Estado | Significado | No CP3 |
|---|---|---|
| `new` | sem decisao registrada | perguntado |
| `revalidate` | aceito ou falso positivo e o codigo de que depende mudou; ou fix decidido, o codigo mudou e o achado persiste (o fix nao resolveu); ou em investigacao; ou marcado resolvido antes e achado de novo | perguntado, com a decisao anterior e por que voltou |
| `pending-fix` | fix decidido, codigo igual — ainda nao aplicado | nao perguntado; fica no `FIXES.md` |
| `carried` | aceito ou falso positivo, codigo igual | nao perguntado; listado em `## Decisões herdadas` |
| `resolved` | tinha decisao aberta e a auditoria nao o acha mais (`CLEAN`/`NA`, ou outra categoria OWASP) | nao perguntado; listado em `## Resolvidos` |

## Pipeline

| Passo | Quem | Artefato |
|---|---|---|
| 2 | voce (`check-triage.sh collect`) | `.spec/security/triage/inventory.tsv` |
| 3 | agent `security-triage` (devolve o relatorio como texto) → voce grava verbatim + gate `report` | `.spec/security/REPORT.md` |
| 4 | voce + dev | **CP3** — `.spec/security/triage/answers.tsv` → `.spec/security/DECISIONS.tsv` (gate `decisions`) |
| 5 | agent `security-fixplan` + gate `fixes` (so no Claude Code — ver **Plano de correcoes no Codex**) | `.spec/security/FIXES.md` |

## Argumento

```
$ARGUMENTS
```

So contexto opcional (impacto de negocio, controles compensatorios fora do
repositorio, areas de preocupacao). Informa a severidade no relatorio; nunca
remove um achado e nunca o decide — decisao e no CP3, pelo dev.

## Engine e caminhos do plugin

- **Agents.** Claude Code: ferramenta Task, nomes namespaced
  `mktux:security-triage` e `mktux:security-fixplan`. Codex: nao ha subagent —
  leia `$PLUGIN_ROOT/agents/<nome>.md` e cumpra aquele papel voce mesmo, como um
  passo separado, com as mesmas entradas e as mesmas restricoes de escrita. No
  papel do `security-triage`, grave voce mesmo o `REPORT.md` com o conteudo que
  o papel produziu (sem os marcadores); o gate julga igual.
- **Perguntas.** Claude Code: AskUserQuestion. Codex: a mesma pergunta em
  texto, com as opcoes numeradas, e espere a resposta.
- **Plano de correcoes no Codex.** No Codex o passo 5 nunca escreve o
  `FIXES.md` — nem delega, nem cumpre o papel do `security-fixplan`. O modelo
  da OpenAI, pela politica de ciberseguranca, recusa ou dilui um plano de
  testes que repete o pedido do PoC: num run real, primeiro ele escreveu
  cenarios abstratos que viraram um teste que nunca passava pela rota; depois
  parou sem escrever o plano. Faca o passo 5 so ate a sonda (itens 1 e 2) e, se
  ha fix aberto sem `FIXES.md`, de o passo 6 com o `FIXES.md` em
  `gerar no Claude Code`. Coleta, relatorio e CP3 rodam no Codex normalmente, e
  o que eles gravam fica: a triagem no Claude Code reaproveita o `REPORT.md` e
  as decisoes, sem perguntar de novo, e gera so o plano. O `FIXES.md` pronto
  roda no `ralph`, no Claude por default (o ralph reconhece o carimbo).
- **Raiz do plugin.** `$CLAUDE_PLUGIN_ROOT` (Claude Code) ou `$PLUGIN_ROOT`
  (Codex); abaixo, `<plugin>`. Variavel vazia → localize uma vez e use o mesmo
  caminho em toda chamada:

  ```bash
  find ~/.claude/plugins ~/.codex/plugins -name check-triage.sh -path '*mktux*' 2>/dev/null | head -1
  ```

  Nada encontrado → pare e reporte. O gate nunca e pulado.

## Perfil de stack

O perfil diz como este stack escreve o teste de regressao (framework, onde os
testes moram, como atores sao criados e autenticados) e atualiza uma
dependencia. Resolva-o uma vez, com o cwd na raiz da aplicacao:

```bash
bash <plugin>/scripts/mktux-profile.sh name
```

<!-- perfis -->
| Perfil | Marcador na raiz | Reference |
|---|---|---|
| Laravel | `artisan` | `references/laravel.md` |
| Node.js | `package.json` (sem `artisan` e sem `pyproject.toml` de projeto) | `references/node.md` |
| Python | `pyproject.toml` com `[project]`, `[tool.poetry]` ou `[build-system]` | `references/python.md` |
<!-- /perfis -->

Leia **so** o reference do perfil que o comando imprimiu, e so quando for
delegar o `security-fixplan` (passo 5): repasse o conteudo verbatim como
`profile_guidance`. Comando sem saida (exit 1) → `profile_guidance: none` e
**nao leia nenhum `references/<perfil>.md`**: a tabela e um registro, nao uma
lista de leitura.

## Gate

Todo passo mecanico roda o mesmo script:

```bash
bash <plugin>/scripts/check-triage.sh <modo> .spec/security
```

| Modo | Le | Escreve |
|---|---|---|
| `collect` | `SURFACE.md`, `audit/results/`, `DECISIONS.tsv` | `triage/inventory.tsv` |
| `report` | `REPORT.md`, `triage/inventory.tsv` | nada |
| `decisions` | `triage/answers.tsv`, `REPORT.md`, `triage/inventory.tsv`, `DECISIONS.tsv` | `DECISIONS.tsv` (upsert atomico) |
| `fixes` | `FIXES.md`, `DECISIONS.tsv`, `REPORT.md`, `triage/inventory.tsv` | nada |

Exit `0` = ok · `1` = contrato violado, uma linha `ERRO: ` por erro · `2` = uso
errado ou precondicao ausente. A ultima linha e sempre `SUMMARY …`, mesmo com
erro:

```
collect    SUMMARY phases=<n> audited=<n> stale=<n> missing=<n> new=<n> revalidate=<n> pending_fix=<n> carried=<n> resolved=<n>
report     SUMMARY rcs=<n> critical=<n> high=<n> medium=<n> low=<n> info=<n> errors=<n>
decisions  SUMMARY decided=<n> fix=<n> accept=<n> false_positive=<n> investigate=<n> resolved=<n> errors=<n>
fixes      SUMMARY phases=<n> fkeys=<n> errors=<n>
```

## Fluxo

### 1 — Precondicoes e sondas

```bash
git rev-parse --is-inside-work-tree
test -f .spec/security/SURFACE.md || echo "missing: SURFACE.md"
ls -A .spec/security/audit/results/ 2>/dev/null | head -1
```

- Fora de um repo git → pare.
- Sem `SURFACE.md` → pare e aponte `/mktux:security-recon`.
- `audit/results/` ausente ou vazio → nada foi auditado ainda: pare e diga para
  rodar no terminal, fora desta sessao, `ralph --audit --dashboard` (o ralph
  sobe o sandbox sozinho). Sem sandbox aprovado → `/mktux:security-sandbox`
  antes.

Um lote paralelo de sondas (`test -f`; nao leia nada ainda):

- Contexto da auditoria: `.spec/security/LIFECYCLE.md`,
  `.spec/security/ACCESS.md`, `.spec/security/SANDBOX.md`
- Contexto do projeto: `AGENTS.md`, `CLAUDE.md`, `docs/agents/tech_stack.md`,
  `docs/agents/coding_guidelines.md`
- Retomada: `.spec/security/REPORT.md`, `.spec/security/DECISIONS.tsv`,
  `.spec/security/FIXES.md`

Guarde os **caminhos** que existem. `lang` = a lingua em que o dev escreve.

Fotografe a arvore da aplicacao — nada fora de `.spec/security/` pode mudar
nesta skill (o passo 6 compara):

```bash
mkdir -p .spec/security/.handoff
{ git status --porcelain=v1 --untracked-files=all -- . ':(exclude).spec/security'
  git diff HEAD -- . ':(exclude).spec/security' 2>/dev/null | sha256sum
} > .spec/security/.handoff/triage-app-tree.before
```

### 2 — Colete o inventario

```bash
bash <plugin>/scripts/check-triage.sh collect .spec/security
```

- Exit `2` → falta uma precondicao: reporte a saida verbatim e pare.
- Exit `1` → contrato violado nas entradas (um `DECISIONS.tsv` malformado, por
  exemplo): reporte as linhas `ERRO:` verbatim e pare. Nunca edite
  `DECISIONS.tsv` nem `inventory.tsv` a mao — so o script os escreve.
- Exit `0` → guarde toda linha `aviso` para o dev — cada fase `stale` vem com o
  motivo: results de outro `SURFACE.md` (IDs ou chaves de check diferentes),
  numero de fase repetido no `SURFACE.md`, ou linha de results fora do formato
  (veredito, severity-hint ou hash de dependencias fora do formato, caminho de
  evidencia ou PoC absoluto ou com `..`). Depois leia o `SUMMARY`, nesta ordem:

1. **Nada a triar** — `new + revalidate + pending_fix + carried + resolved = 0`
   → reporte a cobertura (`audited` de `phases`, `stale`, `missing`) e pare.
   Diga qual e o caso: as fases auditadas nao tem achado; ou nada foi auditado
   contra o `SURFACE.md` atual — fases `stale` tem results de outro inventario,
   e o proximo `ralph --audit` as reanalisa; fases `missing` nunca foram
   auditadas.
2. **Cobertura parcial** — `stale + missing > 0` → pergunte: seguir com uma
   triagem parcial (padrao — o relatorio diz a cobertura, e os achados das
   fases nao auditadas sao triados num run seguinte) ou parar e completar a
   auditoria antes (`ralph --audit` retoma de onde parou e reaproveita toda
   fase ja analisada).

### 3 — Relatorio: delegue para `security-triage`

**Retomada.** `REPORT.md` presente → rode o gate do report (abaixo — so a
saida, sem ciclo de correcao). Verde quer dizer que ele foi escrito sobre este
mesmo inventario: pergunte — reaproveitar (va ao passo 4) ou regenerar.
Vermelho → regenere.

**Entrada** (caminhos + prosa curta, ver Orcamento de handoff): `mode: report`,
`lang`, a linha `SUMMARY` do collect, `.spec/security/triage/inventory.tsv`, os
caminhos de contexto da auditoria que existem, o contexto do dev em
`$ARGUMENTS`.

**Grave o relatorio devolvido** (voce). O Claude Code recusa arquivo de
relatorio escrito por subagent (`Subagents should return findings as text, not
write report files`), entao o agent devolve o `REPORT.md` na resposta final,
entre uma linha `<<<REPORT.md` e uma linha `REPORT.md>>>`. Pegue toda linha
estritamente entre os dois marcadores e grave, sem mudar nada, em
`.spec/security/REPORT.md` com Write — sem reformatar, sem corrigir, sem cerca
de codigo, com quebra de linha final. Voce e o escrivao, nao o autor: o
conteudo e do agent e quem o julga e o gate. Depois confira em disco (Bash):

```bash
test -f .spec/security/REPORT.md && head -1 .spec/security/REPORT.md | grep -q '^# Security Report: '
```

Marcadores faltando, nada entre eles, ou a checagem falhando → re-delegue uma
vez dizendo qual; ainda falhando → pare e reporte. O agent devolveu
`precondition_failed:` → pare e reporte verbatim.

**Gate:**

```bash
bash <plugin>/scripts/check-triage.sh report .spec/security
```

O gate valida o carimbo contra o inventario atual; que todo achado
`new`/`revalidate`/`pending-fix` esta em exatamente uma causa raiz e nada mais
esta; a numeracao e a ordem de severidade; a confianca recalculada; a uniao das
categorias OWASP; os campos obrigatorios; os caminhos de evidencia; o titulo
sem crase; as decisoes herdadas (cada uma com a decisao anterior) e a lista de
resolvidos contra o inventario — `Nenhuma.` / `Nenhum.` quando vazias — e as
sete secoes, com `## Resumo`, `## Dependências`, `## Limites` e
`## Checklist manual` nao vazias. `## Dependências` cita o ID atual do item de
advisories quando o `SURFACE.md` tem um (o item cuja linha cita
`` `.spec/security/audit/deps/` ``), e diz `Auditoria de dependências não
executada.` quando nao tem.

- Exit `1` → re-delegue `security-triage` com `mode: fix` e a saida do gate
  verbatim (longa → grave em `.spec/security/.handoff/triage-gate.txt` e passe o
  caminho). Ele devolve o arquivo corrigido inteiro do mesmo jeito: grave como
  acima e rode o gate de novo. No maximo **2** ciclos de correcao.
- Ainda vermelho → pare e reporte a saida do gate. Nunca leve um relatorio
  reprovado ao checkpoint, e nunca remende o `REPORT.md` voce mesmo — o que voce
  grava e exatamente o que o agent devolveu.

### 4 — CP3: decidir

Leia `REPORT.md` e `triage/inventory.tsv`. Ligue cada causa raiz (`### RCnn`)
aos seus membros (as fkeys da linha `- Achados:`) e cada membro a sua linha do
inventario (estado, veredito, fase, ID, decisao anterior e motivo).

Apresente, curto: a cobertura (do `SUMMARY` do collect); uma tabela de todas as
causas raiz — `RC`, severidade, confianca, titulo, membros por estado; os
advisories de dependencia por alcance (de `## Dependências`: alcancavel,
incerto, nao alcancavel, nao analisado, e que ferramentas faltaram — ou que a
auditoria de dependencias nao rodou); quantas decisoes foram herdadas e
quantos achados foram resolvidos; o caminho do `REPORT.md` para o dev abrir.

**Quem e perguntado.** So as causas raiz com ao menos um membro `new` ou
`revalidate`. A decisao vale para esses membros; os membros `pending-fix` da
mesma causa raiz mantem o `fix` (diga isso na pergunta). Decisoes `carried` e
`pending-fix` so sao revistas quando o dev pede explicitamente — ai entram as
linhas delas tambem. Um achado `carried` nao pertence a nenhuma causa raiz,
entao nao pode receber `fix` (o script recusa): ofereca `investigate` — ele
volta na proxima triagem dentro de uma causa raiz, onde pode ser corrigido — ou
um novo motivo de aceite/falso positivo. Nenhuma causa raiz a perguntar → pule
para gravar um `answers.tsv` vazio e rode o `decisions`: os resolvidos ainda
precisam ser registrados.

**Como.** No maximo 4 causas raiz por pergunta (Claude Code: por chamada do
AskUserQuestion), na ordem do relatorio (severidade primeiro). Uma pergunta por
causa raiz, as quatro opcoes sempre nesta ordem:

| Opcao | Decisao | Descricao a mostrar |
|---|---|---|
| Corrigir | `fix` | entra no `FIXES.md`: teste de regressao a partir do PoC, depois a correcao; o ralph aplica |
| Aceitar risco | `accept` | conhecido e aceito; nao e perguntado de novo ate o codigo de que depende mudar — motivo obrigatorio |
| Falso positivo | `false-positive` | o achado nao se sustenta; nao e perguntado de novo ate o codigo de que depende mudar — motivo obrigatorio |
| Investigar | `investigate` | sem decisao agora; perguntado de novo na proxima triagem |

Rotulos e descricoes em `lang`. A pergunta nomeia a causa raiz (`RCnn`, titulo,
severidade, confianca) e, em uma ou duas linhas, a causa, a exploracao e o
caminho da evidencia, tirados do relatorio.

- `critical` e `high` → sempre uma causa raiz por pergunta.
- `medium`, `low`, `info` → primeiro, uma pergunta por severidade que tenha
  duas ou mais causas raiz a perguntar: decidir todas de uma vez, ou uma a uma.
  Opcoes: Corrigir todas · Aceitar o risco de todas · Investigar todas · Uma a
  uma. Falso positivo e um julgamento de cada achado — nao e oferecido em lote.
  Um aceite em lote leva um motivo para a severidade inteira.
- Causa raiz com membro `revalidate` → sempre pergunta propria, nunca em lote,
  com a decisao anterior, o motivo e por que voltou: aceite/falso positivo → o
  codigo de que depende mudou desde a decisao; fix → o codigo mudou e o achado
  persiste, o fix nao resolveu; investigate → continua pendente; decisao ja
  marcada resolvida → a auditoria acha o achado de novo.
- **Aceitar risco / Falso positivo → peca o motivo** em texto livre (uma
  mensagem para todos os motivos do lote). Obrigatorio: sem motivo, sem decisao
  — pergunte de novo. Nunca escreva um em nome do dev. Motivo de `fix` ou
  `investigate` e opcional.
- **Gabarito errado** — o achado contradiz o `ACCESS.md` e o dev diz que a
  matriz e que esta errada (o papel deveria mesmo ter acesso): a decisao e
  `false-positive`, com esse motivo. Lembre o dev de corrigir a linha do
  `ACCESS.md`: a linha mudada invalida o reaproveitamento daquela fase, e a
  proxima re-auditoria a julga contra a matriz certa.
- **Dividir** — o dev pede para decidir uma causa raiz achado por achado (pela
  opcao de texto livre, ou a qualquer momento) → uma pergunta por membro
  `new`/`revalidate` dela: ID, fase, veredito e o resumo do inventario, as
  mesmas quatro opcoes.
- O dev quer ler o `REPORT.md` antes, ou para no meio → nao grave nada. Rodar a
  skill de novo reaproveita o relatorio (retomada do passo 3) e pergunta de
  novo. So quando o dev pede explicitamente para deixar o resto para depois os
  membros restantes recebem `investigate`.

**Grave `triage/answers.tsv`** — sem cabecalho, uma linha por fkey decidida,
`<fkey><TAB><decisao><TAB><motivo>`; motivo `-` quando nao ha. Motivo e texto
livre numa linha: troque TAB e quebra de linha por espaco. Reescreva o arquivo
inteiro a cada run, com `printf` no Bash — um `printf` por linha, varios numa
chamada, valores entre aspas simples (um `'` dentro do motivo vira `'\''`):

```bash
: > .spec/security/triage/answers.tsv
printf '%s\t%s\t%s\n' '<fkey>' '<decisao>' '<motivo>' >> .spec/security/triage/answers.tsv
awk -F'\t' 'NF != 3' .spec/security/triage/answers.tsv    # nao pode imprimir nada
```

**Registre:**

```bash
bash <plugin>/scripts/check-triage.sh decisions .spec/security
```

O script exige uma linha para toda fkey `new`/`revalidate`, recusa fkey
desconhecida, `resolved` ou repetida, decisao fora do vocabulario e motivo
vazio para aceite ou falso positivo; exige que o `REPORT.md` passe no gate do
report (cada decisao grava a causa raiz dele), faz o upsert atomico do
`DECISIONS.tsv` e marca os achados resolvidos como `resolved`.

- Exit `1` → as linhas `ERRO:` dizem o problema. Problema no answers → corrija
  o `answers.tsv` e rode de novo; decisao ou motivo faltando e perguntado ao
  dev, nunca inventado. `fix` recusado porque o achado nao esta em causa raiz
  nenhuma → peca ao dev `investigate` (ou outra decisao) para ele. Problema no
  relatorio → volte ao passo 3.
- Exit `2` → pare e reporte a saida.

### 5 — Plano de correcoes: delegue para `security-fixplan`

Se ha algo a planejar e o gate que diz — nunca leia o `DECISIONS.tsv` voce
mesmo. O conjunto F dele e toda decisao `fix` ainda `open` cujo achado esta no
inventario atual.

1. **Existe um `FIXES.md` anterior** → rode o gate do fixes (abaixo) nele. Exit
   `0` → ele esta verde contra as decisoes e o relatorio atuais: mantenha
   (`reaproveitado`) e va ao passo 6. Qualquer outra coisa →
   `mv .spec/security/FIXES.md .spec/security/FIXES.md.prev` e diga isso: um
   plano desatualizado aplicaria correcoes que ninguem decidiu mais, ou
   deixaria de fora as novas.
2. **Sonda, sem `FIXES.md`** — rode o gate do fixes:
   - exit `0` com `fkeys=0` → nenhum fix aberto: nada a planejar, va ao passo 6;
   - exit `2` com `fkeys` ≥ 1 (`FIXES.md` ausente) → delegue (no Codex, nao:
     va ao passo 6 com o `FIXES.md` em `gerar no Claude Code`);
   - qualquer outra coisa → pare e reporte a saida verbatim.

Leve toda linha `aviso` do gate ao passo 6 verbatim: um fix aberto cujo achado
nao esta neste inventario — a fase dele e `stale` ou `missing` agora — fica
fora do `FIXES.md` ate aquela fase ser auditada de novo.

**Entrada**: `lang`, `profile_guidance`, `.spec/security/REPORT.md`,
`.spec/security/DECISIONS.tsv`, `.spec/security/triage/inventory.tsv`, os
caminhos de contexto do projeto que existem. Uma re-delegacao acrescenta `gate`
(a saida do gate).

**Confira em disco**: `test -f .spec/security/FIXES.md && head -1
.spec/security/FIXES.md | grep -q '^# Fixes: '`. Falhou → re-delegue uma vez;
ainda falhando → pare e reporte. `precondition_failed:` → pare e reporte
verbatim.

**Gate:**

```bash
bash <plugin>/scripts/check-triage.sh fixes .spec/security
```

O gate valida o carimbo contra o `DECISIONS.tsv` atual; que todo fix aberto
esta em exatamente uma fase e nada mais esta; uma fase por causa raiz, com o
titulo do relatorio; exatamente uma linha `Achados:` por fase; a linha
`**Read first:**` de cada fase citando o heading da sua causa raiz (o ralph
recorta essa secao do `REPORT.md` para o prompt da sessao); a numeracao e a
ordem de severidade; o dialeto do ralph (nenhum outro heading `## `; todo
checkbox e um `- [ ] **Task:**` no nivel de cima — o ralph conta cada checkbox
como task); o teste de regressao como primeira task de toda fase, um arquivo
por task, com a lista fechada `**Cenários:**` (1 a 8 linhas
`<situação> → <resultado>`, que o verificador do ralph julga item a item); todo
PoC dos achados citado num cenario de teste (nunca numa nota a parte), no
formato `<ator> envia `<entrada>` <input do ataque> (PoC `<caminho>`) →
<resultado>` (a entrada de um item E igual a linha dele no `SURFACE.md`; o PoC
fecha a situacao, como referencia); os sub-itens de cada task num conjunto fechado
(`**Ordem:**`, `**Arquivos:**` e `**Cenários:**` no teste; `**Arquivos:**` e
`**Acceptance criteria:**` na correcao); e uma task de correcao em toda fase. Ele roda o gate do report tambem: o `REPORT.md` tem de
continuar verde.

- Exit `1` → re-delegue `security-fixplan` com a saida do gate verbatim como
  `gate` (longa → `.spec/security/.handoff/fixes-gate.txt`). No maximo **2**
  ciclos de correcao.
- Ainda vermelho → pare e reporte, e diga ao dev para nao roda-lo: um
  `FIXES.md` vermelho nunca vai para o ralph, e voce nunca o remenda.

### 6 — Conferencia final e resumo

```bash
{ git status --porcelain=v1 --untracked-files=all -- . ':(exclude).spec/security'
  git diff HEAD -- . ':(exclude).spec/security' 2>/dev/null | sha256sum
} | diff .spec/security/.handoff/triage-app-tree.before - && echo "arvore da aplicacao intacta"
```

Diferenca → diga primeiro, e alto, com os arquivos envolvidos: algo neste run
mexeu na aplicacao. Nao reverta nada — o dev decide.

Uma tabela das causas raiz:

| RC | Severidade | Confianca | Titulo | Decisao | Fase do FIXES |
|---|---|---|---|---|---|

`Decisao`: `fix`, `accept`, `false-positive`, `investigate`, `fix (pendente)`
para causa raiz nao perguntada porque o fix ainda esta pendente, ou `dividida`
com as contagens por decisao.

Depois os artefatos:

| Artefato | Estado |
|---|---|
| `.spec/security/triage/inventory.tsv` | `gravado` |
| `.spec/security/REPORT.md` | `criado` / `atualizado` / `reaproveitado` |
| `.spec/security/DECISIONS.tsv` | `criado` / `atualizado` |
| `.spec/security/FIXES.md` | `criado` / `reaproveitado` / `nao gerado` / `gerar no Claude Code` (Codex) — `FIXES.md.prev` quando um antigo foi posto de lado |

Linhas finais: o `SUMMARY` de cada gate que rodou; a cobertura (`audited` de
`phases`, e `stale`/`missing` quando nao zero, com as linhas `aviso` do
collect); os advisories por alcance (ou "auditoria de dependencias nao
rodou"); decisoes herdadas e achados resolvidos; as linhas `aviso` do gate do
fixes, verbatim. Depois o proximo passo — o ciclo que fecha os achados. Diga
para rodar no terminal, fora desta sessao:

```bash
ralph .spec/security/FIXES.md --dashboard
# aplica as correcoes: modo implementacao, um commit por fase, teste de regressao primeiro
ralph --audit --dashboard
# re-auditoria incremental: so as fases cujo codigo mudou sao analisadas de novo; o PoC corrigido para de reproduzir
/mktux:security-triage
# os achados corrigidos voltam em "Resolvidos"
```

`FIXES.md` em `gerar no Claude Code` → antes de tudo, no diretorio do projeto:

```bash
claude
# e, dentro da sessao:
/mktux:security-triage
# reaproveita o REPORT.md e as decisoes (o CP3 nao pergunta de novo) e gera so o FIXES.md
```

Depois os tres comandos acima. Sem `FIXES.md` e sem fix
aberto → so as duas ultimas valem, depois de o codigo mudar. Avise:
- o `ralph` precisa de arvore de trabalho limpa;
- o `ralph` roda o `FIXES.md` no Claude por default, como a auditoria: com
  `--engine codex`, a sessao pode recusar ou deixar "pendente" o teste que
  repete o pedido do PoC (num run real, dois de tres ciclos de uma fase
  terminaram assim);
- uma correcao que muda dependencias (lockfile) ou migrations deixa o sandbox
  desatualizado — refaca-o com `/mktux:security-sandbox` antes da re-auditoria;
- uma linha do `ACCESS.md` corrigida (gabarito errado) faz a re-auditoria
  julgar aquela fase de novo.

## Orcamento de handoff

- Voce → agent: prosa operacional ate ~1500 caracteres. Conteudo grande
  (inventario, relatorio, saida do gate, decisoes) vai como **caminho de
  arquivo** que o agent le — nunca inline. Inline so ate ~400 caracteres. A
  excecao e o `profile_guidance`, repassado verbatim.
- Agent → voce: caminhos + resumo ate ~600 bytes. Nunca conteudo de artefato
  inline; leia o arquivo voce mesmo quando precisar. A unica excecao e o
  `security-triage`, que devolve o `REPORT.md` inteiro entre os marcadores (o
  Claude Code nao o deixa gravar o arquivo).
- Mesmo prefixo de prompt em toda chamada de cada agent; o conteudo dinamico
  (`mode`, `gate`) vai no fim (reuso de cache).

## Regras

- **Roteador fino** — nenhum template de REPORT/FIXES aqui; os agents sao donos
  do formato, o gate e dono do contrato.
- **Quem decide e o dev, e so no CP3.** Nunca decida um achado, nunca proponha
  uma decisao padrao, nunca escreva um motivo em nome do dev. Agents nunca
  perguntam nada ao dev; as perguntas sao suas.
- **Contabilidade e mecanica.** `inventory.tsv` e `DECISIONS.tsv` so sao
  escritos pelo `check-triage.sh`. Voce so escreve o `triage/answers.tsv`,
  arquivos em `.handoff/` e o `REPORT.md` exatamente como o `security-triage`
  devolveu; e renomeia um `FIXES.md` desatualizado para `FIXES.md.prev`.
- **Nunca escreve codigo da aplicacao.** O pipeline so escreve em
  `.spec/security/`. Quem aplica as correcoes e o `ralph`, nunca esta skill.
- **Nunca roda o `ralph`** nem prova de conceito, e nunca sobe, reseta ou entra
  no sandbox — a triagem le o que a auditoria produziu. So o `ralph --audit`
  roda PoC, e so dentro do sandbox aprovado.
- **Nunca rode nada contra ambiente implantado.** Nenhuma conexao com producao,
  staging ou host remoto.
- **Sem escrita no git** — a etapa 1 ja tirou `.spec/security/` do git.
- **Sem segredo** — nunca leia `.env` nem equivalente.
- **Quem decide e o gate**, nao o resumo de um agent. Resumo verde com gate
  vermelho e artefato vermelho.
