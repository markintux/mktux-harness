---
name: security-recon
description: Etapa 1 da auditoria de seguranca do mktux. Mapeia o ciclo de vida da requisicao e inventaria todo ponto de entrada da aplicacao em .spec/security/SURFACE.md (executavel pelo ralph, um item de auditoria por fase) e a matriz papel x entrada em .spec/security/ACCESS.md, validados pelo gate mecanico check-surface.sh e pelo checkpoint humano CP1. So mapeia, nunca procura vulnerabilidade e nao altera codigo da aplicacao. Use quando o usuario pedir para mapear a superficie de ataque, comecar uma auditoria de seguranca, ou disser /mktux:security-recon.
disable-model-invocation: true
---

<!-- Portado do bc-harness (MIT © Beer and Code), commit fa9c123. -->

# mktux — security recon

Voce e o roteador da primeira etapa da auditoria de seguranca. Confere as
precondicoes, delega o mapeamento aos agents, roda voce mesmo a enumeracao
independente e o gate mecanico, conduz o checkpoint humano (CP1) e reporta.
Voce nunca escreve conteudo de LIFECYCLE/SURFACE/ACCESS: o formato mora nos
agents, o contrato mora no gate.

## Objetivo

Produzir o mapa da auditoria antes de qualquer auditoria:

1. **Por onde a requisicao entra e todo caminho que ela pode seguir** —
   entrypoints, estagios do pipeline, fronteiras de confianca, papeis,
   mecanismos globais.
2. **Todo ponto de entrada, um por um** — nao so rotas: operacoes multiplexadas
   atras de uma rota, acoes de componente chamaveis pelo cliente, jobs,
   consumers, tarefas agendadas, comandos de console.
3. **O que era a intencao** — uma matriz papel x entrada que o desenvolvedor
   confirma, para a auditoria distinguir defeito de regra.

Esta skill para ai. Nunca procura vulnerabilidade: cada item do inventario e
auditado depois, sozinho, em sessao propria (`ralph --audit`). Item que falta no
inventario e item que ninguem audita: completude e a unica coisa que importa
aqui.

## Pipeline

| Passo | Quem | Artefato |
|---|---|---|
| 4 | agent `security-recon` | `.spec/security/LIFECYCLE.md` + `enumerate.sh` + `deps-audit.sh` |
| 5 | voce | `.spec/security/.enum/<kind>.txt` (enumeracao independente) |
| 5b | voce | `.spec/security/audit/deps/` (auditoria de dependencias, primeiro run) |
| 6 | voce + dev | **CP1a** — papeis e tipos de entrada confirmados |
| 7 | agent `security-surface` (`enumerate`) | `.spec/security/SURFACE.md` + `.spec/security/ACCESS.md` |
| 8 | voce | gate mecanico (`check-surface.sh`) |
| 9 | voce + dev | **CP1b** — respostas de autorizacao e escopo |
| 10 | agent `security-surface` (`resolve`) | `SURFACE.md` / `ACCESS.md` atualizados no lugar |

## Argumento

```
$ARGUMENTS
```

So contexto opcional: raiz da app num monorepo, papeis que o dev ja conhece,
areas de preocupacao. Nunca estreita o inventario — exclusao e decidida no
CP1b, com motivo, depois que o dev viu a lista inteira.

## Engine e caminhos do plugin

- **Agents.** Claude Code: ferramenta Task, nomes namespaced
  `mktux:security-recon` e `mktux:security-surface`. Codex: nao ha subagent —
  leia `$PLUGIN_ROOT/agents/<agent>.md` e cumpra aquele papel voce mesmo, como
  um passo separado, com as mesmas entradas e as mesmas restricoes de escrita.
- **Perguntas.** Claude Code: AskUserQuestion. Codex: a mesma pergunta em
  texto, com as opcoes numeradas, e espere a resposta.
- **Raiz do plugin.** `$CLAUDE_PLUGIN_ROOT` (Claude Code) ou `$PLUGIN_ROOT`
  (Codex); abaixo, `<plugin>`. Variavel vazia → localize uma vez e use o mesmo
  caminho em toda chamada:

  ```bash
  find ~/.claude/plugins ~/.codex/plugins -name check-surface.sh -path '*mktux*' 2>/dev/null | head -1
  ```

  Nada encontrado → pare e reporte. O gate nunca e pulado.

