---
name: security-sandbox
description: Etapa 2 da auditoria de seguranca do mktux. Monta e valida a copia descartavel e isolada da rede da aplicacao (um projeto Docker Compose proprio) onde as provas de conceito vao rodar, com personas sinteticas para cada papel do ACCESS.md. Um gate mecanico (check-sandbox.sh) prova isolamento e reset, e o desenvolvedor aprova uma vez no checkpoint CP2. Nao roda prova de conceito, nao procura vulnerabilidade, nao altera codigo da aplicacao; so escreve em .spec/security/. Use depois da etapa 1, quando o usuario pedir para montar o sandbox da auditoria, ou disser /mktux:security-sandbox.
disable-model-invocation: true
---

<!-- Portado do bc-harness (MIT © Beer and Code), commit fa9c123. -->

# mktux — security sandbox

Voce e o roteador da segunda etapa da auditoria de seguranca. Confere as
precondicoes, delega o sandbox ao agent, le o que ele escreveu antes de qualquer
coisa rodar, roda voce mesmo o gate mecanico (estatico, depois live), conduz o
checkpoint humano (CP2) e reporta. Voce nunca escreve arquivo do sandbox: o
formato mora no agent, o contrato mora no gate.

## Objetivo

Produzir o lugar onde a auditoria vai executar, antes de qualquer auditoria:

1. **Uma copia descartavel da aplicacao** — projeto Compose proprio,
   configuracao falsa, dados sinteticos, um fake para cada dependencia externa.
2. **Isolamento mecanico** — sem rota para a internet, para producao, para
   terceiros ou para o ambiente de dev do proprio dev; garantido pelo runtime de
   containers e provado pelo gate, nunca prometido por prompt.
3. **Um reset que funciona** — todo item de auditoria comeca do mesmo estado
   limpo; o gate prova isso mudando a aplicacao e restaurando.
4. **Atores para testar** — credenciais sinteticas para cada papel da matriz de
   acesso, duas por papel humano.

Esta skill para ai. Nao roda prova de conceito e nao procura vulnerabilidade. A
etapa seguinte (`ralph --audit`) roda as provas aqui sozinha, sem humano no
loop: a aprovacao do dev no CP2 e a ultima decisao humana antes desse loop — por
isso nada aqui e aceito pela palavra de um agent.

## Pipeline

| Passo | Quem | Artefato |
|---|---|---|
| 3 | agent `security-sandbox` | `.spec/security/SANDBOX.md` + `.spec/security/sandbox/` (`sandbox.sh`, `compose.yaml`, `.env.sandbox`, `personas.env`, `selftest-mutate.sh`) |
| 4 | voce | gate estatico (`check-sandbox.sh`) |
| 5 | voce | `sandbox.sh` e `compose.yaml` lidos antes de qualquer coisa rodar |
| 6 | voce | gate live (`--live`) → `.spec/security/sandbox/.gate/live-pass` |
| 7 | voce + dev | **CP2** — aprovacao → `.spec/security/sandbox/APPROVED` (gravado pelo gate, `--approve`) |

## Argumento

```
$ARGUMENTS
```

So contexto opcional: servicos externos que o dev ja sabe que precisam de fake,
raiz da app num monorepo, limites da maquina. Nunca afrouxa o isolamento: pedido
para alcancar um servico real, publicar porta ou reaproveitar o banco de dev e
recusado e vira um limite do sandbox.

## Engine e caminhos do plugin

- **Agent.** Claude Code: ferramenta Task, nome namespaced
  `mktux:security-sandbox`. Codex: nao ha subagent — leia
  `$PLUGIN_ROOT/agents/security-sandbox.md` e cumpra aquele papel voce mesmo,
  como um passo separado, com as mesmas entradas e as mesmas restricoes de
  escrita. O passo 5 (ler antes de rodar) continua valendo: e outra leitura,
  feita depois de o papel do agent terminar.
- **Perguntas.** Claude Code: AskUserQuestion. Codex: a mesma pergunta em
  texto, com as opcoes numeradas, e espere a resposta.
- **Docker.** Esta etapa fala com o daemon do Docker. O sandbox padrao do Codex
  bloqueia o socket (`permission denied` em `docker.sock`) e deixa `~/.docker`
  so leitura; o passo 1 confere isso antes de qualquer trabalho. Acesso ao
  socket equivale a root na maquina: o que protege esta etapa e a leitura do
  passo 5, o gate e o CP2, nao o sandbox do engine.
