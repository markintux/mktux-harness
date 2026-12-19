---
name: ralph
description: Referencia operacional do ralph, o orquestrador que executa um project-phases.md em sessoes frias com quatro gates mecanicos, e que no modo --audit audita o SURFACE.md da auditoria de seguranca. Use quando o usuario perguntar como rodar o ralph, quando um run falhar e precisar de diagnostico, quando pedir para retomar de uma fase, quando perguntar o que significa um veredito de gate, ou sobre o ralph --audit e seus achados.
---

# mktux — ralph

`ralph` le um `project-phases.md`, quebra em fases, e alimenta cada uma ao Codex
CLI ou ao Claude Code para implementacao automatica.

**Voce nao roda o ralph por conta propria.** Ele consome tokens e faz commit. So
rode quando o usuario pedir explicitamente, e sempre em foreground para ele
acompanhar.

## Invariantes

1. Cada fase **e** cada ciclo de correcao roda em **sessao nova**, com prompt
   auto-contido. Nunca reutiliza sessao.
2. Zero perguntas. Do inicio ao fim sem interacao humana.
3. Fase so e "completa" quando passa por 4 gates mecanicos — **nunca** pelo exit
   code da engine.
4. Limite de uso → espera o reset e re-executa a MESMA fase, sem consumir ciclo
   de correcao. Erro passageiro do provedor (modelo sem capacidade, sobrecarga,
   5xx) → re-executa a MESMA sessao com backoff, tambem sem consumir ciclo.
5. Um commit por fase concluida.

## Uso

```bash
ralph docs/features/<slug>/project-phases.md            # run completo
ralph docs/features/<slug>/project-phases.md --from 3   # retoma da fase 3
ralph docs/features/<slug>/project-phases.md --dashboard # painel neste terminal
ralph docs/features/<slug>/project-phases.md --to 4     # para depois da fase 4
ralph --audit --dashboard                               # auditoria de seguranca (ver Modo auditoria)
ralph .spec/security/FIXES.md --dashboard               # correcoes decididas na triagem (etapa 4)
ralph-watch                                             # painel em outro terminal
ralph --help                                            # referencia completa
```

Opcoes que mais importam:

| Flag | Efeito |
|---|---|
| `--engine codex\|claude` | engine (default: `codex`; no `--audit` e no `FIXES.md` da triagem, `claude`) |
| `--model <nome>` | modelo da engine |
| `--effort <nivel>` | raciocinio (codex: `low`..`ultra`, claude: `low`..`max`) |
| `--from N` | comeca na fase N, limpando do progresso as fases >= N |
| `--to N` | para depois da fase N |
| `--audit` | modo auditoria de seguranca (input default `.spec/security/SURFACE.md`) |
| `--full` | modo auditoria: ignora o store e reanalisa todas as fases da faixa |
| `--keep-going` | continua apos uma fase falhar (default: para) |
| `--max-cycles N` | ciclos de correcao por fase (default: 3) |
| `--no-verify` | desliga o gate 3 |
| `--test-cmd "<cmd>"` | comando de teste do projeto (gate 2) |
| `--verbose` | espelha a saida da engine na tela |

## Pre-requisitos

- Raiz de um repositorio git, com a **arvore de trabalho limpa**.
- Codex: `npm install -g @openai/codex` + `OPENAI_API_KEY`
- Claude: `npm install -g @anthropic-ai/claude-code` + `ANTHROPIC_API_KEY`
- Ambiente do perfil de stack **de pe** (ver *Perfis de stack*). Parado → abort
  no preflight, porque todo gate 2 falharia e queimaria os ciclos de correcao a
  toa.

## O que a sessao de uma fase recebe

Sessao fria, prompt auto-contido: preambulo de stack, o comando de teste do
gate 2, a fase, e o **recorte** dos documentos do plano.

O ralph le a linha `**Read first:**` da fase e os ids citados em qualquer ponto
dela, e recorta dos `.md` irmaos do plano so o que a fase aponta: secao pelo
titulo exato entre aspas, tabela pelo nome entre crases (o heading dela ou o
bloco DBML), regra por `BR-NN` e story por `US-N.N`, com as faixas
(`BR-07 through BR-14`) expandidas. Os
caminhos dos documentos continuam no prompt, para consulta pontual — a sessao e
instruida a nao ler nenhum inteiro, e a nao abrir o arquivo de fases.

Motivo: com "leia os documentos de contexto", 25 de 26 sessoes de um run real
leram todos os irmaos inteiros (~19k tokens, resident em todo turno seguinte).
Citacao vaga (*"all CLI-facing stories"*) nao e recortada — o contrato de como
citar esta na skill `plan-project-phases`.

## Os quatro gates

Por fase, em ordem. Todos verdes → commit. Qualquer vermelho → ciclo de correcao.