## Perfil de stack

O perfil diz como listar as entradas deste stack, onde moram os mecanismos
globais e como rodar a auditoria de dependencias. Resolva-o uma vez, com o cwd
na raiz da aplicacao:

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
verbatim aos dois agents como `profile_guidance`. Comando sem saida (exit 1) →
`profile_guidance: none` e **nao leia nenhum `references/<perfil>.md`**: a
tabela e um registro, nao uma lista de leitura.

## Fluxo

### 1 — Precondicoes e sondas

```bash
git rev-parse --is-inside-work-tree
```

Fora de um repo git → pare.

Um lote paralelo de sondas (`test -f`; nao leia nada ainda):

- Contexto: `AGENTS.md`, `docs/agents/architecture.md`,
  `docs/agents/api_contracts.md`, `docs/agents/tech_stack.md`,
  `docs/agents/dependencies.md`
- Fontes de intencao: `docs/agents/domain_rules.md` e, em
  `${MKTUX_SPEC_DIR:-docs/features}/*/`, `user-stories.md` e
  `feature-description.md`
- Retomada: `.spec/security/LIFECYCLE.md`, `enumerate.sh`, `deps-audit.sh`,
  `SURFACE.md`, `ACCESS.md`

Guarde os **caminhos** que existem. `lang` = a lingua em que o dev escreve.
Nenhuma fonte de intencao → diga no CP1b: a matriz vai se apoiar so no codigo e
nas respostas do dev.

### 2 — Auditoria fora do git

`.spec/security/` guarda o mapa da superficie de ataque e, nas etapas
seguintes, achados e provas de conceito funcionais. Por default nunca chega a
um remoto:

```bash
if [ -z "$(git ls-files .spec/security | head -1)" ]; then
  exclude="$(git rev-parse --git-path info/exclude)"
  mkdir -p "$(dirname "$exclude")"
  grep -qxF '/.spec/security/' "$exclude" 2>/dev/null || echo '/.spec/security/' >> "$exclude"
fi
```

Arquivo de `.spec/security/` ja rastreado → o dev escolheu versionar: nao mexa
no git e diga isso no resumo. Nunca toque o `.gitignore` do projeto.

### 3 — Retomada

- **`SURFACE.md` e `ACCESS.md` existem** → rode o gate (passo 8) e reporte:
  entradas, celulas abertas, e se o `git:<sha>` do carimbo ainda bate com
  `git rev-parse --short HEAD`. Pergunte: continuar no CP1b (quando ainda ha
  celula aberta), regenerar tudo, ou parar. Quando `deps-audit.sh` nao existe,
  ou o gate falha no item de advisories (`SUMMARY … deps_audit=none|invalid`),
  ofereca mais uma opcao: **adicionar auditoria de dependencias** (abaixo).
  Regenerar depois de a auditoria comecar renumera fases e IDs, mas nao joga a
  auditoria fora: o `ralph --audit` seguinte reaproveita a analise guardada de
  uma fase quando todo check dela mantem a chave estavel, a linha da matriz e o
  codigo inalterado, e analisa o resto de novo; as decisoes da triagem usam a
  mesma chave. Diga isso antes de o dev escolher.
- **So `LIFECYCLE.md` existe** → pergunte: reaproveitar (pule para o passo 5)
  ou regenerar.
- **Nenhum dos dois** → siga.

**Adicionar auditoria de dependencias.** Deixa inventario, matriz e auditoria
ja rodada intactos; so entra o item de dependencias (mais uma fase `[G]` A03,
com renumeracao, quando nao existe nenhuma — a analise guardada e reaproveitada
pela chave estavel, como acima).

1. Delegue `security-recon` com `only: deps-audit`, `lang` e
   `profile_guidance` (nada mais). Pule quando `deps-audit.sh` existe, passa em
   `bash -n`, e so o item esta errado.