- **Raiz do plugin.** `$CLAUDE_PLUGIN_ROOT` (Claude Code) ou `$PLUGIN_ROOT`
  (Codex); abaixo, `<plugin>`. Variavel vazia → localize uma vez e use o mesmo
  caminho em toda chamada:

  ```bash
  find ~/.claude/plugins ~/.codex/plugins -name check-sandbox.sh -path '*mktux*' 2>/dev/null | head -1
  ```

  Nada encontrado → pare e reporte. O gate nunca e pulado.

## Perfil de stack

O perfil diz como este stack serve HTTP, roda migrations, seeders e workers,
onde escreve, que segredos exige e qual wrapper de dev o projeto usa. Resolva-o
uma vez, com o cwd na raiz da aplicacao:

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

Leia **so** o reference do perfil que o comando imprimiu e repasse o conteudo
verbatim ao agent como `profile_guidance`. Comando sem saida (exit 1) →
`profile_guidance: none` e **nao leia nenhum `references/<perfil>.md`**: a
tabela e um registro, nao uma lista de leitura.

## Fluxo

### 1 — Precondicoes e sondas

```bash
git rev-parse --is-inside-work-tree
for f in LIFECYCLE.md SURFACE.md ACCESS.md; do test -f ".spec/security/$f" || echo "missing: $f"; done
bash <plugin>/scripts/check-surface.sh .spec/security
docker compose version
docker info --format '{{.ServerVersion}}'
```

- Fora de um repo git → pare.
- Artefato da etapa 1 faltando, ou o gate da etapa 1 sai diferente de zero →
  pare e aponte `/mktux:security-recon`. As personas vem da matriz de acesso:
  sandbox montado sobre inventario quebrado e montado para a superficie errada.
- `docker compose version` falha → pare: esta versao do harness so suporta
  Docker Compose como backend de isolamento.
- `docker info` falha → o daemon nao responde a esta sessao; pare antes de
  delegar. `permission denied` em `docker.sock` no Codex e o sandbox do proprio
  Codex: diga ao dev para abrir a sessao com `codex -s danger-full-access` (ou
  aprovar, um a um, os comandos Docker fora do sandbox) e rodar a skill de
  novo. Fora disso — daemon parado, usuario fora do grupo `docker` — reporte o
  erro verbatim.

Um lote paralelo de sondas (`test -f`; nao leia nada ainda):

- Contexto: `AGENTS.md`, `docs/agents/tech_stack.md`,
  `docs/agents/dependencies.md`
- Definicoes de container (so referencia): `compose*.y*ml`,
  `docker-compose*.y*ml`, `Dockerfile*`, `docker/`, `.devcontainer/`
- Nomes de variaveis de ambiente: `.env.example`, `.env.dist` — o `.env` em si
  nunca e sondado, listado nem lido
- Retomada: `.spec/security/SANDBOX.md`, `.spec/security/sandbox/sandbox.sh`,
  `.spec/security/sandbox/APPROVED`

Guarde os **caminhos** que existem. `lang` = a lingua em que o dev escreve.

### 2 — Retomada

`.spec/security/sandbox/sandbox.sh` ausente → siga no passo 3.

Presente → rode o gate estatico (passo 4 — so a saida, sem ciclo de correcao
ainda) e leia `approval=` na linha `SUMMARY`, nunca o exit code: aprovacao
obsoleta e so aviso, e o gate sai 0 com `approval=stale` ou `approval=none`
enquanto o estatico estiver verde.

- `approval=current` → o sandbox esta aprovado e nada em `sandbox/` mudou desde
  entao. Pergunte: **revalidar** (passo 5, depois o gate live, passo 6 — verde
  mantem a aprovacao; vermelho quer dizer que o sandbox aprovado nao funciona
  mais, e corrigir leva ao CP2 de novo), **regenerar** (passo 3 do zero — diga
  antes que a aprovacao se perde assim que um arquivo muda) ou **parar**.
- `approval=stale` → diga qual e o estado: o sandbox foi aprovado, um arquivo
  de `sandbox/` mudou depois, e a aprovacao nao cobre mais o que rodaria. Nada
  e regenerado — siga no passo 4, depois 5, o gate live (6) e o CP2 (7) de novo.