| Gate | O que e | Reprova? |
|---|---|---|
| **0** | a engine terminou de verdade (claude: `is_error` no JSON; codex: exit code), dentro de `RALPH_SESSION_TIMEOUT` | sim |
| **1** | a sessao escreveu codigo? **Sinal, nao veredito** — fase ja implementada faz a engine (corretamente) nao escrever nada. Conta o rastreado e o caminho ignorado que as tasks citam. **Excecao:** sessao que nao escreveu e nao chamou nenhuma ferramenta nao trabalhou: a fase para na hora, sem ciclo | so na excecao |
| **2** | suite de testes do projeto, rodada **pelo ralph**, fora da sessao do agente | sim |
| **3** | sessao verificadora independente, read-only, task a task | sim, em `INCOMPLETE` |

Gates verdes com a arvore limpa ⇒ a fase ja estava implementada em HEAD: marcada
como feita, sem commit.

### Gate 3 em detalhe

Roda em toda fase por default (`RALPH_VERIFY=always`). Usa modelo barato (claude:
haiku; codex: gpt-6.2-sol com esforco baixo) — e leitura e checklist, nao precisa
do modelo de implementacao. O `FIXES.md` da triagem (carimbo
`/mktux:security-triage` na linha 2) sobe para o verificador da auditoria
(claude: sonnet; codex: gpt-6.2-sol com esforco medio): ele julga se o teste de
regressao repete o ataque do PoC. `RALPH_VERIFY_MODEL`/`RALPH_VERIFY_EFFORT`
trocam os dois.

O ralph numera as tasks da fase no prompt do verificador e lista os arquivos
alterados na fase como ponto de partida. As ferramentas dependem da engine:

- **claude:** so `Read`, `Glob` e `Grep` (`--tools`), sem MCP e sem skills.
  **Nao tem Bash, nem shell, nem git.** Roda com `--output-format json`: o
  `.result` vira o veredito e o `num_turns` conta as leituras.
- **codex:** shell em sandbox read-only, instruido a nao rodar build, teste,
  typecheck ou lint e a nao ler dependencias de terceiros. O veredito sai da
  mensagem final (`-o`); as leituras sao os blocos `exec` do transcript.

Nas duas engines o veredito limpo fica em `phase-NN.verify-M.last.txt`.

Nas duas engines, lockfile so e aberto quando uma task ou contestacao o cita, e
por busca do nome do pacote, nunca inteiro.

Para cada task ele emite exatamente uma linha:

- `TASK n: DONE`
- `TASK n: INCOMPLETE — <o que falta>` → **reprova a fase**
- `TASK n: NOT-CODE — <o que precisa de um humano>` → nao reprova, vira pendencia
  manual no relatorio

**Task `- [ ] (manual) ...` nao passa pelo gate 3.** E procedimento tipado no
plano (formatador, build, suite, aparelho real). O ralph a tira da lista
numerada do verificador, mantendo a posicao das outras (`1, 2, 4`), descarta
veredito que ele emita para ela, e a lista em **Pendencias manuais** no
relatorio final, junto com os `NOT-CODE`. No painel ela aparece como Manual e
nao conta na barra de tasks. Fase so com tasks `(manual)` pula o gate 3.

**Sem veredito nao e reprovacao.** Verificador que nao emite nenhuma linha
`TASK` (a sessao caiu, ou terminou fora do formato) nao julgou o codigo. O ralph
abre uma sessao verificadora nova, com o modelo de implementacao; sem veredito de
novo, encerra a fase como `gate 3 — verificador sem veredito`, **sem ciclo de
correcao** — a sessao de correcao nao tem o que corrigir — e sem guardar nada no
memo. O codigo fica na arvore: commitado como `feat(phase-N): <titulo>`, o
proximo run o revalida sem sessao.

**Veredito sem leitura tambem e sem veredito.** O prompt traz a fase, nao o
codigo: `DONE` ou `INCOMPLETE` sem nenhuma leitura de arquivo nao julgou nada.
Num run real, na revalidacao de uma fase, o verificador rodou zero comandos e
devolveu 11/11 DONE em 8s. Log com `TASK` mas sem leitura (zero `exec` no codex,
`num_turns` 1 no claude) segue o caminho acima, com
`Gate 3 — veredito emitido sem nenhuma leitura de arquivo; descartado`. Fase so
de `NOT-CODE` passa, e log sem o sinal (formato que o ralph nao reconhece) nao
recusa nada.

**Erro passageiro do provedor** (`model at capacity`, `overloaded`, 5xx, stream
cortado) em qualquer sessao — implementacao, gate 3, juiz — re-executa a mesma
sessao com backoff (`RALPH_TRANSIENT_BACKOFF`, dobrando ate 600s), ate
`RALPH_MAX_TRANSIENT_RETRIES` vezes, sem consumir ciclo. Sessao de leitura passa
para o modelo de implementacao a partir da 2a re-execucao. So conta sessao que
falhou (exit code, `is_error`, codex sem mensagem final): a que terminou limpa e
so citou o erro nao re-executa.

