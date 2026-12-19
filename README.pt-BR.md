# mktux Harness

> 🇺🇸 [Documentation in English](README.md)

Um plugin para **Claude Code** e **Codex CLI** que leva um projeto da ideia ao
código rodando de forma estruturada: especificação formal, planejamento em fases,
e execução autônoma com validação mecânica — mantendo um humano no controle em
cada ponto de decisão.

Um repositório, dois engines, zero arquivo copiado para dentro dos seus projetos.

Um núcleo agnóstico de stack, com perfis para Laravel (Sail), Node.js e Python;
projetos Go e Rust rodam pelo caminho genérico. Veja
[Perfis de stack](#perfis-de-stack).

Traz também uma **auditoria de segurança** de caixa-branca, construída sobre os
mesmos princípios. Ela mapeia todo ponto de entrada e confere o mapa contra uma
enumeração independente, audita item a item em sessões frias e reproduz os
achados com provas de conceito rodadas num sandbox Docker isolado. Um verificador
independente julga cada veredito, você decide o que corrigir, e o `ralph`
aplica as correções, com o teste de regressão primeiro. Veja
[Auditoria de segurança](#auditoria-de-segurança).

---

## Índice

- [O problema](#o-problema)
- [Como funciona](#como-funciona)
- [Instalação](#instalação)
- [Começando: um exemplo real, do zero ao commit](#começando-um-exemplo-real-do-zero-ao-commit)
- [O pipeline em detalhe](#o-pipeline-em-detalhe)
- [O ralph em detalhe](#o-ralph-em-detalhe)
- [Hooks e telemetria](#hooks-e-telemetria)
- [Perfis de stack](#perfis-de-stack)
- [Memória de longo prazo](#memória-de-longo-prazo)
- [Auditoria de segurança](#auditoria-de-segurança)
- [O que seu projeto precisa ter](#o-que-seu-projeto-precisa-ter)
- [Referência de comandos](#referência-de-comandos)
- [Diagnóstico](#diagnóstico)
- [O que tem na caixa](#o-que-tem-na-caixa)
- [Créditos](#créditos)

---

## O problema

Você pede uma feature grande a um agente. Ele começa bem, e lá pela metade
reescreve uma tela que já funcionava, inventa uma migration que ninguém pediu, ou
declara "implementado" algo que não existe. Você descobre três dias depois.

A causa não é o modelo. É que **uma feature inteira não cabe numa sessão**, e
sessão longa perde o contexto do que não pode ser tocado.

O mktux Harness ataca isso com duas ideias:

1. **Especificação antes de código.** Quatro artefatos versionados que registram
   decisões — inclusive as negativas, o que *não* pode mudar. Cada um carimba de
   qual versão do anterior nasceu, então você sabe quando um ficou velho.

2. **Uma sessão fria por fase, e quatro portões mecânicos.** O `ralph` quebra o
   plano em fases, roda cada uma numa sessão nova e isolada, e só considera a fase
   pronta quando ela passa por quatro verificações — nenhuma delas sendo "o agente
   disse que terminou".

---

## Como funciona

```
  /mktux:plan <slug> "<ideia>"      roteador: mostra o estado e avança UM passo
        │
        ├──▶ 0. feature-brief.md          entrevista → sua intenção, em português
        │                                 ← o campo "o que NÃO pode mudar" é o mais importante
        ├──▶ 1. feature-description.md    escopo, regras, o que é reusado
        ├──▶ 2. user-stories.md           critérios testáveis, ids US-N.N
        ├──▶ 3. database-schema.md        DBML, ou "esta feature não tem migration"
        └──▶ 4. project-phases.md         o plano que o ralph executa
        │
        ▼
  ralph docs/features/<slug>/project-phases.md
        │
        ├── Fase 1 ─▶ sessão fria ─▶ gate 0 ─ 1 ─ 2 ─ 3 ─▶ commit
        ├── Fase 2 ─▶ sessão fria ─▶ gate 0 ─ 1 ─ 2 ─ 3 ─▶ commit
        └── Fase N ─▶ ...
        │
        ▼
  /mktux:review-phases N    convenções + auditoria de segurança do commit
```

Cada seta para baixo é uma decisão sua. O harness nunca pula duas etapas de uma
vez, e nunca começa a escrever código sem um plano que você leu.

### Os quatro portões

Uma fase só vira commit quando passa por todos. **Nenhum deles é o exit code do
agente.**

| Portão | O que verifica | Reprova? |
|---|---|---|
| **0** | a engine terminou de verdade, sem erro de protocolo, dentro de `RALPH_SESSION_TIMEOUT` | sim |
| **1** | a sessão escreveu código? É **sinal**, não veredito — uma fase já implementada corretamente não escreve nada. A exceção: sessão que não escreveu **e** não chamou nenhuma ferramenta não trabalhou, então a fase para na hora, sem ciclo de correção | só na exceção |
| **2** | a suite de testes do projeto, rodada **pelo ralph**, fora da sessão do agente | sim |
| **3** | um verificador independente, read-only, que julga **task por task** | sim |

O portão 3 é o que segura a mentira. Ele roda numa sessão separada, com modelo
barato. O ralph entrega as tasks da fase já numeradas, mais os arquivos que a
fase alterou como ponto de partida. No Claude ele só tem `Read`, `Glob` e `Grep`
— **sem Bash, sem shell, sem git**; no Codex roda em sandbox read-only, instruído
a não rodar build nem teste. Para cada task do plano ele emite exatamente uma
linha:

```
TASK 1: DONE
TASK 2: INCOMPLETE — CsvFile has no toString() method
TASK 3: NOT-CODE — needs a human to run `sail npm run build`
```

`INCOMPLETE` reprova a fase e dispara um ciclo de correção. `NOT-CODE` não
reprova — vira pendência manual no relatório.

O verificador barato erra a leitura. Num run real ele leu as linhas 1-260 de um
arquivo de 397 e reprovou os métodos que não chegou a ler; o ciclo de correção
conferiu o código, não mudou nada, e a fase travou com o código certo. Então,
quando a correção não muda nada no código reprovado, o ralph manda o mesmo
código uma vez a um **recurso**: uma sessão verificadora nova com o modelo e o
esforço de implementação. Aprovou, a fase fecha; reprovou, as duas leituras
concordam e a fase trava.

Veredito sem leitura não é veredito. O prompt traz a fase, não o código, então
todo `DONE` ou `INCOMPLETE` tem que sair de algum arquivo. Num run real, o
verificador que revalidava uma fase já commitada rodou zero comandos e respondeu
11/11 `DONE` em 8 segundos. O ralph conta as leituras — blocos `exec` no
transcript do Codex, `num_turns` no JSON do Claude — e trata veredito sem
nenhuma como verificador que não respondeu: uma sessão nova com o modelo de
implementação e, se ela também não ler nada, a fase para sem ciclo de correção.

Task que o plano tipa como `- [ ] (manual) …` — rodar o formatador, o build de
assets, conferir num celular de verdade — nunca chega ao verificador. O ralph a
tira da lista numerada, descarta qualquer veredito sobre ela e a lista em
*Pendencias manuais* no fim do run: o checklist de quem abre o PR.

Fase marcada `**Check-only phase**` — o fechamento que só afirma estado — não
abre sessão de cara. O ralph roda os gates 2 e 3 contra HEAD: verde fecha a fase
sem sessão e sem commit; vermelho abre o ciclo 1 como correção, já com o
veredito. Num run real, uma fase assim abriu sessão, não escreveu nada e gastou
2,4M tokens de input para chegar no mesmo veredito. Fase já commitada no branch
com a mensagem do ralph — `feat(phase-N): <título>`, por exemplo depois de você
commitar à mão o trabalho de uma fase que travou — segue o mesmo caminho no
próximo run: os gates julgam HEAD, e só gate vermelho abre sessão.

Fase cuja entrega fica em caminho que o `.gitignore` exclui — config local, dado
privado — é invisível para o git. O ralph também calcula o hash dos caminhos
ignorados que as tasks julgadas citam entre crases, então escrever ali conta
como escrita: ciclo de correção que só mexe neles não passa por travado, e a
fase fecha sem commit, dizendo por quê. Só o citado conta: cache de teste e
dependências mudam a cada suite sem ser trabalho da fase.

O verificador lê só a fase, então quando o plano erra ele cobra o erro. Num run
real, a sessão conferiu o config do CSS, viu que o token que a task pedia não
existia e usou o certo; o verificador reprovou, o ciclo de correção obedeceu e
o estilo saiu quebrado. Por isso a sessão pode **contestar** uma task que
confirmou estar errada, terminando a resposta com
`RALPH-CONTEST: TASK 4 — color-accent não existe (styles/theme.css:26)`. O
verificador recebe as contestações da fase e confere a evidência no código:
procede, julga a task pelo objetivo e não pela letra; não procede, a task volta
`INCOMPLETE — contestacao recusada` e o ciclo de correção recebe a recusa.
Suíte vermelha nunca é aceita — task que quebraria algo que a fase proíbe tocar
fica por fazer e é contestada. O verificador só roda com a suíte verde, então a
contestação com a suíte vermelha vai para um **juiz**: mesmo modelo barato,
só leitura, com as contestações e o fim da saída da suíte. Se procede, o
próximo ciclo de correção pode fazer a menor mudança que ele indica, mesmo no
que a fase protegia; se não, o ciclo recebe a recusa. Num run real, duas fases
pararam exatamente aí — as duas contestações certas, as duas corrigidas à mão na
manhã seguinte do jeito que a sessão tinha descrito. Nada espera uma pessoa: o
run segue, e as contestações aceitas e as travas liberadas saem no relatório
final para revisar de manhã. Quando a
fase falha por outro motivo, o relatório mostra o fim da última mensagem da
sessão: quase sempre ela já diz por que travou.

---

## Instalação

São três passos. O primeiro e o segundo você faz uma vez por máquina; o terceiro
também.

### 1. Claude Code

```bash
# no prompt do Claude Code, não no terminal
/plugin marketplace add markintux/mktux-harness
/plugin install mktux@mktux-harness
```

Confirme:

```
/plugin
```

Deve listar `mktux` como *installed, enabled*. Os comandos ficam sob o namespace
`/mktux:` — `/mktux:plan`, `/mktux:ralph`, `/mktux:review-phases`.

### 2. Codex CLI

```bash
# no terminal
codex plugin marketplace add markintux/mktux-harness
codex plugin add mktux@mktux-harness
```

Confirme:

```bash
codex plugin list
```

O Codex não tem slash commands de plugin. Lá o harness aparece como **skills** —
você pede em linguagem natural ("gere o plano de fases da feature X") e a skill
correspondente carrega.

### 3. `ralph` no PATH

Nem o Claude Code nem o Codex expõem binário de plugin no PATH. O harness gera um
wrapper que resolve o caminho do plugin em tempo de execução — assim
`plugin update` atualiza o `ralph` junto, sem você rodar nada de novo.

```bash
# Claude Code (dentro de uma sessão, a variável já existe)
bash "$CLAUDE_PLUGIN_ROOT/scripts/mktux-setup.sh"

# Codex
bash "$PLUGIN_ROOT/scripts/mktux-setup.sh"
```

Não sabe onde o plugin caiu? Ache:

```bash
ls -d ~/.claude/plugins/*/mktux*/scripts 2>/dev/null
ls -d ~/.codex/plugins/cache/*/mktux*/*/scripts 2>/dev/null
```

Saída esperada:

```
mktux-harness — instalando comandos:
  instalado: /home/você/.local/bin/ralph
  instalado: /home/você/.local/bin/ralph-watch

PATH ok. Teste com: ralph --help
```

Se avisar que `~/.local/bin` não está no PATH, adicione ao `~/.bashrc` (Linux)
ou ao `~/.zshrc` (macOS):

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Abra um terminal novo e confirme:

```bash
ralph --help
```

### Sistema operacional

Linux é o ambiente principal (testado no Ubuntu 26.04, com GNU coreutils e
`mawk`); o macOS continua suportado. O harness é bash + Python e precisa de
`git`, `jq` e `python3` no PATH:

```bash
sudo apt install -y git jq python3   # Debian/Ubuntu
brew install jq                      # macOS (git e python3 vêm com o Xcode CLT)
```

Projetos Laravel com Sail precisam do Docker com o seu usuário no grupo
`docker` (`sudo usermod -aG docker "$USER"`, depois um login novo).

### Pré-requisitos das engines

```bash
# Codex (engine default do ralph)
npm install -g @openai/codex
export OPENAI_API_KEY=...

# Claude
npm install -g @anthropic-ai/claude-code
export ANTHROPIC_API_KEY=...
```

### Desenvolvendo o próprio harness

Para apontar o `ralph` para um clone seu em vez do plugin instalado:

```bash
export MKTUX_HARNESS_ROOT=~/projetos/mktux-harness/plugins/mktux-harness
```

As suites do próprio harness rodam offline, com engines mock e sem gastar token:

```bash
cd plugins/mktux-harness
scripts/test-ralph.sh      # ralph: portões, ciclos, limites, painel, perfis
scripts/test-layout.sh     # manifests, perfis, references das skills, hooks, mktux-profile, guarda do core
scripts/test-check-surface.sh  # gate do inventário de segurança, uma rodada por awk (gawk, mawk, busybox)
scripts/test-check-sandbox.sh  # gate do sandbox da auditoria, com docker e curl falsos, uma rodada por awk
scripts/test-ralph-audit.sh    # ralph --audit, com sandbox.sh falso, uma rodada por awk
scripts/test-check-triage.sh   # gate da triagem, ckey igual à do ralph --audit, uma rodada por awk
```

---

## Começando: um exemplo real, do zero ao commit

Vamos construir uma feature de verdade: **exportar a lista de clientes em CSV**,
num SaaS Laravel multi-tenant, com o export limitado ao plano Business.

### Passo 0 — o brief

Descreva a feature no próprio comando. Você não redige esse documento.

```
/mktux:plan customer-export "exportar a lista de clientes em CSV, só no plano Business"
```

O brief não existe, então o roteador entrega pro `plan-feature-brief`. Ele lê o
codebase **antes** de perguntar qualquer coisa — seu enum de papel, seu gating de
plano, as telas vizinhas à que você citou — e aí entrevista em bloco só sobre o
que não deu pra detectar. Ele insiste numa pergunta em especial: *o que não pode
mudar de comportamento?* Responder "nada" não é aceito enquanto ele não te levar
pelas telas vizinhas que encontrou.

Sai `docs/features/customer-export/feature-brief.md`, em português, preenchido —
sem colchete, sem checkbox por marcar:

```markdown
# Feature Brief — Exportar clientes

## O que é essa feature?

Quero um botão na listagem de clientes que baixa um CSV com os clientes daquele
tenant, respeitando os filtros que a pessoa já aplicou na tela.

## Por que estamos construindo isso?

O dono do bar pede a lista pro contador todo mês e hoje copia da tela na mão.

## O que DEVE entrar nessa feature?

- Botão "Exportar CSV" na listagem de clientes
- O CSV respeita busca e filtro de período já aplicados na tela
- Colunas: nome, e-mail, telefone, data de cadastro, total gasto

## O que NÃO entra nessa feature (por hora)?

- Export em Excel/xlsx
- Export agendado por e-mail

## O que NÃO pode mudar de comportamento?

- A listagem de clientes em si: paginação, busca e ordenação continuam idênticas
- O cálculo de "total gasto" — já existe e é usado no dashboard

## Regras de negócio que você já sabe?

- Só plano Business exporta. Starter e Pro veem o botão desabilitado com upgrade.
- CPF nunca sai no arquivo.

## Quem usa essa feature?

- admin (dono) — exporta
- atendente — deliberadamente de fora; não vê o botão

## Mexe em dado pessoal?

Sim — nome, e-mail, telefone. Sai do sistema em arquivo: sim.
```

> A seção **"O que NÃO pode mudar de comportamento"** é a que mais trabalha.
> Ela vira o bloco `Do not touch` que o harness repete dentro de cada fase — é o
> que impede uma sessão cega de reescrever a listagem que já funciona.

Prefere escrever na mão? Continua valendo, mesmo arquivo e mesma forma — o
template mora ao lado da skill `plan-feature-brief`. A entrevista é conveniência,
não obrigação.

Mudou de ideia depois? Rode `/mktux:plan-feature-brief customer-export "<o que
mudou>"`. Ele relê o que já existe e pergunta só o delta; aí o carimbo fica
desatualizado e o `/mktux:plan` te manda regenerar o passo 1.

### Passo 1 — a descrição da feature

```
/mktux:plan customer-export
```

Agora o roteador mostra o estado e avança um passo:

```
| Artefato                 | Estado                    |
|--------------------------|---------------------------|
| feature-brief.md         | presente                  |
| feature-description.md   | ausente                   |
| user-stories.md          | ausente                   |
| database-schema.md       | ausente                   |
| project-phases.md        | ausente                   |

Invocando plan-feature-description: primeiro artefato ausente da cadeia.
```

A skill lê o brief, **inspeciona o codebase** (models, rotas, policies, o
`PlanFeatures` que já existe) e escreve
`docs/features/customer-export/feature-description.md` em inglês, com as seções
`Scope`, `Business Rules` numeradas, `What exists and is reused`, `Data & Format
Decisions` (encoding, separador, nome do arquivo), e `Out of Scope`.

Se o brief for ambíguo em algo que muda o desenho, a skill **pergunta** com
AskUserQuestion antes de escrever. Ela não resolve bifurcação real com chute.

Leia o resultado. É o momento mais barato de corrigir rumo.

### Passo 2 — as user stories

```
/mktux:plan customer-export
```

O roteador vê a descrição pronta e avança sozinho para `plan-user-stories`. Sai
`user-stories.md` com ids estáveis:

```markdown
**US-1.1** — As an owner on a **Business** plan, I want to download the customer
list filtered exactly as I see it on screen, so I can hand it to my accountant.

- Given I am on `/customers?search=maria&from=2026-01-01`
- When I click "Exportar CSV"
- Then a file named `clientes-2026-01-01-a-2026-08-26.csv` downloads
- And it contains the same rows, in the same order, the table renders
- And no column contains a CPF

**US-3.1** — As an owner on a **Starter** plan, I want to understand why I cannot
export, so I know what to upgrade to.

- Given I am on `/customers` on a Starter plan
- When I look at the export button
- Then it is disabled with an upgrade tooltip
- And a direct POST to `customers.export` returns 403
```

Esses ids viram **interface pública**: cada teste no plano de fases vai citar
quais stories cobre.

### Passo 3 — o schema

```
/mktux:plan customer-export
```

Essa feature não cria tabela. A skill **não** gera um documento vazio — ela abre
com o veredito:

```markdown
## Summary

**This feature adds no migration.** It reads from existing tables only.
If any step of the implementation leads to a migration, the step is wrong —
re-read `feature-description.md`.

## New Tables
None.

## Modified Tables
None.
```

Isso não é burocracia. Uma sessão fria que não consegue dizer se a feature tem
migration **vai inventar uma**.

### Passo 4 — o plano de fases

```
/mktux:plan customer-export
```

Aqui mora o valor do harness. Sai `project-phases.md` no contrato exato que o
`ralph` executa:

```markdown
## Phase 2: Export action and plan gate

**Goal:** Build the CSV export action behind a Business-plan gate.

**Read first:** `feature-description.md` next to this file, section
"Data & Format Decisions".

**Do not touch in this phase:** `CustomerListController`, the customer index
Blade view, and `CustomerTotalSpentQuery` — the list, its pagination and the
total-spent calculation must behave exactly as before.

**Conventions here, to follow rather than "fix":** actions live in
`app/Actions/Customer/`, one class per use case, constructor property promotion.

**Tasks:**
- [ ] Create `App\Actions\Customer\ExportCustomersAction` returning a
      `CsvFile`, reading through the existing `CustomerQuery`.
  - accepts the same filter DTO the list screen already builds
  - never selects the `cpf` column
- [ ] `App\Policies\CustomerPolicy` gains an `export` ability that returns false
      unless the tenant's plan is Business.
- [ ] Register `POST /customers/export` as `customers.export`, behind the
      `auth` and `tenant` middleware, declared **before** the
      `customers/{customer}` wildcard route.
  - a cold session will otherwise append it at the end, where the wildcard
    swallows the literal segment
- [ ] No file under `app/`, `routes/` or `resources/views/` references the
      identifier `cpf` in the export path.
- [ ] `tests/Feature/Customer/ExportCustomersTest.php` (new file) covers these scenarios, at least one test case each, extra cases allowed:
  - Business tenant exports → CSV download with one row per customer (US-1.1)
  - export with a name filter → only the matching customers in the CSV (US-1.1)
  - Business tenant exports → header row has no `cpf` column (US-1.1)
- [ ] `tests/Feature/Customer/ExportCustomersPlanGateTest.php` (new file) covers these scenarios, at least one test case each, extra cases allowed:
  - Starter tenant POSTs to `customers.export` → 403 (US-3.1)
  - Pro tenant POSTs to `customers.export` → 403 (US-3.1)

**Completion criteria:** `ExportCustomersAction` exists and is covered.
`tests/Feature/Customer/CustomerListTest.php` still passes **unmodified** — if it
needs editing to go green, the list behavior changed and must be corrected
instead.

---
```

Note seis coisas, todas deliberadas:

1. **A fase repete os próprios guards.** O `Do not touch` está dentro da fase, não
   num preâmbulo — porque o `ralph` descarta tudo que não está entre headings de
   fase. Preâmbulo é invisível para o agente.

2. **A última task é um estado, não um comando.** "No file references `cpf`" o
   verificador consegue checar com Grep. "Confirme com `grep -rn cpf app/`" ele
   não consegue — sai `NOT-CODE` e vira pendência manual. Procedimento de
   verdade (formatador, build de assets) entra como `- [ ] (manual) …`, fora do
   portão 3 por construção.

3. **A primeira linha de cada task se sustenta sozinha.** O `ralph` conta os
   checkboxes e entrega ao verificador uma lista numerada com a primeira linha de
   cada task, então o verificador nunca conta lendo. Detalhe vai em sub-bullet
   `-` simples: todo `- [ ]`, em qualquer indentação, vira task com veredito
   próprio.

4. **Cada arquivo de teste é uma task, com lista fechada de cenários.** O
   verificador confere se cada cenário listado tem um caso de teste — e não pede
   nada fora da lista. "Tests prove every precondition" não dá o que fechar: num
   run real ele remontou a própria lista a cada ciclo, e a correção perseguiu um
   alvo que mudava sem o plano mudar.

5. **Regra que atravessa camadas é citada em toda fase onde cai.** "Escreva tudo
   antes de trocar a coluna; se falhar, mantenha a coluna e mostre ao admin um
   erro de validação" é uma cláusula da action *e* uma do controller. Cada fase
   que recebe uma cláusula cita a `BR-NN` e carrega task e cenário para ela. Num
   run real só a fase da action citou a regra: as duas fases passaram nos quatro
   gates, e o upload que falhava ainda chegava ao admin como erro 500. Regra
   que nomeia vários artefatos ("lembretes, resumos semanais e o ranking") tem várias
   cláusulas, então uma faixa como `BR-10 through BR-16` só serve numa fase
   onde cada regra da faixa cai inteira. A auto-checagem do plano imprime o
   texto de cada regra embaixo das fases que a citam, para a lacuna aparecer.

6. **Toda fase fecha com a suíte verde sozinha.** O portão 2 roda a suíte
   inteira depois de cada fase. Fase que muda um contrato existente — lança
   exceção onde antes devolvia valor, muda assinatura — atualiza na mesma fase
   todo chamador que ela quebra, ou deixa a mudança para a fase que os religa. Um
   `Do not touch` nunca cobre chamador que a própria fase quebra: num run real,
   uma fase fez um método recusar o período diário enquanto o chamador dele
   estava proibido até três fases depois, e a sessão ficou sem saída.

O `ralph` lê a linha `Read first:` e os ids que a fase cita, e entrega à sessão
**só esses trechos** — a seção nomeada, a regra `BR-NN`, a story `US-N.N`, a
tabela — mais os caminhos dos documentos, para consulta pontual. Mandar a sessão
"ler os documentos de contexto" fazia 25 de 26 sessões de um run real lerem
todos, inteiros: uns 19k tokens no contexto de todo turno seguinte. Por isso
cite pelo título exato e pelo id: "veja a descrição" não é endereço.

**Leia esse arquivo com atenção.** É o último ponto barato de correção. Depois
daqui, cada erro custa uma sessão.

### Passo 5 — executar

Árvore de trabalho limpa, Sail de pé:

```bash
git status --short          # tem que estar vazio
vendor/bin/sail up -d

ralph docs/features/customer-export/project-phases.md
```

Com painel ao vivo neste terminal:

```bash
ralph docs/features/customer-export/project-phases.md --dashboard
```

Ou o painel num terminal separado, enquanto o run corre no primeiro:

```bash
ralph-watch
```

Trocando de engine e modelo:

```bash
ralph docs/features/customer-export/project-phases.md --engine claude --effort high
```

O run vai fase a fase. A cada fase: sessão fria → 4 portões → commit. Se uma fase
reprovar, ele abre um ciclo de correção com a causa (até 3 por default) e, se
esgotar, para — a menos que você passe `--keep-going`.

Retomando da fase 3, depois de corrigir o plano na mão:

```bash
ralph docs/features/customer-export/project-phases.md --from 3
```

> Editar o `project-phases.md` invalida o stamp e zera o progresso. Use `--from N`
> para não re-rodar fase já commitada.

### Passo 6 — revisar

```
/mktux:review-phases 2
```

Sai um relatório com três seções: violações de convenção contra o `CLAUDE.md` do
projeto, auditoria de segurança do subagent `security-auditor`, e as pendências
manuais — tasks `(manual)` e vereditos `NOT-CODE` — que ficaram para você.

---

## O pipeline em detalhe

Cada artefato carimba na **linha 3** o hash das entradas de que nasceu:

```markdown
# User Stories — Customer Export

<!-- inputs: feature-description.md@sha256:a1b2c3d4e5f6 -->
```

Quando você edita a descrição da feature, o `/mktux:plan` recalcula e avisa:

```
desatualizado: user-stories.md nasceu de uma versão antiga de feature-description.md
```

Re-rodar é **upsert**: a skill entrevista só sobre o delta e renova o carimbo.

| Skill | Produz | Lê |
|---|---|---|
| `plan` | nada (roteador) | o estado da pasta |
| `plan-feature-description` | `feature-description.md` | `feature-brief.md` + codebase |
| `plan-user-stories` | `user-stories.md` | feature-description |
| `plan-database-schema` | `database-schema.md` | description + stories + schema real |
| `plan-project-phases` | `project-phases.md` | os três anteriores + codebase |

Para mudar a raiz `docs/features/`, defina `MKTUX_SPEC_DIR`.

---

## O ralph em detalhe

### Invariantes

1. Cada fase **e** cada ciclo de correção roda em **sessão nova**, com prompt
   auto-contido. Nunca reutiliza sessão.
2. Zero perguntas. Do início ao fim sem interação humana.
3. Fase só é "completa" quando passa pelos 4 portões.
4. Bateu limite de uso → espera o reset e re-executa a **mesma** fase, sem
   consumir ciclo de correção. Erro passageiro do provedor (modelo sem
   capacidade, sobrecarga, 5xx) → re-executa a **mesma** sessão com backoff,
   também sem consumir ciclo.
5. Um commit por fase concluída.

### Flags

| Flag | Efeito |
|---|---|
| `--engine codex\|claude` | engine (default: `codex`; no `--audit` e no `FIXES.md` da triagem de segurança, `claude`) |
| `--model <nome>` | modelo da engine |
| `--effort <nível>` | codex: `low`..`ultra` · claude: `low`..`max` |
| `--from N` | começa na fase N |
| `--to N` | para depois da fase N |
| `--keep-going` | continua após uma fase falhar |
| `--max-cycles N` | ciclos de correção por fase (default: 3) |
| `--no-verify` | desliga o portão 3 |
| `--test-cmd "<cmd>"` | comando de teste do projeto |
| `--dashboard` | painel ao vivo neste terminal |
| `--verbose` | espelha a saída da engine na tela |
| `--no-smoke` | pula o smoke test da engine no preflight |
| `--audit` | modo auditoria de segurança (ver [Etapa 3](#etapa-3--ralph---audit)) |
| `--full` | modo auditoria: ignora o store e reanalisa todas as fases da faixa |

### Comando de teste (portão 2)

Vence a primeira regra que resolver:

1. `--test-cmd "<cmd>"`
2. `RALPH_TEST_CMD`
3. o **perfil de stack** do diretório de onde o ralph roda
   (`profiles/<nome>/profile.sh`; não sobe diretórios):

| Perfil | Detectado por | Comando |
|---|---|---|
| Laravel | `artisan` | `vendor/bin/sail artisan test --compact` com Sail; senão `composer test` se houver `scripts.test`; senão `php artisan test` |
| Node.js | `package.json` | `npm run check` quando existir; senão `npm test` |
| Python | `pyproject.toml` | `uv run pytest` com `uv.lock`; `poetry run pytest` com `poetry.lock`; senão `pytest` |

4. detecção por manifest:

| Detectado | Comando |
|---|---|
| `composer.json` com `scripts.test` | `composer test` |
| `package.json` com `scripts.test` | `npm test` |
| `pytest.ini` / `pyproject [tool.pytest]` | `pytest`; `uv run pytest` com `uv.lock`; `poetry run pytest` com `poetry.lock` |
| `go.mod` | `go test ./...` |
| `Cargo.toml` | `cargo test` |

5. nada resolvido → aviso alto e portão 2 pulado (o portão 3 segura sozinho)

O perfil também valida o ambiente no preflight — containers parados,
dependências Node.js ausentes ou pytest fora do ambiente do projeto → abort
antes que cada portão 2 queime um ciclo de correção — e acrescenta notas ao prompt de
implementação, incluindo como rodar um teste focado naquela stack. O prompt pede
testes focados durante o trabalho. O portão 2 roda o comando completo depois da
sessão; o agente pode executá-lo para investigar uma falha ou cumprir instruções
explícitas do projeto ou da fase. O comando resolvido chega a
toda sessão como `RALPH_TEST_CMD`,
então o subagent `test-runner` roda exatamente o que o portão 2 roda. Para ver o
que o ralph vai resolver num projeto sem rodar nada:
`bash "$CLAUDE_PLUGIN_ROOT/scripts/mktux-profile.sh" test-cmd`.

### Variáveis de ambiente

| Variável | Efeito |
|---|---|
| `RALPH_TEST_CMD` | comando do portão 2 |
| `RALPH_VERIFY` | `always` (default) / `auto` / `off` |
| `RALPH_VERIFY_MODEL` | modelo das sessões auxiliares (default: `haiku` no Claude, `gpt-6.2-sol` no Codex; no `--audit` e no `FIXES.md` da triagem de segurança, `sonnet` no Claude) |
| `RALPH_VERIFY_EFFORT` | esforço dessas sessões (default no Codex: `low`; no `--audit` e no `FIXES.md` da triagem, `medium`. No Claude, o default do modelo) |
| `RALPH_MAX_CYCLES` | ciclos de correção por fase |
| `RALPH_SESSION_TIMEOUT` | segundos que uma sessão de engine pode durar antes de o ralph encerrá-la, com tudo o que ela abriu (default `3600`, `0` desliga). A sessão encerrada reprova no portão 0 com a causa |
| `RALPH_MAX_LIMIT_WAITS` | esperas consecutivas por limite, por fase |
| `RALPH_MAX_TRANSIENT_RETRIES` | re-execuções de uma sessão que caiu por erro passageiro do provedor (default `6`). Sessão do verificador ou do juiz passa para o modelo de implementação a partir da 2ª |
| `RALPH_TRANSIENT_BACKOFF` | espera antes da 1ª re-execução, em segundos; dobra a cada uma, até 600 (default `30`) |
| `RALPH_SMOKE` | `0` desliga o smoke test |
| `RALPH_MEMORY` | `0` desliga a página por fase na [memória](#memória-de-longo-prazo). No ai-memory, sem o binário ou com o servidor fora do ar, desliga sozinha |
| `RALPH_MEMORY_CMD` | comando que grava a página por fase no lugar do ai-memory: caminho da página em `$1`, corpo na entrada padrão (veja [Outro plugin de memória](#outro-plugin-de-memória)) |
| `RALPH_MEMORY_BIN` | binário do ai-memory (default `ai-memory` no PATH) |
| `RALPH_ISOLATE` | nomes de hooks e plugins tirados das sessões do ralph, separados por espaço ou vírgula (default `ai-memory`) |
| `RALPH_HOOK_ISOLATION` | `0` deixa os hooks e plugins de `RALPH_ISOLATE` rodarem nas sessões do ralph (default `1`: isola). Independente disso, toda sessão Codex que o ralph abre roda com `-c features.memories=false`, para a memória nativa do Codex nunca trazer sessões anteriores para dentro de uma sessão fria |
| `RALPH_REREAD_GUARD` | `0` desliga o bloqueio de releitura dos arquivos de instrução que a engine já carregou (`AGENTS.md` no Codex, `CLAUDE.md` e seus `@imports` no Claude, e arquivos copiados inteiros dentro deles). O relatório final continua contando as releituras |
| `RALPH_GATE2_REUSE` | `0` roda a suíte em todo gate 2 (default `1`: quando o conteúdo da árvore é o mesmo da última suíte verde do run, commitado ou não, o resultado é reaproveitado) |
| `RALPH_SNAPSHOT` | `0` roda direto da instalação do plugin (default `1`: o run inteiro usa uma cópia tirada no início, e um update do plugin no meio do run não o quebra; os hooks dentro das sessões continuam vindo da instalação da engine) |
| `RALPH_VERBOSE` | `1` espelha a saída da engine |
| `RALPH_DASHBOARD` | `1` liga o painel embutido |
| `RALPH_POC_TIMEOUT` | modo auditoria: timeout de cada PoC, em segundos (default: 180) |
| `RALPH_DEPS_TIMEOUT` | modo auditoria: timeout do `deps-audit.sh` (default: 600) |
| `RALPH_SANDBOX_UP_TIMEOUT` | modo auditoria: timeout do `up` do sandbox (default: 1800) |
| `MKTUX_SPEC_DIR` | raiz dos specs (default `docs/features`) |
| `MKTUX_HARNESS_ROOT` | usa um clone local em vez do plugin |
| `MKTUX_BIN_DIR` | onde instalar os wrappers (default `~/.local/bin`) |

### Onde o run deixa rastro

```
.phases/
├── phase-NN.md              uma fase por arquivo, gerada pelo split
├── manifest.txt             stamp do input
├── .progress                fases já concluídas
├── state/run.tsv            snapshot do run, lido pelo ralph-watch
└── logs/
    ├── run.log                    log linear (--dashboard), um bloco por invocação
    ├── phase-NN.cycle-M.log       sessão de implementação
    ├── phase-NN.cycle-M.last.txt  mensagem final da sessão (Codex)
    ├── phase-NN.test-M.log        saída do portão 2
    ├── phase-NN.verify-M.log      sessão do portão 3
    ├── phase-NN.verify-M.last.txt veredito final do portão 3
    ├── phase-NN.memory.log        saída do `ai-memory write-page`
    └── archive/<início do run>/   logs de um run anterior da fase, movidos
                                   quando ela reabre (ficam os 10 últimos runs)
```

Os nomes de log se repetem entre runs e features, então a fase move os logs
antigos para `archive/` antes de reabrir: o que está em `logs/` é do run mais
recente. Cada invocação também grava `.harness/runs/<run-id>.json` com caminho e
hash do plano, versão e revisão do harness, modelos configurados, tentativas e
resumo de consumo. Os snapshots compatíveis em `.harness/tokens.jsonl` levam
run, fase, ciclo, modo, modelo observado e sessão pai. O resumo usa o último
acumulado por sessão no Codex e por sessão/modelo no Claude. A entrada do Codex
já inclui cache lido; no Claude, entrada, cache criado e cache lido são campos
separados. Uso ausente aparece como `partial`, sem estimativa de tokens ou preço.

`.phases/` e `.harness/` (telemetria dos hooks) são registrados em
`.git/info/exclude` automaticamente — o ralph **não mexe** no `.gitignore` do
seu projeto. `.harness/` já versionado aborta o preflight: a telemetria muda a
cada tool call, então entraria no commit de toda fase e o portão 1 veria escrita
em toda sessão.

---

## Hooks e telemetria

Os hooks vêm do plugin. Não há nada para configurar por projeto.

| Hook | Quando | O que faz |
|---|---|---|
| `profile-hook` | antes de todo Bash · Claude: após Edit/Write · Codex: no fim do turno | acha o perfil de stack subindo do diretório do evento e repassa o evento ao script do perfil; sem perfil, não faz nada |
| `log-event` | todo evento | grava em `.harness/events.jsonl` com timestamp e branch. Enxuto de propósito: a saída da ferramenta fica só como tamanho (`tool_response_chars`), strings são cortadas em 2.000 caracteres e o arquivo gira para `events.jsonl.1` em 20 MB — gravado inteiro, o de um projeto real chegou a 146 MB |
| `log-tokens` | fim da sessão | grava consumo por modelo em `.harness/tokens.jsonl`, com campo `vendor` para comparar Claude e Codex no mesmo gráfico. Cada subagent ganha linha própria, com `parent`. Sob o ralph, cada linha leva também `ralph_phase`, `ralph_cycle` (0 = gates contra HEAD antes de sessão) e `ralph_mode` (`impl`/`verify`/`judge`), para medir o run fase a fase. Cada linha é o acumulado da sessão até aquele turno: para somar um run, use a última linha de cada `session_id` (por modelo, no Claude) |

Scripts do perfil Laravel (`profiles/laravel/hooks/`), chamados pelo `profile-hook`:

| Script | Evento | O que faz |
|---|---|---|
| `sail-guard` | `pre-bash` | bloqueia comando que rodaria PHP/DB no host quando o projeto usa Sail, e devolve ao agente a forma correta |
| `pint-and-test` | `claude-post-edit` · `codex-stop` | roda Pint e os testes afetados |

`pint-and-test` e `log-tokens` existem em **duas versões, uma por engine**, e isso
é proposital: o Codex não tem hook de `Edit`, então roda no `Stop` com detecção
via git e devolve `decision:block`; e lê tokens do rollout em
`~/.codex/sessions/`, enquanto o Claude lê o transcript da sessão. São fontes de
dado diferentes. **Não unifique esses dois.**

Adicione ao `.gitignore` do seu projeto:

```gitignore
/.harness
```

O ralph exclui `.harness/` sozinho quando roda, mas os hooks gravam ali em toda
sessão, não só nas do ralph: ignore antes do seu primeiro commit.

---

## Perfis de stack

O núcleo do harness — as skills de planejamento, o `ralph`, os quatro portões, os
hooks, os subagents — não conhece stack nenhuma. O que pertence a uma stack mora
num **perfil de stack**: o comando de teste e como checar que o ambiente consegue
rodá-lo, as convenções que uma sessão fria tem que seguir em vez de inventar as
dela, os hooks que protegem o host, e o checklist de segurança da stack.

É essa divisão que deixa um harness só servir Laravel, Node e Python sem diluir
nenhum deles. As regras opinativas do Laravel — PHP Enum em vez de lookup table,
`created_by`/`updated_by`, nunca editar migration já executada, Sail para tudo —
são justamente o que impede a sessão fria de improvisar. Elas continuam
intactas; só passam a carregar onde se aplicam.

### O que um perfil decide

| Onde | Sem perfil | Com o perfil Laravel |
|---|---|---|
| portão 2 do ralph — comando de teste | detecção por manifest | `vendor/bin/sail artisan test --compact` com Sail; senão `composer test`; senão `php artisan test` |
| preflight do ralph | — | containers do Sail parados → abort antes da primeira sessão |
| prompt de implementação do ralph | o comando de teste | + "artisan, composer, php e testes rodam DENTRO do container" |
| hook antes de todo Bash | não faz nada | `sail-guard` bloqueia PHP/DB no host e devolve a forma via Sail |
| hook após edição (Claude) / fim do turno (Codex) | não faz nada | `pint-and-test`: Pint na mudança, depois os testes afetados |
| `plan-database-schema` | seu `CLAUDE.md`/`AGENTS.md` e o schema existente | + as convenções de banco do Laravel |
| `plan-project-phases` | seus comandos, framework de teste e layout | + comandos Sail, PHPUnit e caminhos `tests/Feature`, a ordem de fases do Laravel, Single Action Controllers, Blade |
| subagent `test-runner` | o comando resolvido | + sintaxe de arquivo/filtro do artisan, nunca no host, o erro exato "Sail is not running" |
| `security-auditor` / `review-phases` | o checklist web genérico | + `route:list`, FormRequest, `$fillable`, `$request->all()`, `@csrf`, Actions sem ler `request()` |

O `CLAUDE.md` / `AGENTS.md` do seu projeto sempre vence o perfil: se o Boost diz
que o projeto usa Pest, o plano usa Pest.

### Como um perfil é detectado

Um perfil vale quando o marcador dele está presente: `artisan` para Laravel,
`package.json` para Node.js e `pyproject.toml` para Python. Perfis mais
específicos vencem; o detector Node.js não assume uma raiz que também tenha o
marcador Laravel ou Python.

- O **ralph** olha só o diretório de onde roda: os caminhos que o perfil devolve
  (`vendor/bin/sail`) são relativos a essa raiz.
- **Hooks e subagents** sobem a partir do diretório atual, então um app Laravel
  numa subpasta de monorepo continua protegido enquanto você trabalha dentro dele.
- As **skills** procuram, na raiz do projeto, os marcadores da tabela de perfis
  delas (`artisan` → `references/laravel.md`) e carregam o reference que casar.

Para ver o que vale num projeto, sem rodar nada:

```bash
P="$CLAUDE_PLUGIN_ROOT"                          # Codex: $PLUGIN_ROOT
bash "$P/scripts/mktux-profile.sh" name          # laravel, node, python — ou exit 1
bash "$P/scripts/mktux-profile.sh" test-cmd      # o que o portão 2 e o test-runner rodam
bash "$P/scripts/mktux-profile.sh" notes test-runner
```

### Perfis Node.js e Python

- **Node.js:** prefere o gate completo `scripts.check` do projeto e cai para
  `npm test`; exige `node`, `npm`, o major declarado em `.node-version` /
  `.nvmrc` e dependências instaladas. As notas do
  `test-runner` preservam o separador `--` do npm e nunca trocam scripts por
  `npx` ou binário global.
- **Python:** preserva o wrapper do ambiente (`uv run`, `poetry run` ou o
  ambiente ativo), confere que pytest já está disponível sem instalar nada e
  aponta `uv sync --extra dev` quando o projeto declara pytest nesse extra.

Os dois perfis param de propósito na mecânica de teste/lint. Não impõem
framework, layout de diretório, banco ou arquitetura web.

### Projetos sem perfil (Go, Rust e outros)

Rodam pelo caminho genérico — o harness inteiro, menos as regras da stack:

- o portão 2 e o `test-runner` usam a detecção por manifest (veja
  [Comando de teste](#comando-de-teste-portão-2)): `go test ./...`,
  `cargo test` ou um script de manifest suportado. Sobreponha com `--test-cmd`
  ou `RALPH_TEST_CMD`;
- as skills de planejamento seguem só o seu `CLAUDE.md` / `AGENTS.md` e o código
  que existe — então é lá que suas convenções vão;
- o `security-auditor` aplica o checklist web genérico;
- os hooks de stack não fazem nada.

O `test-runner` nunca prepara ambiente: não instala dependência, não sincroniza
virtualenv, não sobe serviço. Dependência faltando volta como uma linha
`ERROR:` dizendo o que preparar (num projeto uv, `uv sync --extra dev`).

### Onde um perfil mora

```
plugins/mktux-harness/
├── profiles/laravel/
│   ├── profile.sh                 detecção, comando de teste, preflight, notas do prompt, mapa de hooks
│   ├── agents/test-runner.md      notas que só o test-runner lê
│   └── hooks/                     sail-guard, pint-and-test
├── profiles/node/
│   ├── profile.sh                 gate npm, preflight de dependências, notas do prompt
│   └── agents/test-runner.md      regras de argumentos npm e gate completo
├── profiles/python/
│   ├── profile.sh                 comando pytest, preflight do ambiente, notas do prompt
│   └── agents/test-runner.md      regras de arquivo/filtro pytest e wrapper
├── skills/<skill>/references/laravel.md
│                                  convenções que uma skill carrega (schema, fases, segurança)
└── scripts/
    ├── lib/profile.sh             o contrato, a detecção, o fallback por manifest
    └── mktux-profile.sh           o perfil, respondido para os subagents
```

Convenção que uma skill carrega mora **ao lado da skill**, não em `profiles/`: é
o único caminho que o Claude Code e o Codex resolvem os dois. Um subagent que
precisa do mesmo texto (o checklist de segurança) lê de lá.

### Criando um perfil

Um perfil é um `profiles/<nome>/profile.sh` que define cinco funções, mais uma
opcional (o contrato está em `scripts/lib/profile.sh`):

| Função | Responde |
|---|---|
| `profile_detect <dir>` | este perfil vale para `<dir>`? |
| `profile_test_cmd` | o comando de teste default, a partir da raiz do projeto |
| `profile_preflight <cmd>` | o ambiente consegue rodar `<cmd>`? `exit 1` com mensagem se não |
| `profile_prompt_notes` | linhas extras para o prompt de implementação do ralph |
| `profile_hook <evento>` | o script de `pre-bash`, `claude-post-edit` ou `codex-stop`, se houver |
| `profile_dev_wrappers` (opcional) | os wrappers do ambiente de dev da stack, que o sandbox da auditoria nunca pode chamar |

Depois, conforme a stack pedir: scripts de hook em `profiles/<nome>/hooks/`,
notas de subagent em `profiles/<nome>/agents/`, e um `references/<nome>.md` ao
lado de cada skill que deve carregar convenções da stack, mais uma linha na
tabela de perfis dessa skill. As skills `ralph` e `setup` ganham um heading na
seção *Perfis de stack* de cada uma.

Nome de stack fica fora do núcleo. O `scripts/test-layout.sh` falha quando uma
skill, agent, hook ou script cita uma stack fora de `profiles/`, do reference de
perfil de uma skill, ou de um bloco de registro — a cerca em que ficam toda
tabela de perfis e toda seção *Perfis de stack*:

```markdown
<!-- perfis -->
| Perfil | Marcador na raiz | Reference |
|---|---|---|
| Laravel | `artisan` | `references/laravel.md` |
<!-- /perfis -->
```

Ele também checa que todo hook, reference e arquivo de notas que um perfil
aponta existe, e que todo reference citado num bloco de registro tem seu
`profiles/<nome>/`. A skill `ai-context` carrega do reference correspondente as
regras específicas de wrapper e posse, então seu núcleo entra na mesma guarda.

### Atualizando a partir da 0.3

Nada muda nos seus projetos. O que passa a se comportar diferente:

- **Hooks** passam pelo `profile-hook`, que chama os scripts Laravel só em
  projeto Laravel. Os outros projetos deixam de rodar `sail-guard` e
  `pint-and-test`.
- O **`test-runner`** resolve o comando em vez de ter `sail artisan test` fixo.
  Dentro de um run do ralph ele recebe o comando do portão 2 por
  `RALPH_TEST_CMD`, então os dois sempre concordam.
- As **skills de planejamento** param de empurrar convenções Laravel em projetos
  Node e Python. Num projeto Laravel os planos saem iguais — conferido em A/B numa
  feature real.
- O **`review-phases` no Codex** passa a auditar com o checklist de segurança do
  Laravel, em vez de um "agente equivalente" não especificado.
- Projetos **Python** com `uv.lock` ou `poetry.lock` passam a rodar
  `uv run pytest` / `poetry run pytest`, em vez de um `pytest` puro que falhava no
  host.
- **Node.js e Python** agora são perfis de primeira classe, com preflight de
  dependências, notas de implementação e sintaxe própria do runner.
- O **`ai-context`** não assume mais wrapper de container nem ferramenta dona do
  arquivo no núcleo; o contrato Laravel só carrega quando `artisan` casa.
- Um plugin instalado no **escopo de projeto** não acompanha o update do escopo
  de usuário. Liste as instalações com `claude plugin list` e atualize cada uma de
  escopo de projeto de dentro do projeto:
  `claude plugin update mktux@mktux-harness -s project`.

---

## Memória de longo prazo

Memória é **opcional**: sem nenhuma, o ralph roda igual. O default é o
[ai-memory](https://github.com/akitaonrails/ai-memory): um servidor local
(`127.0.0.1:49374`), com a memória numa wiki markdown versionada em git e hooks
no Claude Code e no Codex. Outro plugin de memória também serve; veja
[Outro plugin de memória](#outro-plugin-de-memória).

### Instalar (Linux, uma vez por máquina)

```bash
# binário em ~/.local/bin (o install.sh confere o SHA-256 da release) e
# servidor como serviço systemd --user em 127.0.0.1:49374, sem root
curl -fsSL https://github.com/akitaonrails/ai-memory/releases/latest/download/install.sh | sh
ai-memory setup --agent claude-code --agent codex

# hooks com o projeto resolvido pela raiz do repo, como no macOS
ai-memory install-hooks --agent claude-code --project-strategy repo-root --apply
ai-memory install-hooks --agent codex       --project-strategy repo-root --apply
```

- **Serviço:** `systemctl --user status ai-memory.service`; log em
  `journalctl --user -u ai-memory.service -f`. Para o servidor seguir no ar
  depois do logout (um loop rodando por ssh, por exemplo):
  `loginctl enable-linger "$USER"`.
- **Vindo de outra máquina:** a memória mora no data dir do ai-memory, não no
  repo. `ai-memory backup` na máquina antiga e `ai-memory restore` aqui; veja o
  [lifecycle-ops](https://github.com/akitaonrails/ai-memory/blob/main/docs/lifecycle-ops.md).

### Instalar (macOS, uma vez por máquina)

```bash
# binário nativo (Apple Silicon; Intel: troque aarch64 por x86_64)
mkdir -p ~/Applications/ai-memory && cd ~/Applications/ai-memory
gh release download -R akitaonrails/ai-memory -p 'ai-memory-macos-aarch64.tar.gz*'
shasum -a 256 -c ai-memory-macos-aarch64.tar.gz.sha256
tar -xzf ai-memory-macos-aarch64.tar.gz && ./ai-memory init
ln -sf "$PWD/ai-memory" ~/.local/bin/ai-memory

# servidor como serviço de login (launchd), em 127.0.0.1:49374
mkdir -p ~/Library/Logs/ai-memory
sed -e "s|__AI_MEMORY_BIN__|$PWD/ai-memory|" -e "s|__HOME__|$HOME|" \
  packaging/launchd/com.github.akitaonrails.ai-memory.plist \
  > ~/Library/LaunchAgents/com.github.akitaonrails.ai-memory.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.github.akitaonrails.ai-memory.plist

# hooks + MCP nas duas engines
ai-memory install-hooks --agent claude-code --project-strategy repo-root --apply
ai-memory install-hooks --agent codex       --project-strategy repo-root --apply
ai-memory install-mcp   --client claude-code --apply
ai-memory install-mcp   --client codex       --apply
```

- **Codex:** hook novo só roda depois de confiado. Abra o `codex` uma vez e
  escolha *Trust all* em `/hooks`.
- **Atualizar:** `ai-memory upgrade` (2.5+) baixa a release, confere o
  `.sha256`, troca o binário e reinstala os hooks. Antes de versão major, faça
  backup, porque as migrations só andam para frente:
  `ai-memory backup --to ~/ai-memory-backup.tar.gz`. Depois reinicie o
  servidor (Linux: `systemctl --user restart ai-memory.service`; macOS:
  `launchctl kickstart -k gui/$(id -u)/com.github.akitaonrails.ai-memory`)
  e confira o `ai-memory doctor`. A reinstalação pode reordenar os grupos do
  `~/.codex/hooks.json`; o Codex guarda a confiança dos hooks pela posição,
  então pede de novo em `/hooks`.
- **Nome do projeto (3.0+):** checkout com remote git ganha o nome do caminho
  do remote (`dono-repo`), não o da pasta. A primeira captura depois do
  upgrade renomeia o projeto existente no lugar: mesmo id, mesmas páginas.
- **Plugin (3.0+):** o ai-memory também vem como plugin do Claude Code e do
  Codex (`ai-memory@ai-memory`). O ralph isola as duas formas. Use uma, não as
  duas.
- **`install-mcp --client codex` falhando com `invalid inline table`:** o
  parser TOML do ai-memory não aceita tabela inline multilinha (TOML 1.1) no
  seu `~/.codex/config.toml`. Adicione à mão:

  ```toml
  [mcp_servers.ai-memory]
  url = "http://127.0.0.1:49374/mcp"
  default_tools_approval_mode = "approve"
  ```

### O que o ralph faz com ele

- **Uma página por fase.** Depois do commit, o ralph roda `ai-memory
  write-page` e grava `ralph/<feature>/phase-NN.md` (tier `episodic`, tags
  `ralph` e `<feature>`). A página leva o SHA do commit, a engine, os ciclos,
  os arquivos alterados e o plano da fase. É um POST determinístico: não usa
  LLM nem abre sessão extra, e vale nas duas engines. Rodar de novo com
  `--from` atualiza a página em vez de duplicar.
- **Sessões isoladas dos hooks do ai-memory.** O `SessionStart` do ai-memory
  consome o handoff pendente (o GET é destrutivo) e o injeta como contexto.
  Sem isolamento, a fase 1 comeria o handoff que *você* deixou, cada sessão
  receberia o "onde parou" da anterior e o juiz do portão 3 deixaria de ser
  independente. Quando o preflight acha os hooks ou o plugin do ai-memory na
  config de usuário, toda sessão do ralph (smoke, implementação, portão 3)
  roda sem eles:
  - **Claude:** `--setting-sources project,local` mais `--settings` com o seu
    `settings.json` *menos* os hooks do ai-memory, com `ai-memory@…` em
    `false` no `enabledPlugins`. Modelo, effort, os outros plugins e os seus
    outros hooks continuam.
  - **Codex:** `-c hooks.state={...={enabled=false}}` só nos handlers do
    ai-memory, e `-c plugins={"ai-memory@…"={enabled=false}}` quando o plugin
    está instalado. A confiança dos outros hooks continua.
  - Precisa de `jq` para os hooks. Hooks ou plugin do ai-memory ligados na
    config de **projeto** não são detectados.
- **Falha aberta.** Sem o binário, a memória desliga em silêncio. Com o
  servidor fora do ar, o preflight avisa. Se a escrita falhar, a fase avisa e
  segue válida. Memória é registro, não portão.

Para consultar depois, peça ao agente "busque na memória a fase 3 da feature
X" (MCP `memory_query`), ou rode `ai-memory search "..."`.

### Outro plugin de memória

O ralph toca a memória em dois pontos, e os dois aceitam outro plugin:

- **Isolamento: `RALPH_ISOLATE`.** Lista os nomes a tirar das sessões do
  ralph, separados por espaço ou vírgula (default `ai-memory`). Para cada
  nome, o ralph desliga os handlers de hook cujo comando contém o nome e o
  plugin `<nome>@<marketplace>`, do mesmo jeito descrito acima. Liste ali
  qualquer plugin que injete contexto no `SessionStart`, de memória ou não. A
  lista substitui o default: para isolar o ai-memory junto, inclua-o.

  ```bash
  export RALPH_ISOLATE="ai-memory meu-plugin"
  ```

- **Página por fase: `RALPH_MEMORY_CMD`.** Troca o `ai-memory write-page` por
  um comando seu. O ralph roda o comando com `bash -c`, na raiz do projeto,
  com o caminho da página (`ralph/<feature>/phase-NN.md`) em `$1` e o corpo
  markdown na entrada padrão. A saída vai para
  `.phases/logs/phase-NN.memory.log`; exit diferente de 0 vira aviso e a fase
  continua válida. Com ele definido, o ralph não chama o ai-memory nem confere
  o servidor.

  ```bash
  # grava cada fase numa pasta de notas
  export RALPH_MEMORY_CMD='mkdir -p ~/notas/"$(dirname "$1")" && cat > ~/notas/"$1"'
  ```

### `/mktux:ai-context` e o bloco do ai-memory

O `ai-memory install-instructions` grava um bloco
`<!-- ai-memory:start -->…<!-- ai-memory:end -->` no `CLAUDE.md`/`AGENTS.md`.
O `/mktux:ai-context` trata esse bloco como externo: preserva o bloco
intacto ao regenerar o `AGENTS.md` e nunca o semeia como conteúdo escrito à
mão.

---

## Auditoria de segurança

Uma auditoria de segurança de caixa-branca da aplicação inteira, em quatro
etapas. Cada etapa termina num gate mecânico, e toda decisão que pede
julgamento vai para você num checkpoint humano. O pipeline segue uma regra:
**nada é aceito pela palavra de um agent.**

- **O mapa é conferido, não confiado.** Um script que não depende do agent
  lista todo ponto de entrada da aplicação, e um gate compara essa lista com o
  inventário linha a linha. Rota que ficou de fora reprova o gate.
- **Achado é reproduzido, não só afirmado.** Para cada achado, a análise
  escreve uma prova de conceito (PoC). Quem roda o PoC é o `ralph`, não o
  agent, numa cópia isolada e descartável da aplicação. Exit 0 quer dizer que o
  ataque funcionou.
- **Uma segunda sessão confere a primeira.** Um verificador independente e
  read-only julga cada check, inclusive os que a análise deu como limpos.
- **Quem decide é você.** Que papel pode fazer o quê, se o sandbox é seguro
  para rodar e o que fazer com cada achado são decisões suas, em três
  checkpoints (CP1–CP3). Nenhum agent responde por você.
- **A correção também é provada.** Toda correção começa por um teste de
  regressão que repete o ataque. O achado só fecha quando a auditoria seguinte
  não consegue mais reproduzi-lo.

Trabalha só na sua cópia local: nunca toca um ambiente implantado e nunca lê o
`.env`. Tudo o que ela escreve vai para `.spec/security/`, que fica fora do git
via `.git/info/exclude`, porque essa pasta guarda o mapa da sua superfície de
ataque e exploits que funcionam.

### Visão geral

```
  /mktux:security                       roteador: mostra o estado, avança UM passo
        │
        ├──▶ 1. /mktux:security-recon      o mapa: LIFECYCLE.md, SURFACE.md, ACCESS.md
        │                                  gate check-surface.sh · CP1: papéis e regras de acesso
        ├──▶ 2. /mktux:security-sandbox    cópia Docker isolada da app, personas por papel
        │                                  gate check-sandbox.sh --live · CP2: sua aprovação
        ├──▶ 3. ralph --audit              terminal, sem ninguém olhando: um item por sessão fria
        │                                  análise → PoCs no sandbox → verificador
        └──▶ 4. /mktux:security-triage     REPORT.md por causa raiz · CP3: uma decisão por achado
                                           FIXES.md: uma fase do ralph por causa raiz a corrigir
        │
        ▼
  ralph .spec/security/FIXES.md          teste de regressão primeiro, depois a correção; um commit por fase
  ralph --audit                          re-audita só o que as correções mudaram
  /mktux:security-triage                 os achados corrigidos voltam como resolvidos
```

| Etapa | Roda em | Escreve (em `.spec/security/`) | Gate mecânico | Checkpoint humano |
|---|---|---|---|---|
| 1 — mapa | uma sessão | `LIFECYCLE.md`, `SURFACE.md`, `ACCESS.md`, `enumerate.sh`, `deps-audit.sh` | `check-surface.sh` | CP1: papéis, tipos de entrada, as perguntas de autorização que o código não responde |
| 2 — sandbox | uma sessão, com Docker Compose | `SANDBOX.md`, `sandbox/` | `check-sandbox.sh`, estático e `--live` | CP2: você aprova o sandbox |
| 3 — auditoria | o terminal, sem ninguém olhando | `audit/` | os portões do `ralph --audit` | nenhum: roda sozinha |
| 4 — triagem | uma sessão | `REPORT.md`, `DECISIONS.tsv`, `FIXES.md`, `triage/` | `check-triage.sh` | CP3: uma decisão por achado |

O `/mktux:security` mostra o estado de cada artefato e chama o próximo passo.

### Começo rápido

Numa sessão do Claude Code (no Codex, mencione a skill: `$mktux:security`). As
quatro skills de segurança só entram quando você as chama: ficam fora da lista
de skills que o modelo vê, nas duas engines.

```
/mktux:security                  # onde estou, qual o próximo passo
/mktux:security-recon            # etapa 1, termina no CP1
/mktux:security-sandbox          # etapa 2, termina no CP2
```

No terminal:

```bash
ralph --audit --to 3             # etapa 3: os três itens de maior risco primeiro, para conferir o setup
ralph --audit --dashboard        # depois o SURFACE.md inteiro; reaproveita o que já auditou
```

De volta ao Claude Code:

```
/mktux:security-triage           # etapa 4, termina no CP3 e escreve o FIXES.md
```

E o ciclo que fecha os achados, no terminal:

```bash
ralph .spec/security/FIXES.md --dashboard   # aplica as correções, um commit por fase
ralph --audit --dashboard                   # re-auditoria incremental: só o que mudou
```

Depois, `/mktux:security-triage` mais uma vez: os achados que as correções
fecharam voltam como resolvidos.

### Etapa 1 — `/mktux:security-recon`

```
/mktux:security-recon [contexto opcional]
```

Mapeia a aplicação antes de qualquer auditoria. Esta etapa nunca procura
vulnerabilidade: só registra por onde a requisição entra e o que a protege.
Produz:

| Artefato | Conteúdo |
|---|---|
| `LIFECYCLE.md` | por onde a requisição entra e todo caminho que ela pode seguir: entrypoints, estágios do pipeline em ordem de execução, fronteiras de confiança, papéis, mecanismos globais (mapeados para o OWASP Top 10:2025) |
| `enumerate.sh` | script read-only que lista todo ponto de entrada, um por linha, em `.enum/<kind>.txt` |
| `deps-audit.sh` | auditoria read-only das dependências pelos lockfiles (a ferramenta de cada ecossistema; `osv-scanner` como fallback) em `audit/deps/` |
| `SURFACE.md` | o inventário no dialeto do `ralph`: uma `## Phase` por item de auditoria. `[G]` mecanismos globais, `[A]` grupos de acesso (rotas, operações GraphQL, ações de componente, jobs, consumers, tarefas agendadas, comandos de console), `[F]` fluxos de várias etapas |
| `ACCESS.md` | a matriz papel × entrada: o gabarito de autorização que separa defeito de regra |

Uma fase `[A]` do `SURFACE.md` registra só fatos. Os rótulos ficam em
português porque o gate os lê:

```markdown
## Phase 4: [A] Orders — order handler (tier: high)

Handler: `src/orders/handler.ext`
- [ ] E012 — `http GET /orders/{order}` → `show` (`src/orders/handler.ext:42`)
      Guarda: `auth` · authz: `OrderPolicy.view` (`src/orders/policy.ext:18`)
      Entrada: path `order` · query `include`
      Tags: takes-id, pii
```

E a linha dela no `ACCESS.md`, uma coluna por papel:

```markdown
| ID | Entrada | guest | member | admin | Fonte | Confiança |
|---|---|---|---|---|---|---|
| E012 | `http GET /orders/{order}` | deny | own | allow | `src/orders/policy.ext:18` | medium |
```

Uma célula é `allow`, `deny`, `own` (só os registros do próprio ator),
`tenant` (só dentro do tenant do ator), `cond` (condição de negócio, descrita em
`Fonte`) ou `?` (ainda sem gabarito).

- **Inventário, não análise.** Cada entrada registra só fatos: handler,
  guardas, nomes dos inputs, tags.
- **Completude mecânica.** A skill roda o `enumerate.sh`, e o
  `scripts/check-surface.sh` compara a saída com o inventário linha a linha.
  Toda divergência precisa estar justificada no próprio arquivo.
- **Tier computado, nunca julgado.** Vem das tags de cada entrada (`critical` →
  `low`), e as fases seguem essa ordem. Uma auditoria interrompida já cobriu os
  itens de maior risco.
- **Checkpoint humano (CP1).** Você confirma os papéis e os tipos de entrada e
  responde só as perguntas de autorização que o código não responde. Célula
  inferida da *ausência* de checagem nunca vira regra: código sem a checagem
  não diz se ela deveria existir. Célula sem resposta fica `?`.
- **Dependência auditada, não lembrada.** O `deps-audit.sh` confere os
  lockfiles contra as bases de advisories. Depois, um item fixo do inventário
  decide, advisory por advisory, se o código vulnerável é alcançável na
  aplicação.

O perfil de stack diz como listar as entradas, onde moram os mecanismos globais
e como auditar as dependências (`skills/security-recon/references/<perfil>.md`,
para Laravel, Node.js e Python). Projeto sem perfil é mapeado pelo vocabulário
genérico, a partir do código e do `AGENTS.md`.

### Etapa 2 — `/mktux:security-sandbox`

```
/mktux:security-sandbox [contexto opcional]
```

Monta a cópia descartável da aplicação onde as provas de conceito rodam,
sozinhas, sem ninguém olhando. Por isso nada aqui é aceito pela palavra de um
agent: o sandbox passa por um gate, sobe, é sondado, e só então vai para a sua
aprovação.

**Por que não o ambiente de dev.** Atacar o seu ambiente de dev seria perigoso e
enganoso ao mesmo tempo:

- o banco de dev tem os seus dados, e um PoC pode apagar ou reescrever
  registros;
- o dev roda com debug ligado, então o PoC veria stack traces que um atacante
  nunca vê. O sandbox roda a aplicação **como a produção roda**: modo produção,
  debug desligado;
- o dev fala com serviços reais: um PoC poderia mandar e-mail de verdade ou
  sair para a internet;
- o dev não tem como voltar o estado entre um ataque e outro.

**Do que um sandbox é feito.** Um projeto Docker Compose próprio
(`<projeto>-secsandbox`), desenhado para a aplicação em questão:

| Serviço | Papel |
|---|---|
| `app` | a aplicação, construída a partir do runtime e dos manifestos de dependência do projeto. Código-fonte montado só leitura, entrada por entrada; nunca o `.env` real |
| banco, cache, fila | os engines que a aplicação usa, nas versões do dev, populados pelos seeders do próprio projeto mais as personas |
| `runner` | onde os PoCs rodam: `sh`, `curl` e o que um PoC precisar (ex.: `jq`). Nunca monta o código-fonte nem recebe a configuração da app, então ataca só por HTTP, como alguém de fora |
| um fake por dependência externa | uma caixa de e-mail falsa, um emulador de object storage, um stub HTTP que responde no lugar de uma API de terceiro (e registra toda requisição de saída, que é como um SSRF aparece) ou um driver null/log |
| worker | só quando a superfície tem jobs ou consumers |

Produz:

| Artefato | Conteúdo |
|---|---|
| `SANDBOX.md` | serviços, o fake de cada dependência externa, personas, estratégia de reset (medida), isolamento e limites (o que o sandbox **não** reproduz da produção) |
| `sandbox/compose.yaml` | o projeto Compose: só redes `internal`, nenhuma porta publicada, nenhuma rota para o host nem para a internet em tempo de execução |
| `sandbox/sandbox.sh` | o contrato de máquina (tabela abaixo) |
| `sandbox/.env.sandbox` | configuração falsa, com segredos gerados para o sandbox |
| `sandbox/personas.env` | credenciais sintéticas para cada papel do `ACCESS.md`: dois atores por papel humano, para testar "A mexe no recurso de B" |
| `sandbox/selftest-mutate.sh` | uma mudança de estado no formato de PoC, que o gate usa para provar o reset |

O `sandbox.sh` é o único jeito de o `ralph` e o gate mexerem no sandbox:

| Comando | O que faz |
|---|---|
| `up` | build, start, migrations, seeders e personas, e tira o snapshot pristino |
| `health` | exit 0 quando a aplicação responde dentro da rede do sandbox, sondada a partir do `runner` |
| `reset` | restaura o snapshot: banco, storage gravável, caixas e logs dos fakes |
| `fingerprint` | uma linha: um hash do estado que importa, para provar que o reset devolveu tudo |
| `exec [--in runner\|app] <script>` | roda um script do host dentro de um container (default `runner`) |
| `status` | `running` ou `stopped` |
| `down` | remove containers, redes e volumes; as imagens ficam |

- **Isolamento provado, não prometido.** O `scripts/check-sandbox.sh` confere o
  `compose.yaml` e o `sandbox.sh` sem subir nada. Com `--live`, sobe o sandbox
  e prova que:
  - o runner alcança a aplicação, mas não a internet nem as portas do host;
  - o fingerprint é determinístico;
  - uma mutação muda o estado e o `reset` o restaura (cronometrado);
  - o `down` não deixa nada para trás.
- **Leitura antes de rodar.** A skill lê o `sandbox.sh` e o `compose.yaml`
  inteiros antes de executar qualquer coisa na sua máquina.
- **Ambiente de dev intocado.** O sandbox nunca estende, sobe ou para os
  containers de dev. O gate reprova o `sandbox.sh` que cita um wrapper de
  ambiente de dev: os genéricos (`ddev`, `lando`, `docksal`) e os que cada
  perfil declara em `profile_dev_wrappers`.
- **Segredo nunca reaproveitado.** O gate compara os valores do sandbox com os
  do `.env` real sem nunca imprimir um valor, só o nome da chave.
- **Checkpoint humano (CP2).** Você aprova uma vez. A aprovação fica presa a um
  hash dos arquivos de `sandbox/`: qualquer mudança depois a invalida, e o
  `ralph --audit` se recusa a rodar até você aprovar de novo.

**No dia a dia.** Você nunca sobe o sandbox na mão: o `ralph --audit` roda o
`up` quando o encontra desligado. Num run real, o reset levou 1,5 s, o primeiro
build cerca de 2 minutos e um `up` com as imagens em cache cerca de 30 s. Para
liberar a máquina entre uma auditoria e outra:

```bash
bash .spec/security/sandbox/sandbox.sh down   # containers, redes, volumes; mantém as imagens
```

A aprovação sobrevive ao `down`, porque o estado de execução não entra no hash.
Já uma correção que muda dependências (lockfile) ou migrations deixa o sandbox
desatualizado: refaça-o com `/mktux:security-sandbox` antes da re-auditoria.

O perfil de stack diz como o stack serve HTTP, roda migrations, seeders e
workers, onde escreve e que segredos exige
(`skills/security-sandbox/references/<perfil>.md`). Precisa de Docker Compose.

### Etapa 3 — `ralph --audit`

```bash
ralph --audit --dashboard            # o SURFACE.md inteiro
ralph --audit --to 3                 # um pedaço, para conferir o setup antes do run completo
ralph --audit --from 12 --to 20      # qualquer faixa; o store guarda o que já foi auditado
ralph --audit --full                 # ignora o store e reanalisa tudo
ralph --audit --engine codex         # mesmos portões no Codex (ver "Claude Code e Codex")
```

Roda no terminal, sem ninguém olhando. Cada fase do `SURFACE.md` é um item de
auditoria, numa sessão fria, em três passos:

1. **Análise.** A sessão lê o código e escreve só em `.spec/security/audit/`:
   `findings/phase-NN.md`, com um `CHECK <ID>: CLEAN|NA|FINDING` por item e o
   seu `where:` (arquivo:linha), e, para cada achado que dá para provar, um PoC
   `poc/<ID>.sh`. A sessão não tem shell (Claude: Read, Glob, Grep, Write,
   Edit; Codex: `--sandbox workspace-write`, sem rede nem Docker) e nunca roda
   o PoC ela mesma.
2. **PoCs.** O `ralph` roda cada PoC no sandbox aprovado. Ele reseta o sandbox
   antes de cada um e no fim, e carrega as personas no ambiente. O contrato é
   exit 0 quando o ataque reproduziu e exit 3 quando a defesa segurou. Qualquer
   outro exit, um timeout (`RALPH_POC_TIMEOUT`, 180 s) ou um exit 3 depois de
   erro de shell conta como PoC quebrado: volta para a análise com a saída.
3. **Verificador independente.** Uma sessão read-only (Claude: `sonnet`; Codex:
   `gpt-6.2-sol` com esforço `medium`) julga cada check contra o código.
   Rejeitar um CLEAN ou NA devolve a fase para a análise; rejeitar um FINDING o
   torna `REJECTED`.

Cada check termina com um veredito, em `results/phase-NN.tsv`:

| Veredito | Significado |
|---|---|
| `CLEAN` | a defesa existe, e o verificador concordou depois de ler o código |
| `NA` | o check não se aplica a este item |
| `CONFIRMED` | achado cujo PoC reproduziu o ataque no sandbox |
| `SUSPECT` | achado cujo PoC não reproduziu, ou que não dava para provar no sandbox |
| `REJECTED` | achado que o verificador não sustentou; a triagem ainda o vê |

Achado não é falha: a fase fica verde quando os portões passam, sejam quais
forem os vereditos. O `ralph` nunca commita neste modo. O run inteiro aborta,
mesmo com `--keep-going`, quando:

- a análise escreve fora de `audit/`. Nada é revertido, e o relatório lista o
  que mudou;
- um `reset` do sandbox falha;
- o preflight encontra árvore suja, sandbox que não confere mais com a
  aprovação, sandbox que o `up` não traz de volta, ou um `deps-audit.sh` que
  mexeu no projeto.

O perfil de stack acrescenta ao checklist genérico de cada tag o que conferir
naquele stack (`profile_security_notes`). Com `--dashboard`, o painel mostra o
placar de achados, as fases reaproveitadas do store e o que o `ralph` está
fazendo entre uma sessão e outra.

**Re-auditoria incremental.** Toda fase auditada vai para o store
(`audit/store/<ckey>/`), chaveado pelo conteúdo, não pelo ID posicional, junto
com o hash de todo arquivo de que a análise dependeu: os citados na fase, os
`where:` dos achados e os que a sessão leu. No run seguinte, a fase cujos
arquivos, linha do `ACCESS.md` e versão do prompt não mudaram é reaproveitada
sem sessão. Assim, um run interrompido retoma de onde parou, `--from`/`--to`
auditam em pedaços, e depois de uma correção só as fases tocadas são
reanalisadas. `--full` reanalisa tudo.

### Etapa 4 — `/mktux:security-triage`

```
/mktux:security-triage [contexto opcional]
```

Transforma os vereditos da auditoria em decisões, e as decisões em trabalho.
Nunca roda PoC e nunca muda código da aplicação. Produz:

| Artefato | Conteúdo |
|---|---|
| `triage/inventory.tsv` | todo achado das fases auditadas (`CONFIRMED`, `SUSPECT`, `REJECTED`), mais os decididos que sumiram, cada um com o seu estado. Escrito pelo `scripts/check-triage.sh collect` |
| `REPORT.md` | os achados agrupados por **causa raiz**: um controle que falta ou está quebrado, fechado por uma correção. Cada causa raiz traz uma severidade, a evidência, os advisories de dependência por alcance, os limites do sandbox e um checklist manual |
| `DECISIONS.tsv` | a sua decisão por achado, presa a uma chave estável do achado (conteúdo, não o ID posicional) |
| `FIXES.md` | uma fase do `ralph` por causa raiz a corrigir: o teste de regressão derivado do PoC primeiro, depois a correção mínima |

**A severidade tem critério escrito.** Cada causa raiz diz por escrito impacto
× facilidade de exploração: por exemplo, *impacto severo (dinheiro) × exploração
fácil (sem autenticação) = critical*. Causa raiz sem nenhum membro `CONFIRMED`
fica em `medium` ou abaixo, a menos que o relatório diga por escrito por que o
risco se sustenta sem reprodução.

**Todo achado tem um estado**, recalculado a cada triagem, para que você só seja
perguntado sobre o que mudou:

| Estado | Quando | Perguntado de novo? |
|---|---|---|
| `new` | sem decisão registrada | sim |
| `revalidate` | aceito ou falso positivo, e o código de que depende mudou; ou fix decidido, o código mudou e o achado persiste; ou em investigação | sim, mostrando a decisão anterior |
| `pending-fix` | fix decidido, código igual: ainda não aplicado | não; continua no `FIXES.md` |
| `carried` | aceito ou falso positivo, código igual | não; listado nas decisões herdadas |
| `resolved` | tinha decisão aberta e a auditoria não o acha mais | não; listado como resolvido, uma vez |

**Você decide, só no CP3**, em ordem de severidade. Cada causa raiz `critical`
e `high` ganha a sua própria pergunta. Em `medium`, `low` e `info`, dá para
resolver primeiro uma severidade inteira de uma vez (corrigir, aceitar ou
investigar todas) ou ir uma a uma. Falso positivo é sempre julgado uma causa
raiz por vez, e causa raiz com membro `revalidate` sempre ganha pergunta
própria, com a decisão anterior e o motivo de ter voltado:

| Decisão | Efeito |
|---|---|
| corrigir (`fix`) | entra no `FIXES.md`: teste de regressão a partir do PoC, depois a correção; o `ralph` aplica |
| aceitar o risco (`accept`) | conhecido e aceito, com motivo obrigatório; não é perguntado de novo até o código dele mudar |
| falso positivo (`false-positive`) | o achado não se sustenta, com motivo obrigatório; não é perguntado de novo até o código dele mudar |
| investigar (`investigate`) | sem decisão agora; perguntado de novo na próxima triagem |

**O plano de correções é escrito para o verificador.** O portão 3 do `ralph`
julga cada task item a item, então o `FIXES.md` usa uma lista fechada de
cenários que o `check-triage.sh fixes` exige. Uma fase fica assim. Os rótulos e
as frases fixas ficam em português porque o gate os lê; a prosa segue a língua
em que você escreve:

```markdown
## Phase 1: RC01 — Webhook de pagamento aceito sem verificar a assinatura (severity: critical)

Achados: 636a8b8f46344897/A08
**Read first:** `REPORT.md` `RC01: Webhook de pagamento aceito sem verificar a assinatura (severity: critical)`; findings `.spec/security/audit/findings/phase-15.md`

- [ ] **Task:** Teste de regressão — `tests/security/payment_webhook_signature.test.ext` (arquivo novo) cobre estes cenários, um caso de teste cada:
  - **Ordem:** escreva este teste antes da correção e confirme que ele falha contra o código atual; só então corrija
  - **Arquivos:** `tests/security/payment_webhook_signature.test.ext`
  - **Cenários:**
    - guest envia `POST /webhooks/payment` sem assinatura (PoC `.spec/security/audit/poc/E214.sh`) → resposta 401 e nenhum pedido liberado
    - o mesmo webhook com assinatura HMAC válida → resposta 200 e o pedido liberado (controle)
- [ ] **Task:** Correção — verificar a assinatura HMAC antes do handler
  - **Arquivos:** `src/webhooks/verify_signature.ext`, `src/routes.ext`
  - **Acceptance criteria:**
    - a rota `POST /webhooks/payment` passa pela verificação de assinatura antes do handler
    - assinatura ausente ou inválida devolve 401 antes de qualquer escrita no banco
```

O que o gate confere nesse plano:

- todo fix decidido está em exatamente uma fase, com o teste de regressão
  primeiro;
- a task de teste cita um arquivo, diz se ele é novo ou existente (no
  existente, acrescentam-se casos, nunca se reescreve) e lista de 1 a 8
  cenários no formato `<situação> → <resultado>`;
- o cenário de cada achado é
  ``<ator> envia `<entrada>` <input do ataque> (PoC `<caminho>`) → <resultado>``:
  a entrada atacada, igual à linha dela no `SURFACE.md` (o que leva o teste
  pela rota, e não direto ao handler), depois a única coisa que o ataque muda,
  depois o PoC como referência;
- todo PoC é citado num cenário, nunca numa nota à parte;
- os sub-itens vêm de um conjunto fechado: `**Ordem:**`, `**Arquivos:**` e
  `**Cenários:**` no teste, `**Arquivos:**` e `**Acceptance criteria:**` na
  correção;
- o `**Read first:**` cita o heading da causa raiz no `REPORT.md`. O `ralph` põe
  essa seção, e só ela, no prompt da sessão de correção.

Artefato vermelho volta ao agent que o escreveu, por no máximo 2 ciclos, e
nunca chega a você nem ao `ralph`. Os outros gates da triagem conferem que todo
achado está em exatamente uma causa raiz, que a confiança foi recalculada, que
a evidência está citada e que as listas de herdados e resolvidos estão exatas.

**Rodando o plano.** O `ralph` reconhece o carimbo da triagem na linha 2 do
`FIXES.md` e muda dois defaults: a engine é o Claude, como na auditoria, e o
portão 3 usa o verificador da auditoria (Sonnet no Claude, `gpt-6.2-sol` com
esforço `medium` no Codex) em vez do barato. O verificador trata o PoC citado
num cenário como a referência do achado, não como um roteiro a copiar: o teste
manda o mesmo ataque pelo cliente de teste do próprio projeto, com os seus
próprios valores, e nunca roda o PoC. O perfil de stack diz como o teste de
regressão é escrito e como uma dependência é atualizada
(`skills/security-triage/references/<perfil>.md`).

### Claude Code e Codex

Toda etapa roda nas duas engines, com os mesmos gates. No Claude Code, as
skills delegam para subagents (`security-recon`, `security-surface`,
`security-sandbox`, `security-triage`, `security-fixplan`); o Codex não tem
subagent, então a skill roda os mesmos passos na própria sessão. A exceção é o
trabalho que repete um ataque: a política de cibersegurança da OpenAI o recusa
ou o dilui, então esse trabalho roda no Claude por padrão.

| Passo | Claude Code | Codex |
|---|---|---|
| Etapa 1 — recon | ✅ | ✅ |
| Etapa 2 — sandbox | ✅ | ✅ |
| Etapa 3 — `ralph --audit` | ✅ padrão | `--engine codex`: o classificador pode recusar as fases que escrevem PoC (`[A]`/`[F]`), a menos que a conta tenha o acesso autorizado de segurança da OpenAI. Fase recusada falha na hora, sem ciclo de correção, e o relatório lista as fases para rodar no Claude |
| Etapa 4 — coleta, `REPORT.md`, CP3 | ✅ | ✅ |
| Etapa 4 — `FIXES.md` | ✅ | para antes do plano e mostra o comando do Claude Code; esse run reaproveita o relatório e as suas decisões |
| `ralph .spec/security/FIXES.md` | ✅ padrão | `--engine codex`: a sessão pode recusar, ou deixar "pendente" o teste que repete o PoC |

### Decisões de projeto, vindas de runs reais

Cada regra acima existe porque algo deu errado num run real:

- **O plano de correções é uma lista fechada de cenários, não prosa.** Com
  critérios de aceite em prosa, o portão 3 reprovou uma correção certa três
  ciclos seguidos, cobrando um detalhe diferente a cada vez. Com a lista
  fechada, a mesma fase passou em 2 ciclos.
- **O cenário nomeia a entrada atacada.** Sem ela, um teste montou a
  requisição na mão e chamou o handler direto, sem nunca passar pela rota que o
  ataque usou.
- **O PoC é referência, não roteiro.** Um cenário que só dizia "envia o pedido
  do PoC" fez o verificador cobrar uma cópia exata do PoC e reprovar um teste
  certo. Quando o cenário passou a dizer o input do ataque, a mesma fase passou
  em 1 ciclo (2m54s).
- **O verificador também confere os vereditos limpos.** Um verificador que
  rejeitou um CLEAN revelou um bug real que a primeira auditoria tinha deixado
  passar, e o PoC dele confirmou.
- **Recusa do provedor falha rápido.** O classificador da OpenAI recusou toda
  sessão de uma fase que escreve PoC, e o `ralph` gastou os três ciclos de
  correção na mesma recusa. Agora a recusa falha a fase na hora, e o trabalho
  que repete ataques roda no Claude por padrão.
- **O store guarda o que a sessão leu, não só o que ela citou.** Numa fase,
  37 dos 56 arquivos de que a análise dependeu só apareciam no transcript da
  sessão. Sem eles, uma re-auditoria poderia reaproveitar uma fase cujo código
  mudou.
- **Sessão de auditoria não carrega skill.** Uma sessão de análise no Codex
  carregou sozinha o roteador de segurança do harness. Os dois prompts da
  auditoria agora proíbem isso, e no Claude o `--disable-slash-commands` deixa
  as skills de fora.

### Matriz de acesso no `/mktux:review-phases`

Com `.spec/security/ACCESS.md` no projeto, o `security-auditor` que revisa cada
fase passa a julgar autorização contra a matriz. Código que libera mais do que a
célula diz é achado, com o ID da entrada, o papel e a célula. Célula `?` é
reportada como *sem gabarito*.

---

## O que seu projeto precisa ter

**Obrigatório**

- Repositório git, com a árvore de trabalho **limpa** quando o ralph rodar.
- `CLAUDE.md` e/ou `AGENTS.md` com as convenções do projeto. As sessões do ralph
  são frias: o que não está ali não existe para elas.
- Suite de testes que roda por um comando só — detectado sozinho (veja
  [Perfis de stack](#perfis-de-stack)), ou definido com `--test-cmd` /
  `RALPH_TEST_CMD`.

**Recomendado**

- `docs/features/` para os specs.
- Perfil Laravel: containers do Sail de pé, e um `.env.testing` próprio.

  > ⚠️ Sem `.env.testing`, rodar a suite com `--env=testing` cai no `.env` de
  > desenvolvimento — e um `migrate:fresh` apaga o banco de dev. Confirme que o
  > arquivo existe **antes** do primeiro run.

- Outras stacks: o ambiente de desenvolvimento preparado uma vez (`npm install`,
  `uv sync --extra dev`, ...). O ralph e o `test-runner` rodam os testes; nunca
  instalam nada.

---

## Referência de comandos

No Claude Code, tudo sob o namespace `/mktux:`. No Codex, peça em linguagem
natural — a skill de mesmo nome carrega. As skills de segurança são a
exceção: só carregam quando você as menciona (`$mktux:security`).

| Comando | Skill | O que faz |
|---|---|---|
| `/mktux:plan <slug> "<ideia>"` | `plan` | roteador: estado da cadeia + avança um passo |
| `/mktux:plan-feature-brief <slug> "<ideia>"` | `plan-feature-brief` | passo 0: entrevista → `feature-brief.md` |
| `/mktux:plan-feature-description <slug>` | `plan-feature-description` | passo 1 |
| `/mktux:plan-user-stories <slug>` | `plan-user-stories` | passo 2 |
| `/mktux:plan-database-schema <slug>` | `plan-database-schema` | passo 3 |
| `/mktux:plan-project-phases <slug>` | `plan-project-phases` | passo 4 |
| `/mktux:ralph` | `ralph` | referência operacional e diagnóstico |
| `/mktux:review-phases N` | `review-phases` | revisa o commit da fase N |
| `/mktux:setup` | `setup` | instala `ralph` no PATH, prepara o projeto |
| `/mktux:ai-context [caminho] [+id] [-id] [--adopt]` | `ai-context` | gera/atualiza `AGENTS.md` + `docs/agents/*.md` a partir do codigo implementado |
| `/mktux:security` | `security` | roteador da auditoria de segurança: estado de `.spec/security/` + avança um passo |
| `/mktux:security-recon [contexto]` | `security-recon` | etapa 1: mapa da requisição, inventário de entradas (`SURFACE.md`) e matriz de acesso (`ACCESS.md`) |
| `/mktux:security-sandbox [contexto]` | `security-sandbox` | etapa 2: sandbox Docker Compose isolado, personas por papel, gate estático e live, aprovação (CP2) |
| `/mktux:security-triage [contexto]` | `security-triage` | etapa 4: achados por causa raiz (`REPORT.md`), as suas decisões (CP3), plano de correção para o `ralph` (`FIXES.md`) |

A etapa 3 da auditoria de segurança não é um slash command: roda no terminal,
com `ralph --audit` (veja a [Etapa 3](#etapa-3--ralph---audit)).

Subagents (Claude Code): `test-runner`, `security-auditor`, `ai-context-inspector`,
`ai-context-core`, `ai-context-docs`, `security-recon`, `security-surface`,
`security-sandbox`, `security-triage`, `security-fixplan`.

---

## Diagnóstico

| Sintoma | Causa provável |
|---|---|
| `Contrato de formato violado` no preflight | heading `## Phase` fora de `## Phase N: <título>`. Uma fase com heading torto **some silenciosamente** do run |
| portão 3 reprova por `cobertura incompleta` ou índice fora da faixa | o verificador ignorou a lista numerada do prompt. Leia o veredito (`verify-M.last.txt`); se repetir, troque `RALPH_VERIFY_MODEL` |
| preflight aborta com `.harness/ esta versionado` | a telemetria foi commitada. `git rm -r --cached .harness` e commit |
| task sempre `NOT-CODE` | escrita como comando (`rode`, `confirme com git diff`). Reescreva como estado do código, ou marque `(manual)` se for mesmo procedimento |
| fase de fechamento reprova sem nada de errado no código | task de procedimento sem `(manual)`: o verificador tenta julgar o que não tem como ler. Marque `(manual)` |
| fase reprova em todo ciclo até esgotar | task com escape condicional (*"faça X, mas se ficar estranho, deixe"*). Na dúvida, o verificador escolhe INCOMPLETE |
| `Gate 3 — recurso aprovou` | o verificador barato reprovou, o ciclo de correção não mudou nada e o modelo de implementação aprovou o mesmo código. Normal. Se acontecer em toda fase, o verificador barato não está lendo o código: suba `RALPH_VERIFY_EFFORT` ou troque `RALPH_VERIFY_MODEL` |
| `Gate 3 — veredito emitido sem nenhuma leitura de arquivo` | o verificador respondeu sem abrir arquivo, então o código não foi julgado. O ralph tenta de novo uma vez com o modelo de implementação. Se acontecer em toda fase, suba `RALPH_VERIFY_EFFORT` ou troque `RALPH_VERIFY_MODEL` |
| fase com trabalho só em caminho ignorado sai como `JA IMPLEMENTADA` | as tasks não citam esses caminhos entre crases, e o ralph não os enxerga. Cite os caminhos nas tasks |
| fase travada depois de `recurso tambem reprovou` | o verificador barato e o modelo de implementação leram o mesmo código e reprovaram: agora a causa provável é a task |
| portão 2 sempre vermelho no primeiro run | Laravel: Sail parado, ou `.env.testing` ausente. Outras stacks: o ambiente de desenvolvimento nunca foi preparado (dependências, virtualenv) |
| o ralph ou o `test-runner` escolhe o comando de teste errado | confira com `mktux-profile.sh test-cmd` (veja [Perfis de stack](#perfis-de-stack)); sobreponha com `--test-cmd` ou `RALPH_TEST_CMD` |
| o `test-runner` devolve `ERROR:` de dependência faltando | o ambiente não está preparado. Ele nunca instala sozinho: rode o preparo que a linha cita (ex: `uv sync --extra dev`) |
| os hooks do Laravel não disparam | não há `artisan` no diretório atual nem acima dele — confira com `mktux-profile.sh name` |
| portão 0 vermelho com `recusou a sessao (politica de conteudo)` | o provedor da engine recusou a sessão pela política de conteúdo (num run real, um classificador de cibersegurança recusou toda sessão de uma fase). A fase não ganha ciclo de correção: rode-a com a outra engine, `--engine <outra> --from N --to N` |
| `gate 1 — sessao sem nenhuma acao` | o modelo respondeu sem chamar nenhuma ferramenta, em segundos: não leu nem escreveu nada. A causa é o modelo, não o plano, então não reescreva as tasks. Rode a fase com outro modelo (`--model <id> --from N --to N`; no Codex a mensagem lista os da sua conta) ou com a outra engine |
| `ralph --audit` aborta com `Aprovacao do sandbox nao confere` | os arquivos de `.spec/security/sandbox/` mudaram depois da sua aprovação (CP2). PoC nenhum roda num sandbox que ninguém aprovou: rode `/mktux:security-sandbox` de novo (gate ao vivo + CP2) |
| `ralph --audit` aborta com `Sandbox fora do ar` | o `sandbox.sh up` falhou e a aplicação não responde. Rode `bash .spec/security/sandbox/sandbox.sh up` e depois `health` na mão para ver o erro; o Docker está rodando? |
| `ralph --audit` aborta com `deps-audit.sh alterou o projeto` | a auditoria de dependências escreveu fora de `audit/deps/` (ela tem de ser read-only: nunca instala, nunca escreve lockfile). Nada foi revertido: revise o `git status` e corrija o script com `/mktux:security-recon` |
| a triagem de segurança no Codex para antes do `FIXES.md` | esperado: o modelo da OpenAI recusa ou dilui um plano de testes que repete um PoC. Rode `/mktux:security-triage` no Claude Code; ele reaproveita o relatório e as suas decisões e escreve só o plano |
| uma fase do `FIXES.md` no Codex deixa o teste do PoC "pendente", ou é recusada | a mesma política, na sessão de correção. Rode a fase sem `--engine` (o Claude é o padrão desse plano): `ralph .spec/security/FIXES.md --from N --to N` |
| o `ralph --audit` continua reanalisando fases que você não mexeu | algo de que elas dependem mudou: um arquivo citado, um arquivo que a sessão leu, a linha delas no `ACCESS.md` ou a versão do prompt da auditoria (um release do harness que muda o prompt de análise a incrementa, e toda fase roda de novo uma vez). Senão, compare com `git diff` |
| portão 0 vermelho com `passou de RALPH_SESSION_TIMEOUT` | um comando dentro da sessão esperou um input que nunca veio — prompt de confirmação, modo watch, servidor em primeiro plano. O prompt pede stdin fechado (`< /dev/null`); corrija o teste ou o comando que pergunta |
| o run reinicia da fase 1 depois de você editar o plano | editar o `project-phases.md` invalida o stamp e zera o `.progress`. Fase já commitada como `feat(phase-N): <título>` é revalidada contra HEAD sem sessão; `--from N` pula de vez as anteriores |
| `ralph: command not found` | rode o passo 3 da instalação, e confira que `~/.local/bin` está no PATH |
| `mktux-harness: não encontrei ralph.sh` | o plugin não está instalado nessa máquina, ou aponte `MKTUX_HARNESS_ROOT` para um clone |
| preflight aborta com `Hooks a isolar (...) em ... sem jq` | hooks listados em `RALPH_ISOLATE` estão na config de usuário e o isolamento precisa do `jq`. Instale o `jq`. Use `RALPH_HOOK_ISOLATION=0` só se aceitar que as sessões recebam o contexto deles (no ai-memory, seus handoffs) |
| `N hook(s) falharam nesta sessao` (ou no smoke test) | o Codex não executou os hooks do plugin: a sessão rodou sem a trava de releitura, sem os hooks do perfil e sem registro de tokens. Quase sempre o plugin foi atualizado ou instalado há pouco: o Codex invalida a confiança nos hooks a cada versão do plugin, mesmo sem mudança neles, e o `codex exec` não roda hook sem confiança. Por isso, depois de todo update: abra o `codex` no terminal, revise e aprove os hooks, e rode de novo |
| `Falha ao gravar a memoria da fase` | leia `.phases/logs/phase-NN.memory.log`. No ai-memory, se o servidor caiu: `ai-memory status` e `systemctl --user restart ai-memory.service` (Linux) ou `launchctl kickstart -k gui/$(id -u)/com.github.akitaonrails.ai-memory` (macOS). Com `RALPH_MEMORY_CMD`, o log tem a saída do seu comando. A fase continua válida |

Quando uma fase falhar, leia nesta ordem:

1. `.phases/logs/phase-NN.verify-M.log` — o que o verificador reprovou
2. `.phases/logs/phase-NN.test-M.log` — o que a suite reprovou
3. `.phases/logs/phase-NN.cycle-M.log` — o que a sessão tentou fazer

---

## O que tem na caixa

```
mktux-harness/
├── .claude-plugin/marketplace.json     manifesto do Claude Code
├── .codex-plugin/marketplace.json      manifesto do Codex
├── .agents/plugins/marketplace.json    manifesto padrão
└── plugins/mktux-harness/
    ├── .claude-plugin/plugin.json
    ├── .codex-plugin/plugin.json       skills + hooks
    ├── skills/                         ← FONTE ÚNICA, os dois engines leem
    │   ├── plan/                       roteador
    │   ├── plan-feature-brief/          passo 0: entrevista + template do brief
    │   ├── plan-feature-description/
    │   ├── plan-user-stories/
    │   ├── plan-database-schema/      references/laravel.md: convenções de banco
    │   ├── plan-project-phases/        o contrato do ralph + references/laravel.md
    │   ├── ralph/                      operação e diagnóstico
    │   ├── review-phases/              references/laravel.md: auditoria de segurança
    │   ├── setup/
    │   ├── ai-context/               arvore AGENTS a partir do codigo
    │   ├── security/                   roteador da auditoria de segurança
    │   ├── security-recon/             etapa 1 + references/{laravel,node,python}.md
    │   ├── security-sandbox/           etapa 2 + references/{laravel,node,python}.md
    │   └── security-triage/            etapa 4 + references/{laravel,node,python}.md
    ├── agents/                         só Claude: test-runner, security-auditor,
    │                                   ai-context-{inspector,core,docs},
    │                                   security-{recon,surface,sandbox,triage,fixplan}
    ├── hooks/
    │   ├── hooks.json                  Claude   (${CLAUDE_PLUGIN_ROOT})
    │   ├── codex-hooks.json            Codex    (${PLUGIN_ROOT})
    │   ├── shared/                     profile-hook (dispatcher), log-event
    │   ├── claude/                     log-tokens
    │   └── codex/                      log-tokens
    ├── profiles/laravel/               o que só projeto Laravel usa
    │   ├── profile.sh                  detecção, comando de teste, preflight, mapa de hooks
    │   ├── agents/                     notas do test-runner
    │   └── hooks/                      sail-guard (shared/), pint-and-test
    │                                   (claude/, codex/)
    └── scripts/
        ├── lib/profile.sh              contrato do perfil, detecção, fallback por manifest
        ├── lib/security-*.sh           ralph --audit: preflight, prompts, gates, store, run
        ├── mktux-profile.sh            o perfil, para os agents: name, test-cmd, notes
        ├── ralph.sh                    o orquestrador
        ├── ralph-watch.sh              painel ao vivo, read-only
        ├── test-ralph.sh               suite do próprio ralph
        ├── test-layout.sh              manifests, perfis, references, hooks, mktux-profile
        ├── check-surface.sh            gate do inventário de segurança (SURFACE + ACCESS x enumeração)
        ├── test-check-surface.sh       suite do check-surface.sh, uma rodada por awk
        ├── check-sandbox.sh            gate do sandbox (estático, --live, --approve)
        ├── test-check-sandbox.sh       suite do check-sandbox.sh, docker e curl falsos
        ├── test-ralph-audit.sh         suite do ralph --audit, sandbox.sh falso, uma rodada por awk
        ├── check-triage.sh             gate da triagem (collect, report, decisions, fixes)
        ├── test-check-triage.sh        suite do check-triage.sh, uma rodada por awk
        └── mktux-setup.sh              instala os wrappers no PATH
```

---

## Créditos

Começou a partir do
[Beer and Code Harness](https://github.com/beerandcodeteam/beer-and-code-harness)
(MIT © Beer and Code) e divergiu desde então: o contrato dos quatro portões, o
veredito `NOT-CODE` e o julgamento de `RALPH-CONTEST` no portão 3, as fases
Check-only, o timeout de sessão, os perfis de stack, o suporte ao Codex, o painel
`ralph-watch` e as regras de escrita de fase foram construídos e endurecidos em
runs de produção neste harness.

A auditoria de segurança (`/mktux:security-recon`, `/mktux:security-sandbox`,
`ralph --audit`, `/mktux:security-triage` e os gates delas) foi portada do pipeline de auditoria do mesmo projeto, a partir
do commit
[`fa9c123`](https://github.com/beerandcodeteam/beer-and-code-harness/commit/fa9c123),
e adaptada ao core agnóstico: comandos viraram skills, os idiomas de stack foram
para os perfis e os exemplos foram reescritos.

Licença: [MIT](LICENSE).