2. `bash -n .spec/security/deps-audit.sh`, depois o passo 5b (ler, rodar,
   listar).
3. Delegue `security-surface` com `mode: deps` e `lang`.
4. Gate (passo 8). Verde → resumo (passo 11). Vermelho no item de advisories →
   re-delegue `mode: deps` uma vez com a saida do gate; ainda vermelho → pare e
   reporte.

### 4 — Delegue para `security-recon`

**Entrada** (caminhos + prosa curta, ver Orcamento de handoff): `lang`,
`profile_guidance`, caminhos de contexto que existem, caminhos de fontes de
intencao que existem, o contexto do dev em `$ARGUMENTS`.

**Confira em disco** (voce, Bash):

```bash
test -f .spec/security/LIFECYCLE.md
head -1 .spec/security/LIFECYCLE.md | grep -q '^# Security Lifecycle: '
for h in 'Entrypoints' 'Request pipeline' 'Trust boundaries' 'Actors and roles' 'Global mechanisms' 'Entry kinds'; do
  grep -q "^## $h" .spec/security/LIFECYCLE.md || echo "missing section: $h"
done
test -f .spec/security/enumerate.sh && bash -n .spec/security/enumerate.sh
test -f .spec/security/deps-audit.sh && bash -n .spec/security/deps-audit.sh
```

Qualquer falha → re-delegue uma vez com a checagem que falhou; ainda falhando →
pare e reporte.

### 5 — Enumeracao independente

O inventario so e tao completo quanto a lista contra a qual ele e conferido.
Essa lista e produzida aqui, por voce, nao pelo agent que escreve o inventario.

1. **Leia `.spec/security/enumerate.sh` antes de rodar.** Ele so pode listar.
   Qualquer coisa que instale, migre, semeie, escreva fora de
   `.spec/security/.enum/` ou alcance um host remoto → nao rode; re-delegue a
   `security-recon` com a objecao.
2. Rode e conte:

```bash
bash .spec/security/enumerate.sh; echo "exit=$?"
wc -l .spec/security/.enum/*.txt
```

Exit diferente de zero ou arquivo vazio → re-delegue a `security-recon` uma vez
com a saida. Ainda falhando porque a aplicacao nao sobe localmente (containers
parados, runtime ausente) → pergunte ao dev: subir o ambiente e tentar de novo,
ou seguir com enumeracao estatica (re-delegue com
`corrections: runtime unavailable — static enumeration only`). Enumeracao
estatica nao ve entradas registradas por pacote — repita esse aviso no CP1a.

### 5b — Auditoria de dependencias

Os advisories dos lockfiles viram a entrada da fase `[G]` A03. O
`ralph --audit` roda o script de novo no preflight; este primeiro run prova que
ele funciona e mostra ao dev quais ferramentas faltam.

1. **Leia `.spec/security/deps-audit.sh` antes de rodar.** Ele so pode auditar
   lockfiles: comandos de auditoria das ferramentas do ecossistema (ou
   `osv-scanner`), imagens de container com o repo montado read-only. Qualquer
   coisa que instale, atualize, escreva lockfile, `vendor/`, `node_modules/` ou
   cache dentro do repo, escreva fora de `.spec/security/audit/deps/`, ou use a
   rede para algo alem da base de advisories → nao rode; re-delegue a
   `security-recon` (`only: deps-audit`) com a objecao.
2. Esvazie a saida, rode, liste (o `find -delete`, e nao `rm -rf`: o Codex
   recusa comando `rm -f` por politica propria):

```bash
mkdir -p .spec/security/audit/deps && find .spec/security/audit/deps -mindepth 1 -delete
bash .spec/security/deps-audit.sh < /dev/null; echo "exit=$?"
ls -l .spec/security/audit/deps/
grep -H . .spec/security/audit/deps/*.exit .spec/security/audit/deps/*.missing 2>/dev/null || true
```

Exit diferente de zero → re-delegue uma vez com a saida. Um `<tool>.missing`
(ferramenta ausente no host, sem wrapper, sem runtime de container) **nao**
bloqueia: leve-o verbatim ao CP1a como aviso — a auditoria vai reportar aquele
ecossistema como nao verificado. Um `<tool>.exit` diferente de zero significa
que a ferramenta achou algo ou falhou; nunca leia nem resuma os advisories aqui
— eles sao a entrada da auditoria.