`RALPH_VERIFY=auto` economiza: so roda quando o veredito do gate 2 nao basta.
`--no-verify` / `RALPH_VERIFY=off` desliga.

**O veredito e memoizado por assinatura de arvore.** Ciclo de correcao que nao
alterou nenhum arquivo nao paga outra sessao de verificacao: o gate 3 e funcao do
codigo, e os mesmos bytes tem que dar o mesmo veredito. Sem isso um verificador
barato muda de ideia entre ciclos sobre codigo identico.

**Recurso antes de travar.** A excecao ao memo e a reprovacao que a correcao nao
aceitou: ela leu o veredito, conferiu o codigo e nao mudou nada. Ai sao duas
leituras discordando, e o memo mantinha a do verificador barato — num run
real ele leu as linhas 1-260 de um arquivo de 397 e reprovou
os metodos que nao chegou a ler; a fase travou com o codigo certo. Agora, uma vez
por fase, o mesmo codigo vai a uma sessao verificadora nova com o **modelo e o
esforco de implementacao** (`phase-NN.verify-M.log` do ciclo da correcao).
Aprovou → a fase fecha. Reprovou → as duas leituras concordam e a fase trava,
com o veredito do recurso no relatorio. Recurso sem veredito mantem a reprovacao
original.

**Fase declarada `**Check-only phase**` nao abre sessao de cara.** E a fase de
fechamento que so afirma estado. O ralph roda os gates 2 e 3 contra HEAD
(`test-0.log`, `verify-0.log`): verde fecha a fase como **VERIFICADA sem
sessao**, sem commit; vermelho abre o ciclo 1 ja com o prompt de correcao e a
causa. O gate 3 mantem o poder de reprovar. Com `--no-verify` o marcador e
ignorado e a fase segue o fluxo normal.

**Fase ja commitada no branch segue o mesmo caminho.** Commit com a mensagem do
ralph (`feat(phase-N): <titulo>`, nao `wip(...)`) nos ultimos 500 do branch: o
ralph roda os gates contra HEAD antes de abrir sessao. E o caso de retomar
depois de commitar a mao o trabalho de uma fase que travou, ou de o plano mudar
e zerar o `.progress`. A mensagem escolhe o caminho; quem aprova sao os gates.

**Entrega em caminho ignorado pelo git.** Config local, dado privado: o git nao
ve. A assinatura da arvore (gate 1, memo do gate 3, trava de ciclo sem mudanca)
inclui o conteudo dos caminhos que as tasks julgadas citam entre crases e que o
`.gitignore` exclui, e o prompt do verificador os lista. Fica de fora task
`(manual)`, `.phases/`, `.harness/` e diretorio com mais de 500 arquivos
(`node_modules/` citado no `.gitignore`). Fase verde que so escreveu ali fecha
como `COMPLETA ..., so em caminhos que o .gitignore exclui`, sem commit. Caminho
nao citado continua invisivel: cache de teste e dependencia mudam a cada suite.

### Contestacao (`RALPH-CONTEST`)

O verificador le so a fase. Quando a fase erra — cita token, classe ou arquivo
que nao existe, contradiz uma BR/US, exige quebrar teste que ela mesma proibe
tocar — o ciclo de correcao obedecia o verificador e desfazia o que a sessao
tinha feito certo. Agora a sessao de implementacao (ou de correcao) pode
terminar a resposta com uma linha por task:

```
RALPH-CONTEST: TASK 4 — color-accent nao existe (styles/theme.css:26)
```

O ralph le a mensagem final da sessao (codex: `-o` em `cycle-M.last.txt`;
claude: o `result` do JSON) e entrega as contestacoes da fase, de todos os
ciclos, ao verificador do gate 3 e ao prompt de correcao seguinte. O
verificador abre o que a evidencia cita:

- procede → julga a task pelo objetivo, nao pela letra (DONE se o codigo faz o
  certo);
- nao procede → `TASK n: INCOMPLETE — contestacao recusada: ...`, e o ciclo de
  correcao recebe a recusa.

**Nada para o run esperando alguem** — o ralph e feito para rodar a noite sem
contato humano. Suite vermelha nunca e aceita: task que quebraria algo que a
fase proibe tocar fica por fazer e e contestada. Fase verde com contestacao sai
em *Contestacoes aceitas pelo verificador* no relatorio final, para revisar
antes do PR. O memo do gate 3 inclui as contestacoes: correcao que nao escreveu
nada mas trouxe evidencia nova e julgada de novo.