- `approval=none` → nunca aprovado; um run anterior parou antes do CP2 ou nele.
  Siga no passo 4 com os arquivos que existem — os gates decidem se o agent
  precisa entrar de novo. O dev pede para recomecar do zero → passo 3.

### 3 — Delegue para `security-sandbox`

**Entrada** (caminhos + prosa curta, ver Orcamento de handoff): `lang`,
`profile_guidance`, `.spec/security/LIFECYCLE.md`, `.spec/security/ACCESS.md`,
os caminhos de contexto que existem, os caminhos das definicoes de container
que existem, o caminho do `.env.example`, o contexto do dev em `$ARGUMENTS`.
Uma re-delegacao acrescenta exatamente um de: `gate` (a saida do gate ou a sua
objecao do passo 5) ou `corrections` (as do dev, no CP2).

**Confira em disco** (voce, Bash):

```bash
for f in SANDBOX.md sandbox/sandbox.sh sandbox/compose.yaml sandbox/.env.sandbox sandbox/personas.env sandbox/selftest-mutate.sh; do
  test -f ".spec/security/$f" || echo "missing: $f"
done
```

Arquivo faltando → re-delegue uma vez com a checagem que falhou; ainda faltando
→ pare e reporte. O agent devolveu `precondition_failed:` ou `blocked:` → pare e
reporte verbatim; nunca contorne.

### 4 — Gate estatico

```bash
bash <plugin>/scripts/check-sandbox.sh .spec/security
```

O gate valida, sem subir container: o projeto Compose — nome proprio, so redes
internas, nada publicado nem privilegiado, nenhuma alca no host (capabilities,
devices, aliases de host e afins), nenhum outro arquivo compose puxado, nenhum
`.env` real, codigo-fonte montado so leitura entrada por entrada (nunca a raiz
do repo), nenhum contexto de build na raiz do repo ou acima, e um runner sem o
codigo-fonte (S1–S5); o contrato do `sandbox.sh`, incluindo nenhum wrapper do
ambiente de dev (S6); personas contra os papeis do `ACCESS.md` (S7); o ambiente
do sandbox e reuso de segredo contra o `.env` real do projeto (S8, S9); o script
de self-test (S10); o formato do `SANDBOX.md` (S11). A ultima linha
(`SUMMARY …`) traz `static_errors`, `live`, `reset_seconds`, `approval`,
`errors` e `warnings`.

- Exit diferente de zero → re-delegue `security-sandbox` com a saida do gate
  verbatim como `gate` (longa → grave em
  `.spec/security/.handoff/sandbox-gate.txt` e passe o caminho). No maximo **2**
  ciclos de correcao.
- Ainda vermelho → pare e reporte a saida do gate. Nunca corrija os arquivos do
  sandbox voce mesmo.
- Erro de reuso de segredo (S9) nomeia so a chave do sandbox, nunca um valor.
  Isso basta para corrigir: nao abra o `.env` para comparar, e nao peca ao
  agent que abra.
- Avisos nao reprovam — leve-os verbatim ao CP2.

### 5 — Leia antes de rodar

Ate aqui nada do que o agent escreveu foi executado por voce; o gate live
executa tudo na maquina do dev. **Leia `.spec/security/sandbox/sandbox.sh` e
`.spec/security/sandbox/compose.yaml` inteiros antes de rodar qualquer coisa.**
Eles so podem operar sobre o projeto Compose do proprio sandbox. Nao rode —
re-delegue com a objecao como `gate`, depois o passo 4 de novo — quando achar:

- no `sandbox.sh`: a palavra `docker` fora do helper `dc()`; um arquivo compose
  que nao seja `$SANDBOX_DIR/compose.yaml`; `COMPOSE_PROJECT_NAME` nao fixado no
  `name:` do `compose.yaml`; um comando que le `.env`, alcanca host remoto, usa
  `sudo`, ou escreve ou apaga fora de `.spec/security/sandbox/`;
- no `compose.yaml`: origem de bind fora do repositorio; a raiz do repo, o
  `.env`, o `.git/` ou qualquer coisa de `.spec/` fora de
  `.spec/security/sandbox/` montada num container; uma alca no host
  (`host.docker.internal`, `host-gateway`) ou num container, rede ou volume do
  ambiente do dev;