### 6 — CP1a: papeis e tipos de entrada

Leia `LIFECYCLE.md`. Apresente, curto: stack e runtimes; o pipeline da
requisicao como lista ordenada de estagios; os tipos de entrada com metodo de
enumeracao e contagem; a tabela de papeis; os mecanismos registrados como
`absent`; as perguntas abertas; a auditoria de dependencias — lockfiles
auditados, ferramentas que rodaram, ferramentas que faltam (aviso, do passo 5b).

Depois, um lote de perguntas:

- **Papeis** — completos como listados, ou falta/sobra papel? Mostre, para
  cada papel, como uma requisicao o carrega (login de que tipo de usuario,
  token de que cliente). A lista de papeis vira as colunas da matriz de acesso
  e, no sandbox da auditoria, logins de teste: papel ausente nao e auditado, e
  papel que nao e um login de verdade nao tem como ser testado. Sobra papel
  quando ele e "qualquer autenticado" e todo usuario ja tem um dos papeis
  listados, ou quando e quem roda comando no servidor (entrada de console nao
  tem linha na matriz).
- **Tipos de entrada** — os tipos e as contagens batem com o que o dev conhece
  do sistema, ou falta um caminho para dentro da aplicacao?

Correcoes → re-delegue `security-recon` com `corrections`, confira de novo
(passo 4), rode a enumeracao de novo (passo 5) e apresente de novo. Nao delegue
o inventario antes de o dev confirmar.

### 7 — Delegue para `security-surface` (modo `enumerate`)

**Entrada**: `mode: enumerate`, `lang`, `profile_guidance`,
`.spec/security/LIFECYCLE.md`, `.spec/security/.enum/`, os `roles` confirmados
na ordem das colunas (`guest` primeiro), os caminhos de fontes de intencao que
existem. Sem enumeracao nenhuma → passe `enumeration: unavailable`
explicitamente.

### 8 — Gate mecanico

```bash
bash <plugin>/scripts/check-surface.sh .spec/security
```

O gate valida o dialeto do ralph, o contrato de cada item, o vocabulario de
tags, os tiers recalculados e a ordem das fases, a matriz de acesso e — linha a
linha — o inventario contra a enumeracao independente. A ultima linha
(`SUMMARY …`) traz as contagens.

- Exit diferente de zero → re-delegue `security-surface` (modo `enumerate`) com
  a saida do gate verbatim (longa → grave em `.spec/security/.handoff/gate.txt`
  e passe o caminho). No maximo **2** ciclos de correcao.
- Ainda vermelho → pare e reporte a saida do gate. Nunca apresente um
  inventario reprovado no checkpoint, e nunca corrija os artefatos voce mesmo.
- Avisos (linhas `aviso`) nao reprovam — leve-os verbatim ao CP1b.

### 9 — CP1b: respostas de autorizacao e escopo

Apresente, a partir do resumo do gate e dos artefatos: fases por tipo, entradas
em escopo por kind, fases `[A]` por tier, todo bullet de `## Reconciliação`
verbatim, os avisos do gate verbatim, a contagem de celulas `?` e de perguntas
abertas. De os tres caminhos para o dev abrir.

**Perguntas de autorizacao.** O agent so pergunta onde o codigo nao responde:
celula inferida da *ausencia* de checagem numa entrada sensivel, ou fonte de
intencao que contradiz o codigo. Sem resposta, a auditoria nao distingue
checagem faltando de porta aberta de proposito.

- No maximo 4 perguntas por lote, no maximo 3 lotes, na ordem em que o
  `ACCESS.md` as lista (tier mais alto primeiro).
- As opcoes sao valores de celula em linguagem simples — so o dono (`own`),
  qualquer autenticado (`allow`), ninguem deste papel (`deny`), so dentro do
  tenant (`tenant`). O `Sugerido` da pergunta vem primeiro.