**Juiz com a suite vermelha.** O gate 3 so roda com o gate 2 verde, e a
contestacao "deixar a suite verde exige mexer no que a fase protege" deixa o
gate 2 vermelho por definicao. Sem julgamento, o ciclo de correcao respeitava a
trava, nao escrevia nada e a fase travava — em duas fases de um
run real, as duas com a contestacao certa. Agora, gate 2 vermelho com contestacao ainda
nao julgada abre um **juiz** (mesma engine, modelo e travas de leitura do
verificador; log `phase-NN.judge-M.log`, prompt `phase-NN.judge-M.txt`). Ele
recebe as contestacoes e o fim da saida da suite, e emite uma linha por task:

- `CONTEST TASK n: UPHELD — <arquivo>: <menor mudanca>` → o prompt de correcao
  ganha *Travas liberadas pelo juiz*: a sessao faz essa mudanca, mesmo no que a
  fase protegia, e nada alem. O gate 3 recebe a mesma lista. Sai em *Travas
  liberadas pelo juiz* no relatorio final.
- `CONTEST TASK n: REJECTED — <motivo>` → o prompt de correcao ganha
  *Contestacoes recusadas pelo juiz*: cumpra a task.

Cada contestacao vai ao juiz uma vez por fase. Nao ha juiz no ultimo ciclo (nao
sobra correcao para usar o veredito) nem com `--no-verify`. Correcao que nao
escreveu nada mas ganhou trava liberada nao conta como fase travada: o prompt
seguinte e outro. Tokens do juiz saem com `ralph_mode: judge`.

Fase que falha por outro motivo mostra no relatorio o fim da mensagem final da
sessao — quase sempre ela ja diz por que travou.

**Fase declarada `**Operational phase**` nao e reprovada pelo gate 3.** Ele roda e
reporta, mas perde o poder de reprovar. Marcador de planos antigos, anterior ao
`(manual)`: continua valendo, mas desliga o gate 3 inclusive para as tasks de
estado da fase. Em plano novo, marque so os procedimentos com `(manual)`.

## Comando de teste (gate 2)

Primeira regra que resolver vence:

1. `--test-cmd "<cmd>"`
2. `RALPH_TEST_CMD`
3. o **perfil de stack** do diretorio de onde o ralph roda
   (`profiles/<nome>/profile.sh`; nao sobe diretorios). O comando de cada
   perfil esta em *Perfis de stack*, abaixo.
4. deteccao por manifest:

   | Detectado | Comando |
   |---|---|
   | `composer.json` com `scripts.test` | `composer test` |
   | `package.json` com `scripts.test` | `npm test` |
   | `pytest.ini` / `pyproject [tool.pytest]` | `pytest`; `uv run pytest` com `uv.lock`; `poetry run pytest` com `poetry.lock` |
   | `go.mod` | `go test ./...` |
   | `Cargo.toml` | `cargo test` |

5. nada resolvido → aviso alto e gate 2 pulado (o gate 3 segura sozinho)

O perfil tambem valida o ambiente no preflight e acrescenta notas ao prompt de
implementacao, incluindo como rodar um teste focado. O prompt pede testes
focados durante o trabalho; o gate 2 roda a suite completa depois da sessao.
Uma suite completa na sessao continua possivel para investigar falhas ou cumprir
instrucoes explicitas do projeto ou da fase. O comando resolvido vai para as sessoes em
`RALPH_TEST_CMD`: o subagent `test-runner` roda exatamente o que o gate 2 roda.

Para ver o que o ralph vai resolver num projeto, sem rodar nada:

```bash
bash "$CLAUDE_PLUGIN_ROOT/scripts/mktux-profile.sh" test-cmd   # Codex: $PLUGIN_ROOT
```

## Perfis de stack

<!-- perfis -->
### Laravel

- **Detectado por:** `artisan` na raiz.
- **Comando (gate 2):** `vendor/bin/sail artisan test --compact` com Sail; senao
  `composer test` se houver `scripts.test`; senao `php artisan test`.
- **Preflight:** Sail parado → abort, porque a suite roda dentro do container.
- **Gate 2 sempre vermelho no primeiro run:** Sail parado, ou `.env.testing`
  ausente.

### Node.js

- **Detectado por:** `package.json` na raiz, sem marcador de perfil mais
  especifico.
- **Comando (gate 2):** `npm run check` quando o script existe; senao `npm test`.
- **Preflight:** `node`/`npm` ausente, major diferente de `.node-version` /
  `.nvmrc`, ou dependencias ainda nao instaladas → abort antes da primeira
  sessao; com lockfile, sugere `npm ci`.

### Python

- **Detectado por:** `pyproject.toml` na raiz.
- **Comando (gate 2):** `uv run pytest` com `uv.lock`; `poetry run pytest` com
  `poetry.lock`; senao `pytest`.