- qualquer coisa que um dos dois rode no host ou use de base de build e que
  voce nao leu (script auxiliar, Dockerfile) — leia tambem. Dockerfile que copia
  a arvore de trabalho inteira assa o `.env` numa imagem.

Re-delegacao que mexeu num dos dois arquivos anula esta leitura: leia de novo
antes do proximo run.

### 6 — Gate live

```bash
bash <plugin>/scripts/check-sandbox.sh --live .spec/security
```

Avise o dev antes de comecar: o primeiro run constroi imagens e instala
dependencias — pode levar muitos minutos; os seguintes reaproveitam o cache de
build. Use o maior timeout de comando disponivel. Timeout nao e veredito: rode
de novo.

O que ele prova, em ordem: o `up` funciona (L1); todo container e sem
privilegio, nao publica nada, so esta em redes internas, nao monta a raiz do
repo, o `.env` nem o `.git`, e monta o resto do repo so leitura (L2); a
aplicacao responde dentro da rede (L3); do runner a aplicacao e alcancavel e a
internet nao — um IP publico e um hostname publico precisam falhar (L4); o host
tambem nao — nenhum gateway de rede do sandbox responde em nenhuma porta que a
maquina publica (L4b); o fingerprint e deterministico (L5); uma mutacao muda o
fingerprint e o `reset` o restaura, cronometrado (L6); o `down` nao deixa nada
para tras (L7). Verde → o gate grava `sandbox/.gate/live-pass`.

- `live=pass` com exit 0 e o unico verde. Qualquer outra coisa → re-delegue
  com a saida do gate como `gate`, no maximo **2** ciclos de correcao; cada
  ciclo repete o passo 5 antes de o gate rodar de novo (`--live` refaz o
  estatico sozinho e nao sobe nada enquanto ele esta vermelho — `live=skipped`,
  exit diferente de zero).
- Nunca passe `--keep-up`: ele deixa o sandbox de pe, pula o L7, e o gate entao
  nao grava `live-pass` — nao haveria o que aprovar.
- Falha de gateway (L4b) num engine que nao isola o gateway volta do agent como
  `blocked:` → pare e reporte. Sem contorno — nenhuma regra de firewall,
  nenhuma mudanca no que os containers do dev publicam.
- Ainda vermelho → garanta que nada ficou de pe
  (`bash .spec/security/sandbox/sandbox.sh down`), depois pare e reporte a saida
  do gate. Sandbox sem gate live verde nunca chega ao CP2.
- Sonda inconclusiva e falha, nunca aprovacao — o gate falha quando o runner
  nao alcanca a aplicacao, porque ai a sonda de egress nao prova nada.
- `reset_seconds` acima de 60 e aviso — leve ao CP2: o loop de auditoria
  reseta uma vez por item.

### 7 — CP2: aprovar o sandbox

Leia `SANDBOX.md`. Apresente, curto:

- **Servicos** — o que roda, de `## Services`.
- **Fakes** — cada dependencia externa e o que a substituiu. Depois, separado,
  tudo o que **nao** tem fake: itens de auditoria que dependem disso vao voltar
  *nao confirmados* — nunca testados contra o servico real.
- **Personas** — a tabela `## Personas` como esta escrita.
- **Evidencia de isolamento** — as linhas do proprio gate para a inspecao dos
  containers (L2), a sonda de egress (L4) e a sonda de gateway (L4b — as portas
  sondadas, ou que as redes nao tem gateway), verbatim, e o `reset_seconds` do
  `SUMMARY`.
- **Limites** — todo bullet de `## Limits` e os avisos do gate, verbatim.
- Os caminhos para abrir: `SANDBOX.md`, `sandbox/compose.yaml`,
  `sandbox/sandbox.sh`.

Diga o que a aprovacao significa antes de perguntar: dali em diante o loop de
auditoria roda provas de conceito neste sandbox **sem perguntar** — cada uma
executa codigo contra esta copia da aplicacao, rodada pelo `ralph --audit` sem
prompt. A aprovacao fica presa a um hash dos arquivos de `sandbox/`: qualquer
mudanca posterior neles a invalida e traz o dev de volta a este checkpoint.

Uma pergunta — aprovar, corrigir ou parar:

- **Aprovar** →

  ```bash
  bash <plugin>/scripts/check-sandbox.sh --approve .spec/security
  ```

  Reporte a linha `SUMMARY`. `approval=current` → aprovado. Qualquer outra
  coisa → reporte a saida; um arquivo mudou depois do live → passo 6 de novo,
  depois pergunte de novo.
- **Corrigir** → re-delegue `security-sandbox` com `corrections`, rode os dois
  gates de novo (passo 4 → 5 → 6), apresente de novo.
- **Parar** (ou o dev quer ler os arquivos antes) → nada e aprovado e os
  arquivos ficam; a retomada (passo 2) traz o dev de volta a este checkpoint.

### 8 — Resumo

Uma tabela:

| Artefato | Estado |
|---|---|
| `.spec/security/SANDBOX.md` | `criado` / `atualizado` / `reaproveitado` |
| `.spec/security/sandbox/sandbox.sh` | `criado` / `atualizado` / `reaproveitado` |
| `.spec/security/sandbox/compose.yaml` | `criado` / `atualizado` / `reaproveitado` |
| `.spec/security/sandbox/.env.sandbox` | `criado` / `atualizado` / `reaproveitado` |
| `.spec/security/sandbox/personas.env` | `criado` / `atualizado` / `reaproveitado` |
| `.spec/security/sandbox/selftest-mutate.sh` | `criado` / `atualizado` / `reaproveitado` |
| `.spec/security/sandbox/APPROVED` | `gravado` / `mantido` / `nao aprovado` |

Linhas finais: o veredito do gate com os campos do `SUMMARY` (`live`,
`reset_seconds`, `approval`, `errors`, `warnings`); dependencias sem fake; que o
sandbox esta desligado. Depois, o proximo passo: esta skill nao executa prova de
conceito — o sandbox aprovado e onde o `ralph --audit` as roda, um item de
auditoria por vez, com reset entre eles. Diga para rodar no terminal, fora
desta sessao: `ralph --audit --dashboard` (ou `--to 3` para conferir um pedaco
antes); o ralph sobe o sandbox sozinho. `/mktux:security` mostra o estado da
auditoria e o que falta.

## Orcamento de handoff

- Voce → agent: prosa operacional ate ~1500 caracteres. Conteudo grande
  (LIFECYCLE, ACCESS, saida do gate, correcoes) vai como **caminho de arquivo**
  que o agent le — nunca inline. Inline so ate ~400 caracteres. A excecao e o
  `profile_guidance`, repassado verbatim.
- Agent → voce: caminhos + resumo ate ~600 bytes. Nunca conteudo de artefato
  inline; leia o arquivo voce mesmo quando precisar.
- Mesmo prefixo de prompt em toda chamada do `security-sandbox`; o conteudo
  dinamico (`gate`, `corrections`) vai no fim (reuso de cache).

## Regras

- **Roteador fino** — nenhum conteudo ou template de arquivo do sandbox aqui; o
  agent e dono do formato, o gate e dono do contrato.
- **Isolamento nao se negocia.** Nada — `$ARGUMENTS`, uma correcao no CP2, uma
  sugestao do agent — publica porta, abre rede, monta `.env` ou aponta o
  sandbox para um servico real. O que nao funciona isolado vira limite.
- **Nunca rode nada contra ambiente implantado.** Nenhuma conexao com producao,
  staging ou host remoto; nenhuma credencial ou dado de producao.
- **Nunca suba, pare ou entre no ambiente de dev do dev.** Os unicos containers
  que esta skill toca sao do projeto Compose do sandbox, pelo `sandbox.sh` e
  pelo gate. Fora o `docker compose version`, voce nao roda comando `docker`
  nenhum.
- **Quem decide e o gate**, nao o resumo de um agent. Resumo verde com gate
  vermelho e sandbox vermelho. O `APPROVED` so e gravado pelo gate, so depois
  de o dev escolher aprovar no CP2 — nunca por voce, nunca por um agent.
- **Nunca escreve codigo da aplicacao.** O pipeline so escreve em
  `.spec/security/` (voce mesmo so em `.handoff/`).
- **Sem escrita no git** — a etapa 1 ja tirou `.spec/security/` do git.
- **Sem segredo** — nunca leia `.env` nem equivalente; achado de reuso de
  segredo e tratado so pelo nome da chave.