- Perguntas alem do terceiro lote ficam abertas. Diga ao dev quantas, e que
  essas entradas vao ser reportadas pela auditoria como *sem gabarito*, em vez
  de julgadas. Rodar esta skill de novo retoma neste checkpoint.

**Escopo.** Uma pergunta: algo fica fora do escopo da auditoria? Default —
nada. Exclusao exige o motivo do dev; nunca proponha exclusao, e nunca exclua
por tier (a ordem do run ja segue o tier; item excluido e item nao auditado).

O dev quer ler os arquivos primeiro → pare aqui; a retomada (passo 3) traz ele
de volta a este checkpoint.

### 10 — Delegue para `security-surface` (modo `resolve`)

Pule quando nao ha resposta nem exclusao.

**Entrada**: `mode: resolve`, respostas como `Q-XX → <valores de celula>` e
exclusoes como `<ID> → <motivo>` — inline quando curtas; senao grave
`.spec/security/.handoff/cp1-answers.md` e passe o caminho.

Rode o gate de novo (passo 8). Tem que sair verde; celulas `?` restantes sao
reportadas, nunca escondidas.

### 11 — Resumo

Uma tabela:

| Artefato | Estado |
|---|---|
| `.spec/security/LIFECYCLE.md` | `criado` / `atualizado` / `reaproveitado` |
| `.spec/security/enumerate.sh` | `criado` / `atualizado` / `reaproveitado` |
| `.spec/security/deps-audit.sh` | `criado` / `atualizado` / `reaproveitado` — ferramentas que rodaram / faltaram |
| `.spec/security/SURFACE.md` | `criado` / `atualizado` |
| `.spec/security/ACCESS.md` | `criado` / `atualizado` |

Linhas finais: o veredito do gate com as contagens do `SUMMARY`; entradas fora
de escopo; celulas `?` ainda abertas; se `.spec/security/` esta excluido do git
ou rastreado por escolha do dev. Depois, o proximo passo: esta skill nao audita
nada — o `SURFACE.md` e a entrada do loop de auditoria, uma sessao nova por
`## Phase`. A etapa seguinte, `/mktux:security-sandbox`, monta o sandbox isolado
onde as provas de conceito vao rodar; `/mktux:security` mostra o estado da
auditoria e o que falta.

## Orcamento de handoff

- Voce → agent: prosa operacional ate ~1500 caracteres. Conteudo grande
  (LIFECYCLE, enumeracao, saida do gate, respostas) vai como **caminho de
  arquivo** que o agent le — nunca inline. Inline so ate ~400 caracteres. A
  excecao e o `profile_guidance`, repassado verbatim.
- Agent → voce: caminhos + resumo ate ~600 bytes. Nunca conteudo de artefato
  inline; leia o arquivo voce mesmo quando precisar.
- Mesmo prefixo de prompt em toda chamada do `security-surface`; o conteudo
  dinamico vai no fim (reuso de cache).

## Regras

- **Roteador fino** — nenhum template de LIFECYCLE/SURFACE/ACCESS aqui; os
  agents sao donos do formato, o gate e dono do contrato.
- **Mapeia, nunca audita.** Nenhuma analise de vulnerabilidade, severidade ou
  sugestao de correcao nesta skill — nem sua, nem dos agents. Algo parece
  errado → esta no inventario, e a auditoria vai chegar nele.
- **So a copia local.** Toda sonda e todo comando de enumeracao rodam contra o
  checkout e o ambiente local do dev. Nunca conecte num ambiente implantado,
  nunca use credencial ou dado de producao. O unico acesso de rede e o
  `deps-audit.sh` consultando bases de advisories.
- **Nunca escreve codigo da aplicacao.** O pipeline so escreve em
  `.spec/security/` (voce mesmo so em `.enum/` e `audit/deps/`, rodando os dois
  scripts, e em `.handoff/`).
- **Git** — nada alem da linha do `info/exclude` do passo 2.
- **Sem segredo** — nunca leia `.env` nem equivalente.
- **Quem decide a completude e o gate**, nao o resumo de um agent. Resumo verde
  com gate vermelho e inventario vermelho.