- **Preflight:** gerenciador ausente ou pytest fora do ambiente → abort antes da
  primeira sessao; quando pytest esta no extra `dev`, sugere
  `uv sync --extra dev`.
<!-- /perfis -->

## Variaveis de ambiente

| Variavel | Efeito |
|---|---|
| `RALPH_TEST_CMD` | comando do gate 2 (`--test-cmd` tem prioridade) |
| `RALPH_VERIFY` | `always` (default) / `auto` / `off` |
| `RALPH_VERIFY_MODEL` | modelo das sessoes auxiliares |
| `RALPH_VERIFY_EFFORT` | esforco dessas sessoes |
| `RALPH_MAX_CYCLES` | ciclos de correcao por fase (default: 3) |
| `RALPH_SESSION_TIMEOUT` | segundos que uma sessao de engine pode durar (default: 3600; `0` desliga). Passou, o ralph encerra a arvore da sessao e o gate 0 reprova com a causa |
| `RALPH_MAX_LIMIT_WAITS` | esperas consecutivas por limite, por fase (default: 20) |
| `RALPH_MAX_TRANSIENT_RETRIES` | re-execucoes de uma sessao que caiu por erro passageiro do provedor (default: 6). Verificador e juiz passam para o modelo de implementacao a partir da 2a |
| `RALPH_TRANSIENT_BACKOFF` | espera antes da 1a re-execucao, em segundos; dobra a cada uma, ate 600 (default: 30) |
| `RALPH_SMOKE` | `0` desliga o smoke test da engine |
| `RALPH_MEMORY` | pagina por fase (`ralph/<feature>/phase-NN.md`, pos-commit, sem LLM); `0` desliga. No ai-memory, sem o binario ou com o servidor fora do ar, desliga sozinha |
| `RALPH_MEMORY_CMD` | grava a pagina por fase com um comando seu no lugar do `ai-memory write-page`: roda com `bash -c` na raiz do projeto, caminho da pagina em `$1`, corpo na stdin. Exit != 0 vira aviso. Definido, o ralph nao chama o ai-memory |
| `RALPH_MEMORY_BIN` | binario do ai-memory (default `ai-memory` no PATH) |
| `RALPH_ISOLATE` | nomes tirados das sessoes do ralph, separados por espaco ou virgula (default `ai-memory`). Cada nome desliga os handlers de hook cujo comando o contem e o plugin `<nome>@<marketplace>`. A lista substitui o default |
| `RALPH_HOOK_ISOLATION` | `0` deixa os hooks e plugins de `RALPH_ISOLATE` rodarem nas sessoes do ralph. Default `1`: isola, porque um SessionStart que injeta contexto (o do ai-memory consome handoffs) contamina a sessao fria e o gate 3 |
| `RALPH_REREAD_GUARD` | `0` desliga o bloqueio de releitura das instrucoes que a engine ja carregou (ver abaixo). A contagem no relatorio continua |
| `RALPH_GATE2_REUSE` | `0` roda a suite em todo gate 2. Default `1`: codigo identico ao da ultima suite verde do run (mesmo conteudo da arvore, commitado ou nao) reaproveita o resultado |
| `RALPH_SNAPSHOT` | `0` roda direto da instalacao do plugin. Default `1`: o run inteiro roda de uma copia tirada no inicio, e um update do plugin no meio do run nao o quebra |
| `RALPH_VERBOSE` | `1` espelha a saida da engine na tela |
| `RALPH_DASHBOARD` | `1` liga o painel embutido |
| `RALPH_POC_TIMEOUT` | modo auditoria: timeout de cada PoC, em segundos (default: 180) |
| `RALPH_DEPS_TIMEOUT` | modo auditoria: timeout do `deps-audit.sh` (default: 600) |
| `RALPH_SANDBOX_UP_TIMEOUT` | modo auditoria: timeout do `up` do sandbox (default: 1800) |

No codex, toda sessao do ralph (smoke, implementacao, gate 3) roda com
`-c features.memories=false`: a memoria nativa traria o historico de sessoes
anteriores para dentro da sessao fria.

**Instrucoes ja carregadas.** O codex poe o `AGENTS.md` da raiz no contexto de
toda sessao; o claude, o `CLAUDE.md` e o que ele importa com `@caminho`. O
preflight lista esses arquivos e os que estao copiados inteiros dentro deles
(diretrizes que uma ferramenta do framework espelha no `AGENTS.md`). O prompt
diz que ja estao no contexto, e o hook `reread-guard` bloqueia `cat`, `sed`,
`head` ou `Read` neles: reler repete o mesmo texto em todo turno seguinte. Busca
pontual (`rg -n`) passa. O relatorio final soma as releituras bloqueadas e as
que passaram (codex: lidas do transcript). Se o `AGENTS.md` passa do
`project_doc_max_bytes` do codex (default 32 KiB), o codex cortaria o fim do
arquivo: as sessoes do ralph recebem o limite com folga.

**Copia do plugin.** Os hooks que a engine roda dentro das sessoes continuam
vindo da instalacao dela, nao da copia. Depois de atualizar o plugin no codex,
abra o `codex` no terminal e aprove os hooks antes do proximo run.

## Modo auditoria (`--audit`)

Etapa 3 da auditoria de seguranca (`/mktux:security`). Pre-requisitos: o
`SURFACE.md` e o `ACCESS.md` do `/mktux:security-recon` e o sandbox aprovado no
CP2 do `/mktux:security-sandbox`. Engine default: `claude`. No codex, o
classificador de ciberseguranca da OpenAI recusa a sessao que escreve PoC (as
fases `[A]`/`[F]`) sem o acesso autorizado de seguranca da OpenAI; a fase
recusada falha na hora, sem ciclo de correcao, e o relatorio lista quais rodar
com a outra engine. Cada fase do `SURFACE.md` e um item de auditoria:

1. **Analise**, sessao fria que le o codigo e escreve so em
   `.spec/security/audit/`: `findings/phase-NN.md` (um `CHECK <ID>:
   CLEAN|NA|FINDING` por item) e, para cada FINDING, o PoC `poc/<ID>.sh`. Nao
   tem shell: no claude so Read/Glob/Grep/Write/Edit; no codex roda em
   `--sandbox workspace-write` (sem rede nem Docker). Nao executa o PoC.
2. **PoCs**, rodados pelo ralph no sandbox aprovado: `reset` antes de cada um e
   no fim, com as variaveis do `personas.env` no ambiente. Exit 0 =
   reproduziu, exit 3 = nao reproduziu; qualquer outro exit, timeout ou exit 3
   com erro de shell (o script morreu antes do ataque) e PoC quebrado e volta
   para a analise com a saida.
3. **Verificador** independente, read-only (claude: `sonnet`; codex:
   `gpt-6.2-sol` com esforco `medium`; `RALPH_VERIFY_MODEL`/`RALPH_VERIFY_EFFORT`
   trocam), julga check a check: `REJECTED` num CLEAN/NA reprova a fase (volta
   para a analise com o motivo); num FINDING vira o veredito `REJECTED`.

Vereditos finais em `results/phase-NN.tsv`: `CLEAN`, `NA`, `CONFIRMED` (PoC
reproduziu), `SUSPECT` (achado sem prova), `REJECTED` (verificador discorda).
Achado nao e falha: o run sai 0 quando todas as fases fecham. O ralph **nunca
commita** neste modo.

Garantias que abortam o run inteiro (mesmo com `--keep-going`):

- a analise escreveu fora de `.spec/security/audit/` (codigo do projeto ou o
  proprio `ACCESS.md`): nada e revertido, o relatorio lista o que mudou;
- o `reset` do sandbox falhou;
- no preflight: arvore suja, aprovacao do sandbox que nao confere com os
  arquivos de `sandbox/`, sandbox fora do ar que o `up` nao trouxe de volta, ou
  `deps-audit.sh` que mexeu no projeto.

Copia de lockfile no contexto de build do sandbox que diverge do repo so gera
aviso (os PoCs rodam contra as dependencias antigas): re-rode o
`/mktux:security-sandbox` para atualizar.

**Re-auditoria incremental.** Toda fase auditada fica no store
(`audit/store/<ckey>/`) com os arquivos de que a analise dependeu: os citados
na fase, os `where:` do findings e os que a sessao leu (claude: Read no
transcript; codex: arquivos nomeados nos comandos). Rodar de novo reaproveita,
sem sessao, a fase cujos arquivos nao mudaram, com a mesma linha no
`ACCESS.md`. Run interrompido retoma assim; `--from`/`--to` auditam em
pedacos; `--full` reanalisa tudo.

O sandbox continua de pe no fim: `bash .spec/security/sandbox/sandbox.sh down`.

**Depois da auditoria.** O `/mktux:security-triage` agrupa os achados por causa
raiz, registra a decisao do dev sobre cada um e gera o
`.spec/security/FIXES.md`: uma fase por causa raiz, teste de regressao derivado
do PoC primeiro. Ele roda como qualquer plano (`ralph .spec/security/FIXES.md`,
modo implementacao, um commit por fase), mas no `claude` por default e com o
verificador da auditoria: o ralph reconhece o carimbo da triagem na linha 2; o `**Read first:**` de cada fase cita
a secao da causa raiz no `REPORT.md`, que o ralph recorta para o prompt. Rodar
o `FIXES.md` reescreve `.phases/`, mas nao o store: o `ralph --audit` seguinte
reanalisa so as fases cujo codigo as correcoes mudaram.

## Onde o run deixa rastro

```
.phases/
├── phase-NN.md          uma fase por arquivo, gerada pelo split
├── manifest.txt         stamp do input
├── .progress            fases ja concluidas
├── state/run.tsv        snapshot do run, lido pelo ralph-watch
└── logs/
    ├── run.log                 log linear (--dashboard), um bloco por invocacao
    ├── phase-NN.cycle-M.log    sessao de implementacao
    ├── phase-NN.cycle-M.last.txt   mensagem final da sessao (codex)
    ├── phase-NN.test-M.log     saida do gate 2
    ├── phase-NN.verify-M.log   sessao do gate 3
    ├── phase-NN.verify-M.last.txt  veredito final do gate 3
    ├── phase-NN.*.transient-K.log  tentativa K que caiu por erro do provedor
    ├── phase-NN.verify-M.no-verdict.log  verificador que terminou sem veredito
    ├── phase-NN.memory.log     saida da gravacao da pagina (ai-memory ou RALPH_MEMORY_CMD)
    └── archive/<inicio do run>/    logs de um run anterior da fase, movidos
                                    quando ela reabre (ficam os 10 ultimos)
```

O que esta em `logs/` e do run mais recente de cada fase. Diagnostico de um run
antigo: `logs/archive/`.

Cada invocacao tem um UUID em `.harness/runs/<run-id>.json`, com hash do plano,
versao/revisao do harness, modelos configurados, tentativas e resumo de tokens.
O hook preserva `.harness/tokens.jsonl` e acrescenta run, fase, ciclo, modo,
modelo observado e pai. O resumo usa o ultimo acumulado Codex por sessao e o
ultimo Claude por sessao/modelo; cache do Codex ja integra `input`, enquanto
cache do Claude fica separado. `partial` indica consumo ausente ou interrupcao
sem transcript recuperavel; nao equivale a zero.

`.phases/` e `.harness/` (telemetria dos hooks) sao registrados em
`.git/info/exclude` automaticamente — o ralph nao mexe no `.gitignore` do
projeto. `.harness/` ja versionado aborta o preflight: a telemetria muda a cada
tool call, entraria no commit de toda fase e o gate 1 veria escrita em toda
sessao.

## Diagnostico

| Sintoma | Causa provavel |
|---|---|
| smoke do codex com `model is not supported when using Codex with a ChatGPT account` | o `--model` nao e um ID que esta versao do codex recebe: nome de exibicao (`GPT-6.2-Sol` no lugar de `gpt-6.2-sol`) ou modelo mais novo que o codex instalado. A `Dica:` logo abaixo, tirada do `models_cache.json` do codex, diz qual dos dois e o ID certo |
| `Contrato de formato violado` no preflight | heading `## Phase` fora de `## Phase N: <titulo>`. Uma fase com heading torto **some silenciosamente** do run |
| gate 3 reprova por `cobertura incompleta` ou indice fora da faixa | o verificador ignorou a lista numerada do prompt. Leia o veredito (`verify-M.last.txt`); se repetir, troque `RALPH_VERIFY_MODEL` |
| `Gate 3 — veredito emitido sem nenhuma leitura de arquivo` | o verificador respondeu sem abrir arquivo; o ralph tenta de novo com o modelo de implementacao. Em toda fase: suba `RALPH_VERIFY_EFFORT` ou troque `RALPH_VERIFY_MODEL` |
| fase com trabalho so em caminho ignorado sai `JA IMPLEMENTADA` | as tasks nao citam o caminho entre crases. Cite no plano |
| o verificador julga sub-item como task propria | sub-bullet de detalhe escrito como `- [ ]`: o ralph conta todo checkbox como task. Troque por `-` simples |
| preflight aborta com `.harness/ esta versionado` | a telemetria foi commitada. `git rm -r --cached .harness` e commit |
| task sempre `NOT-CODE` | escrita como comando (`rode`, `confirme com git diff`). Reescreva como estado do codigo, ou marque `(manual)` se ela for mesmo procedimento |
| fase de fechamento reprova sem nada de errado no codigo | task procedural sem `(manual)`: o verificador tenta julgar o que nao tem como ler. Marque os procedimentos com `(manual)` |
| `gate 0 vermelho` e o relatorio manda revisar as tasks | leia o FIM do `phase-NN.cycle-M.log` antes de mexer no plano: engine que morre por cota, rede ou crash cai no mesmo lugar. Task correta nao e a causa mais provavel |
| `Erro passageiro do provedor` e o run segue | normal: a sessao caiu por capacidade, sobrecarga ou 5xx e foi re-executada sem consumir ciclo. Tentativas em `*.transient-K.log` |
| `Erro do provedor persistiu apos N re-execucoes` | o provedor ficou fora do ar alem do backoff. Nada a corrigir no plano; re-rode o ralph quando voltar (com o trabalho commitado como `feat(phase-N): <titulo>`, a fase e revalidada sem sessao) |
| `gate 3 — verificador sem veredito` | o codigo nao foi julgado: verificador caiu ou respondeu fora do formato duas vezes. Leia `verify-M.log` e `verify-M.no-verdict.log`; as tasks nao sao a causa |
| `Gate 3 — recurso aprovou` | o verificador barato reprovou, a correcao nao mudou nada e o modelo de implementacao aprovou o mesmo codigo. Normal. Se acontecer em toda fase, o verificador barato nao esta lendo o codigo: suba `RALPH_VERIFY_EFFORT` ou troque `RALPH_VERIFY_MODEL` |
| fase travada depois de `recurso tambem reprovou` | o verificador barato e o modelo de implementacao leram o mesmo codigo e reprovaram: agora a causa provavel e a task |
| gate 0 vermelho com `recusou a sessao (politica de conteudo)` | o provedor da engine recusou a sessao pela politica de conteudo (num run real, um classificador de ciberseguranca recusou toda sessao de uma fase). A fase nao ganha ciclo de correcao, em nenhum modo: rode-a com a outra engine, `--engine <outra> --from N --to N` |
| `gate 1 — sessao sem nenhuma acao` | o modelo respondeu sem chamar nenhuma ferramenta, em segundos: nao leu nem escreveu nada. A causa e o modelo, nao o plano — nao reescreva as tasks. Rode a fase com outro modelo (`--model <id> --from N --to N`; a mensagem lista os da conta no codex) ou com a outra engine |
| gate 0 vermelho com `passou de RALPH_SESSION_TIMEOUT` | um comando da sessao esperou input que nunca veio (prompt de confirmacao, modo watch, servidor em primeiro plano). O prompt ja pede stdin fechado; ache e corrija o teste ou comando que pergunta — o fim do `cycle-M.log` mostra o ultimo comando |
| fase reprova em todo ciclo ate esgotar | task com escape condicional (*"faca X, mas se ficar estranho, deixe"*). O verificador escolhe INCOMPLETE na duvida |
| gate 2 sempre vermelho no primeiro run | ambiente do perfil incompleto. A causa de cada perfil esta em *Perfis de stack* |
| o run reinicia da fase 1 depois de voce editar o plano | editar o `project-phases.md` invalida o stamp e zera `.progress`. Fase ja commitada como `feat(phase-N): <titulo>` e revalidada contra HEAD sem sessao; `--from N` pula de vez as anteriores |
| preflight aborta com `Hooks a isolar (...) em ... sem jq` | hooks listados em `RALPH_ISOLATE` estao na config de usuario e o isolamento precisa do `jq`. Instale o `jq`; `RALPH_HOOK_ISOLATION=0` so se aceitar que as sessoes recebam o contexto deles (no ai-memory, consomem handoffs) |
| `N hook(s) falharam nesta sessao` (ou no smoke test) | o codex nao executou os hooks do plugin: a sessao roda sem a trava de releitura, sem os hooks do perfil e sem registro de tokens. Quase sempre o plugin foi atualizado ou instalado ha pouco: o codex invalida a confianca nos hooks a cada versao do plugin, mesmo sem mudanca neles, e o `codex exec` nao roda hook sem confianca. Por isso, depois de todo update: abra o `codex` no terminal, revise e aprove os hooks, e rode de novo |
| `releitura(s) de instrucoes ... passaram` | a sessao leu um arquivo que a engine ja tinha carregado e o `reread-guard` nao barrou: hook falhando (linha acima) ou leitura por um comando que ele nao reconhece. O bloco `exec` esta no `cycle-M.log` |
| `Falha ao gravar a memoria da fase` | leia `.phases/logs/phase-NN.memory.log`. No ai-memory, servidor caiu no meio do run: `ai-memory status`; no Linux, `systemctl --user restart ai-memory.service`; no macOS, `launchctl kickstart -k gui/$(id -u)/com.github.akitaonrails.ai-memory`. Com `RALPH_MEMORY_CMD`, o log tem a saida do seu comando. A fase continua valida |

Quando uma fase falhar, leia nesta ordem:
`.phases/logs/phase-NN.verify-M.log` (o que o verificador reprovou; o veredito
limpo esta em `phase-NN.verify-M.last.txt`) →
`.phases/logs/phase-NN.test-M.log` (o que a suite reprovou) →
`.phases/logs/phase-NN.cycle-M.log` (o que a sessao tentou fazer).

Depois de fechar uma fase, revise com a skill `review-phases`.

## Escrever o plano

A mecanica que o plano precisa respeitar esta na skill `plan-project-phases`.
Carregue ela antes de escrever ou corrigir um `project-phases.md`.
