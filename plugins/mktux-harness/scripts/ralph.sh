#!/usr/bin/env bash
#
# ralph.sh
#
# Orquestrador que le um documento de fases, quebra em fases, e alimenta cada
# uma ao Codex CLI ou Claude Code para implementacao automatica.
#
# Invariantes:
#   1. Cada fase E cada ciclo de correcao roda em sessao NOVA, com prompt
#      auto-contido. Nunca reutiliza sessao.
#   2. Zero perguntas. Do inicio ao fim sem interacao humana.
#   3. Fase so e "completa" quando passa por 4 gates mecanicos, nunca pelo
#      exit code do engine.
#   4. Limite de uso -> espera o reset e re-executa a MESMA fase, sem consumir
#      ciclo de correcao.
#   5. Um commit por fase concluida.
#
# Agnostico de stack: a fase e o CLAUDE.md/AGENTS.md do projeto definem
# linguagem, framework, comandos e convencoes.
#
# Uso:
#   ralph [opcoes] [caminho-do-arquivo]
#
# Opcoes:
#   --engine codex|claude    engine (default: codex; no --audit e no FIXES.md
#                            da triagem, claude)
#   --model <nome>           modelo da engine (default: o configurado na engine)
#   --effort <nivel>         raciocinio (codex: low..ultra | claude: low..max)
#   --no-smoke               pula o smoke test da engine no preflight
#   --verbose                espelha a saida da engine na tela (default: so no log)
#   --dashboard              painel ao vivo NESTE terminal; o log linear vai
#                            para .phases/logs/run.log. Sem a flag nada muda:
#                            log linear de sempre, e o painel roda em outro
#                            terminal com `ralph-watch`
#   --from N                 comeca na fase N (limpa do progresso as fases >= N)
#   --to N                   para depois da fase N (fases > N ficam para outro run)
#   --keep-going             continua apos uma fase falhar (default: para)
#   --max-cycles N           ciclos de correcao por fase (default: 3)
#   --no-verify              desliga o gate 3 (equivale a RALPH_VERIFY=off)
#   --test-cmd "<cmd>"       comando de teste do projeto (gate 2)
#   --audit                  modo auditoria de seguranca (ver "Modo auditoria")
#   --full                   modo auditoria: ignora o store e reanalisa todas as
#                            fases da faixa (continua arquivando)
#
# Input (primeiro arquivo posicional). O caso normal e passar o caminho:
#     ralph docs/features/<slug>/project-phases.md
#
#   Sem argumento, resolve nesta ordem (fallback da cadeia /init:project-phases):
#     1. .spec/init/project-phases.md
#     2. .spec/project-phases.md         (repos pre-init, com aviso)
#
#   Os .md irmaos do input (feature-description, user-stories, database-schema,
#   ...) entram no prompt: o recorte do que a fase cita (secoes, regras BR,
#   tabelas, stories US — scripts/lib/phase-context.sh) e os caminhos, para
#   consulta pontual.
#
# Contrato de formato do input (validado no preflight):
#   - >= 1 heading `## Phase N: <titulo>`
#   - nenhum heading `## Phase ...` fora desse formato
#   - sub-fases em `### Phase N.M:` (nao viram sessao propria)
#   - qualquer outro `## ` encerra a captura da fase anterior
#   - `**Operational phase**` numa linha sozinha marca fase de close out: o
#     gate 3 reporta mas nao reprova (as tasks nao sao afirmacoes sobre codigo)
#   - `**Check-only phase**` numa linha sozinha marca fase que so afirma estado:
#     gates 2 e 3 rodam contra HEAD antes de abrir sessao; so abre se reprovar
#
# Gates por fase (todos verdes -> commit; qualquer vermelho -> ciclo de correcao):
#   0. engine terminou de verdade (claude: is_error no JSON; codex: exit code)
#   1. a sessao escreveu codigo? SINAL, nao veredito — uma fase ja implementada
#      faz o engine (corretamente) nao escrever nada. Alimenta a causa do ciclo
#      de correcao quando um gate posterior reprova. Excecao: sessao que nao
#      escreveu E nao chamou nenhuma ferramenta nao trabalhou — a fase para na
#      hora, sem gate 2, gate 3 nem ciclo, e o relatorio manda trocar o modelo.
#   2. suite de testes do projeto, rodada PELO ralph (fora da sessao do agente)
#   3. sessao verificadora independente, read-only, task a task — o gate final,
#      roda em toda fase (RALPH_VERIFY=always, default). RALPH_VERIFY=auto
#      economiza: so roda quando o veredito do gate 2 nao basta — sessao que
#      nao escreveu nada (claim "ja implementada"), ciclo de correcao, ou
#      gate 2 desabilitado. --no-verify / RALPH_VERIFY=off desliga. O
#      verificador usa modelo barato por default (claude: haiku; codex:
#      gpt-6.2-sol com esforco baixo) — e leitura + checklist, nao precisa do
#      modelo de implementacao. Recebe as tasks ja numeradas pelo ralph e os
#      arquivos alterados na fase como ponto de partida. Ferramentas: claude so
#      tem Read/Glob/Grep; codex roda em sandbox read-only, instruido a nao
#      rodar build nem teste. Reprovacao que o ciclo de correcao nao aceitou
#      (nao mudou o codigo) vai uma vez por fase a um recurso com o modelo e o
#      effort de implementacao. Evidencia ou contestacao nova segue no prompt
#      desse recurso, sem reabrir antes uma sessao barata.
#
# Contestacao: a sessao que confirma um erro no plano (task que cita o que nao
# existe, contradiz uma BR/US, ou exige quebrar teste que a fase proibe tocar)
# termina a resposta com
#   RALPH-CONTEST: TASK <n> — <evidencia>
# O verificador do gate 3 recebe as contestacoes da fase e confere a evidencia
# no codigo: procede, julga a task pelo objetivo dela; nao procede, INCOMPLETE
# com o motivo, e o ciclo de correcao recebe a recusa. Nada para o run: a
# contestacao aceita sai no relatorio final, para revisao depois.
# Com o gate 2 vermelho o gate 3 nao roda, entao um juiz (mesma engine e modelo
# do verificador, read-only) julga as contestacoes ainda nao julgadas. Procede:
# o ciclo de correcao recebe a menor mudanca autorizada, mesmo em algo que a fase
# protege, e a trava liberada sai no relatorio final. Nao procede: o ciclo de
# correcao recebe a recusa.
#
# Sessoes frias de verdade: os hooks e plugins de RALPH_ISOLATE (default:
# ai-memory) ficam de fora e, no codex, a memoria nativa (features.memories).
# .phases/ e .harness/ entram no .git/info/exclude.
#
# Gates verdes com a arvore limpa => a fase ja estava implementada em HEAD:
# marcada como feita, sem commit (nao ha o que commitar).
#
# Comando de teste (gate 2), primeira regra que resolver:
#   1. --test-cmd "<cmd>"
#   2. RALPH_TEST_CMD
#   3. o perfil de stack do diretorio atual (profiles/<nome>/profile.sh, que
#      define o comando). O que resolve num projeto, sem rodar nada:
#      scripts/mktux-profile.sh test-cmd
#   4. deteccao por manifest:
#        composer.json com scripts.test            -> composer test
#        package.json com scripts.test             -> npm test
#        pytest.ini / pyproject [tool.pytest]      -> pytest (uv run pytest com
#                                                     uv.lock, poetry run pytest
#                                                     com poetry.lock)
#        go.mod                                    -> go test ./...
#        Cargo.toml                                -> cargo test
#   5. nada resolvido -> aviso alto + gate 2 pulado (o gate 3 segura sozinho)
#
# O perfil tambem valida o ambiente no preflight (ex: containers parados ->
# abort, todo gate 2 falharia queimando ciclos de correcao) e acrescenta notas
# ao prompt. Contrato em scripts/lib/profile.sh.
#
# Modo auditoria (--audit), etapa 3 da auditoria de seguranca:
#   Input default .spec/security/SURFACE.md (/mktux:security-recon); engine
#   default claude (o classificador de ciberseguranca da OpenAI recusa a sessao
#   que escreve PoC; fase recusada falha sem ciclo de correcao). Cada fase
#   e um item de auditoria: sessao de ANALISE (claude: Read/Glob/Grep/Write/
#   Edit, sem shell; codex: sandbox workspace-write, sem rede nem Docker) ->
#   PoCs executados PELO ralph no sandbox aprovado (/mktux:security-sandbox) ->
#   verificador independente read-only (claude: sonnet; codex: gpt-6.2-sol com
#   esforco medio; RALPH_VERIFY_MODEL/RALPH_VERIFY_EFFORT trocam). Nunca
#   commita. Artefatos em .spec/security/audit/ (fora do git):
#     findings/phase-NN.md  poc/<ID>.sh  evidence/<ID>.cycle-C.log
#     results/phase-NN.tsv  9 colunas TAB: ID, veredito, evidencia, nota, ckey,
#                           owasp, severity-hint, deps_hash, poc
#     store/<ckey>/         analise arquivada por check (re-auditoria incremental)
#   Preflight: arvore limpa, sandbox/APPROVED igual ao hash dos arquivos de
#   sandbox/ (o algoritmo do check-sandbox.sh), aviso quando uma copia de
#   lockfile no contexto de build diverge do repo, sandbox de pe (fora do ar, o
#   ralph roda o `up` dele) e o deps-audit.sh rodado uma vez, no host.
#   Gates: 0 engine terminou · 1 analise integra (arvore intocada fora de
#   audit/ — senao aborta o run inteiro — e findings no formato) · 2 PoCs
#   (reset antes de cada um e no fim; personas.env no ambiente; exit 0 =
#   CONFIRMED, 3 = SUSPECT, 3 com erro de shell ou outro exit = PoC quebrado)
#   · 3 verificador (REJECTED em CLEAN/NA reprova; em FINDING vira REJECTED,
#   para a triagem). Achado nao e falha: exit 0 se todas as fases fecharam.
#   Re-auditoria incremental: fase cujos checks estao no store com os mesmos
#   arquivos (sha256), a mesma linha do ACCESS.md e a mesma versao do prompt e
#   reaproveitada sem sessao. --full ignora o store; --from/--to delimitam a
#   faixa (auditar em pedacos). Codigo em scripts/lib/security-*.sh.
#
# Variaveis de ambiente:
#   RALPH_TEST_CMD           comando de teste (gate 2); --test-cmd tem prioridade
#   RALPH_VERIFY             gate 3: always (default) | auto | off
#   RALPH_VERIFY_MODEL       modelo das sessoes auxiliares (gate 3)
#                            (default: haiku no claude, gpt-6.2-sol no codex;
#                            sonnet no claude no --audit e no FIXES.md da
#                            triagem)
#   RALPH_VERIFY_EFFORT      esforco dessas sessoes (default: low no codex,
#                            medium no --audit e no FIXES.md da triagem; no
#                            claude fica com o default do modelo)
#   RALPH_MAX_CYCLES         ciclos de correcao por fase (default: 3)
#   RALPH_SESSION_TIMEOUT    segundos que uma sessao de engine pode durar antes
#                            de o ralph encerra-la (default: 3600; 0 desliga).
#                            Sessao encerrada = gate 0 vermelho, com a causa
#   RALPH_MAX_LIMIT_WAITS    esperas consecutivas por limite, por fase (default: 20)
#   RALPH_LIMIT_WAIT_DEFAULT fallback de espera em segundos (default: 1800)
#   RALPH_LIMIT_BUFFER       segundos extras apos o reset (default: 60)
#   RALPH_MAX_TRANSIENT_RETRIES  re-execucoes de uma sessao que caiu por erro
#                            passageiro do provedor (modelo sem capacidade,
#                            sobrecarga, 5xx), sem consumir ciclo (default: 6)
#   RALPH_TRANSIENT_BACKOFF  espera antes da 1a re-execucao, em segundos; dobra a
#                            cada tentativa, ate 600 (default: 30)
#   RALPH_SMOKE              0 desliga o smoke test da engine (default: 1)
#   RALPH_MEMORY             0 desliga a pagina por fase (default: 1; no
#                            ai-memory, sem o binario ou com o servidor fora do
#                            ar, desliga sozinha com aviso no preflight)
#   RALPH_MEMORY_CMD         comando que grava a pagina por fase no lugar do
#                            ai-memory: roda com bash -c na raiz do projeto,
#                            caminho da pagina em $1, corpo na stdin
#   RALPH_MEMORY_BIN         binario do ai-memory (default: ai-memory no PATH)
#   RALPH_ISOLATE            nomes de hooks/plugins tirados das sessoes do ralph,
#                            separados por espaco ou virgula (default: ai-memory)
#   RALPH_HOOK_ISOLATION     0 deixa os hooks/plugins de RALPH_ISOLATE rodarem
#                            nas sessoes do ralph (default: 1 — isola quando os
#                            detecta na config de usuario do claude ou do codex)
#   RALPH_VERBOSE            1 espelha a saida da engine na tela (default: 0)
#   RALPH_DASHBOARD          1 liga o painel embutido (igual a --dashboard)
#   RALPH_POC_TIMEOUT        modo auditoria: timeout de cada PoC em s (default: 180)
#   RALPH_DEPS_TIMEOUT       modo auditoria: timeout do deps-audit.sh em s (default: 600)
#   RALPH_SANDBOX_UP_TIMEOUT modo auditoria: timeout do `up` do sandbox em s (default: 1800)
#
# Estado do run (sempre publicado, com ou sem --dashboard):
#   .phases/state/run.tsv    snapshot TSV reescrito de forma atomica a cada
#                            transicao. Contrato lido pelo ralph-watch.sh:
#                              META  <chave>  <valor>
#                              PHASE <seq> <num> <status> <ciclo> <inicio> <dur> <gates> <titulo>
#                              TASK  <seq> <idx> <status> <texto>
#                              WAIT  <ativo> <ate_epoch> <n> <max>
#                              LOG   <kind> <caminho>
#                            gates = "0:pass:3,1:pass:0,2:run:0,3:pend:0"
#                            status de fase: pending running done failed skipped
#                            status de gate:  pend run pass fail skip
#
# Exportadas para hooks (ex: notify-n8n.sh) durante cada sessao de engine:
#   RALPH_ENGINE             codex | claude
#   RALPH_PHASE_TITLE        titulo da fase corrente
#   RALPH_PHASE_NUM          numero da fase corrente
#   RALPH_PHASE_TOTAL        total de fases do run
#   RALPH_PHASE_ATTEMPT      ciclo corrente (1 = implementacao inicial; 0 = gates
#                            contra HEAD antes da sessao, fase check-only ou ja
#                            commitada)
#   RALPH_SESSION_MODE       impl | verify — o log-tokens grava fase, ciclo e
#                            modo em cada linha do tokens.jsonl
#   RALPH_RUN_ID             identidade unica desta invocacao, inclusive retomadas
#   RALPH_PHASE_MAX_ATTEMPTS igual a RALPH_MAX_CYCLES
#   RALPH_TEST_CMD           o comando do gate 2 (vazio quando desabilitado): o
#                            subagent test-runner roda o mesmo que o gate
#
# Exit code: 0 = todas as fases verdes; 1 = alguma falhou ou abortou.
#
# Pre-requisitos:
#   - Codex: npm install -g @openai/codex + OPENAI_API_KEY
#   - Claude: npm install -g @anthropic-ai/claude-code + ANTHROPIC_API_KEY
#   - Raiz de um repo git, com a arvore de trabalho limpa
#   - Opcional: ai-memory (pagina por fase) — github.com/akitaonrails/ai-memory,
#     ou outro destino via RALPH_MEMORY_CMD

set -euo pipefail

# O run inteiro roda de uma copia do plugin tirada agora. Num run real o Codex
# atualizou o plugin no meio do run (release publicado enquanto rodava) e apagou
# a pasta da versao de onde o ralph tinha subido: o bash seguiu com o ralph.sh
# aberto, mas telemetria, painel, libs e test-runner apontavam para arquivos que
# nao existiam mais. A copia vale ate o fim do run e sai no EXIT. Os hooks que a
# engine roda nas sessoes continuam vindo da instalacao dela: ver
# session_hook_failures. RALPH_SNAPSHOT=0 roda direto da instalacao.
if [ "${RALPH_SNAPSHOT:-1}" != "0" ] && [ -z "${RALPH_SNAPSHOT_DIR:-}" ]; then
  snapshot_src="$(cd "$(dirname "$0")/.." 2> /dev/null && pwd)"
  [ -f "$snapshot_src/scripts/lib/profile.sh" ] || snapshot_src="${MKTUX_HARNESS_ROOT:-}"
  if [ -n "$snapshot_src" ] && [ -f "$snapshot_src/scripts/lib/profile.sh" ] \
    && RALPH_SNAPSHOT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/ralph-plugin.XXXXXX" 2> /dev/null); then
    # $0 por cima: uma copia avulsa do ralph.sh (RALPH_BIN nos testes) roda ela
    # mesma, com as libs do plugin.
    if cp -R "$snapshot_src/." "$RALPH_SNAPSHOT_DIR/" 2> /dev/null \
      && cp "$0" "$RALPH_SNAPSHOT_DIR/scripts/ralph.sh" 2> /dev/null; then
      RALPH_HARNESS_REVISION="${RALPH_HARNESS_REVISION:-$(git -C "$snapshot_src" rev-parse HEAD 2> /dev/null || true)}"
      export RALPH_HARNESS_REVISION RALPH_SNAPSHOT_DIR MKTUX_HARNESS_ROOT="$RALPH_SNAPSHOT_DIR"
      exec bash "$RALPH_SNAPSHOT_DIR/scripts/ralph.sh" "$@"
    fi
    rm -rf "$RALPH_SNAPSHOT_DIR"
  fi
  unset RALPH_SNAPSHOT_DIR snapshot_src
fi
# Antes de qualquer trap do run (que chamam cleanup_run): saida cedo, no
# preflight, tambem apaga a copia.
trap '[ -z "${RALPH_SNAPSHOT_DIR:-}" ] || rm -rf "$RALPH_SNAPSHOT_DIR"' EXIT

# Vazio = sem --engine: codex na implementacao, claude na auditoria e no
# FIXES.md da triagem (ver SEC_FIXES abaixo).
ENGINE=""
INPUT_FILE=""
FROM_PHASE=0
TO_PHASE=0
AUDIT=0
AUDIT_FULL=0
KEEP_GOING=false
TEST_CMD_FLAG=""
MAX_CYCLES="${RALPH_MAX_CYCLES:-3}"
VERIFY_MODE="${RALPH_VERIFY:-always}"
VERIFY_MODEL=""
VERIFY_EFFORT=""
MODEL=""
EFFORT=""
SKIP_SMOKE=0
if [ "${RALPH_SMOKE:-1}" = "0" ]; then SKIP_SMOKE=1; fi
MEMORY_ENABLED="${RALPH_MEMORY:-1}"
MEMORY_BIN="${RALPH_MEMORY_BIN:-ai-memory}"
MEMORY_CMD="${RALPH_MEMORY_CMD:-}"
HOOK_ISOLATION="${RALPH_HOOK_ISOLATION:-1}"
# Nomes isolados, normalizados para "a b c". So separadores = lista vazia.
ISOLATE_LIST=$(printf '%s' "${RALPH_ISOLATE:-ai-memory}" | tr ',[:space:]' ' ' \
  | tr -s ' ' | sed 's/^ //; s/ $//')
VERBOSE=0
if [ "${RALPH_VERBOSE:-0}" = "1" ]; then VERBOSE=1; fi
DASHBOARD=0
if [ "${RALPH_DASHBOARD:-0}" = "1" ]; then DASHBOARD=1; fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --engine)      ENGINE="$2"; shift 2 ;;
    --engine=*)    ENGINE="${1#*=}"; shift ;;
    --from)        FROM_PHASE="$2"; shift 2 ;;
    --from=*)      FROM_PHASE="${1#*=}"; shift ;;
    --to)          TO_PHASE="$2"; shift 2 ;;
    --to=*)        TO_PHASE="${1#*=}"; shift ;;
    --audit)       AUDIT=1; shift ;;
    --full)        AUDIT_FULL=1; shift ;;
    --max-cycles)  MAX_CYCLES="$2"; shift 2 ;;
    --max-cycles=*) MAX_CYCLES="${1#*=}"; shift ;;
    --test-cmd)    TEST_CMD_FLAG="$2"; shift 2 ;;
    --test-cmd=*)  TEST_CMD_FLAG="${1#*=}"; shift ;;
    --keep-going)  KEEP_GOING=true; shift ;;
    --no-verify)   VERIFY_MODE="off"; shift ;;
    --model)       MODEL="$2"; shift 2 ;;
    --model=*)     MODEL="${1#*=}"; shift ;;
    --effort)      EFFORT="$2"; shift 2 ;;
    --effort=*)    EFFORT="${1#*=}"; shift ;;
    --no-smoke)    SKIP_SMOKE=1; shift ;;
    --verbose)     VERBOSE=1; shift ;;
    --dashboard)   DASHBOARD=1; shift ;;
    -h|--help)     sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
    *)             INPUT_FILE="$1"; shift ;;
  esac
done

# FIXES.md da triagem: o carimbo da linha 2 diz que o plano corrige achados de
# seguranca, cada um com o teste de regressao derivado do PoC.
SEC_FIXES=0
if [ "$AUDIT" -eq 0 ] && [ -n "$INPUT_FILE" ] && [ -f "$INPUT_FILE" ] \
  && [[ "$(sed -n 2p "$INPUT_FILE")" == "<!-- Generated by /mktux:security-triage — decisions:sha256:"* ]]; then
  SEC_FIXES=1
fi

# Auditoria e FIXES.md da triagem rodam no claude por default: o classificador
# de ciberseguranca da OpenAI recusa a sessao que escreve PoC e, na correcao,
# a sessao do codex deixa "pendente" o teste que repete o pedido do PoC — num
# run real, dois de tres ciclos de uma fase terminaram assim.
if [ -z "$ENGINE" ]; then
  if [ "$AUDIT" -eq 1 ] || [ "$SEC_FIXES" -eq 1 ]; then ENGINE="claude"; else ENGINE="codex"; fi
fi

PHASES_DIR=".phases"
LOG_DIR=".phases/logs"
PROMPT_DIR=".phases/prompts"
STATE_DIR=".phases/state"
MANIFEST="$PHASES_DIR/manifest.txt"
PROGRESS_FILE="$PHASES_DIR/.progress"
STATE_FILE="$STATE_DIR/run.tsv"
RUN_LOG="$LOG_DIR/run.log"

MAX_LIMIT_WAITS="${RALPH_MAX_LIMIT_WAITS:-20}"
LIMIT_WAIT_DEFAULT="${RALPH_LIMIT_WAIT_DEFAULT:-1800}"
LIMIT_BUFFER="${RALPH_LIMIT_BUFFER:-60}"
MAX_TRANSIENT_RETRIES="${RALPH_MAX_TRANSIENT_RETRIES:-6}"
TRANSIENT_BACKOFF="${RALPH_TRANSIENT_BACKOFF:-30}"
SESSION_TIMEOUT="${RALPH_SESSION_TIMEOUT:-3600}"
# 1 quando o watchdog encerrou a ultima sessao (run_logged). Lido pelo gate 0.
SESSION_TIMED_OUT=0

TEST_CMD=""
PROFILE=""
LIMIT_WAITS=0
# Flags de modelo/effort montadas uma vez: o smoke test e o loop usam as MESMAS,
# entao o que passa no smoke e literalmente o que roda em cada fase.
ENGINE_IMPL_ARGS=()
# Flags das sessoes auxiliares (gate 3): modelo barato, nunca o de
# implementacao. Sao leitura + checklist, nao valem opus/xhigh por fase.
ENGINE_VERIFY_ARGS=()
# Plano B das sessoes de leitura quando o modelo barato nao responde: o modelo
# de implementacao, com o effort do verificador. Ver run_engine.
ENGINE_VERIFY_FALLBACK_ARGS=()
VERIFY_FALLBACK_MODEL=""
# Liga o plano B na proxima sessao de leitura, sem esperar erro (gate 3 que
# terminou sem veredito e vai tentar de novo).
ENGINE_FORCE_FALLBACK=0
# Recurso do gate 3: o modelo E o effort de implementacao. O plano B acima troca
# so o modelo; com verificador e implementacao no mesmo modelo, ele repetiria o
# mesmo juiz. Ver gate3_appeal.
ENGINE_VERIFY_APPEAL_ARGS=()
ENGINE_VERIFY_APPEAL=0
# 1 quando run_engine desistiu de um erro passageiro que nao passou.
ENGINE_TRANSIENT_EXHAUSTED=0
# Flags que tiram os hooks do ai-memory de TODA sessao do ralph (smoke, impl,
# gate 3). Montadas no preflight por resolve_hook_isolation.
ENGINE_ISOLATION_ARGS=()
# Settings filtrado do claude. Arquivo 0600 fora do repo, nao argv: o
# settings.json pode ter segredo no bloco env, e argv aparece no `ps`.
ISOLATION_SETTINGS_FILE=""
# Instrucoes do projeto que a engine ja poe no contexto de cada sessao, uma por
# linha: "<caminho>\t<via>" (via vazia = carregado pela engine; senao, o arquivo
# carregado que contem este). Montado por resolve_instruction_docs.
LOADED_DOCS=""
# Instrucao que existe mas a engine nao carrega sozinha (o prompt manda ler uma vez).
UNLOADED_DOCS=""
# Bloqueios do reread-guard nas sessoes deste run (uma linha por bloqueio).
REREAD_LOG=""
REREAD_GUARD="${RALPH_REREAD_GUARD:-1}"
REREAD_BLOCKED_TOTAL=0
REREAD_SLIPPED_TOTAL=0
# Hooks que a engine nao conseguiu rodar (codex: "hook: <evento> Failed").
HOOK_FAIL_SESSIONS=0
HOOK_FAIL_TOTAL=0
# Gate 2 reaproveitado quando o codigo e o mesmo da ultima suite verde.
GATE2_REUSE="${RALPH_GATE2_REUSE:-1}"
GATE2_GREEN_SIG=""
GATE2_GREEN_LOG=""
GATE2_REUSED=0

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log()     { echo -e "${BLUE}[$(date '+%H:%M:%S')]${NC} $1"; }
success() { echo -e "${GREEN}[$(date '+%H:%M:%S')] $1${NC}"; }
warn()    { echo -e "${YELLOW}[$(date '+%H:%M:%S')] $1${NC}"; }
fail()    { echo -e "${RED}[$(date '+%H:%M:%S')] $1${NC}"; }

# Perfis de stack: o ralph pergunta ao perfil do projeto o comando de teste, o
# preflight do ambiente e as notas do prompt, em vez de conhecer cada stack.
# A lib mora ao lado deste script; uma copia avulsa dele (ex: RALPH_BIN nos
# testes) acha o plugin por MKTUX_HARNESS_ROOT, o mesmo do wrapper do PATH.
RALPH_LIB="$(cd "$(dirname "$0")" && pwd)/lib/profile.sh"
[ -f "$RALPH_LIB" ] || RALPH_LIB="${MKTUX_HARNESS_ROOT:-}/scripts/lib/profile.sh"
if [ ! -f "$RALPH_LIB" ]; then
  fail "Nao achei scripts/lib/profile.sh ao lado do ralph.sh."
  fail "Rodando uma copia avulsa do ralph.sh? Aponte MKTUX_HARNESS_ROOT para a raiz do plugin."
  exit 1
fi
# shellcheck disable=SC1090
. "$RALPH_LIB"
# shellcheck disable=SC1091
. "$(dirname "$RALPH_LIB")/phase-context.sh"
# Modo auditoria (--audit): funcoes e estado em libs proprias, carregadas
# sempre (so definem); o main() desvia para sec_main quando AUDIT=1.
for _sec_lib in security-preflight security-prompts security-gates security-store security-run; do
  # shellcheck disable=SC1090
  . "$(dirname "$RALPH_LIB")/$_sec_lib.sh"
done
unset _sec_lib
TELEMETRY_BIN="$(dirname "$RALPH_LIB")/../telemetry.py"

telemetry_finish() {
  [ -n "${RALPH_RUN_ID:-}" ] || return 0
  python3 "$TELEMETRY_BIN" summary --run-id "$RALPH_RUN_ID" --finished > /dev/null 2>&1 || true
}

telemetry_start() {
  if ! command -v python3 > /dev/null 2>&1; then
    warn "Telemetria por run indisponivel: python3 nao encontrado. Gates seguem normalmente."
    return 0
  fi
  export RALPH_RUN_ID
  RALPH_RUN_ID=$(python3 -c 'import uuid; print(uuid.uuid4())')
  local plugin_root version revision
  plugin_root=$(cd "$(dirname "$RALPH_LIB")/../.." && pwd)
  version=$(jq -r '.version' "$plugin_root/.codex-plugin/plugin.json")
  # Na copia do run nao ha git: a revisao vem da instalacao, gravada antes do exec.
  revision=${RALPH_HARNESS_REVISION:-$(git -C "$plugin_root" rev-parse HEAD 2> /dev/null || true)}
  export RALPH_HARNESS_REVISION="$revision"
  if ! python3 "$TELEMETRY_BIN" init --run-id "$RALPH_RUN_ID" --root "$PWD" \
    --plan "$INPUT_FILE" --version "$version" --engine "$ENGINE" \
    --model "$MODEL" --effort "$EFFORT" \
    --verify-model "$VERIFY_MODEL" --verify-effort "$VERIFY_EFFORT"; then
    warn "Nao consegui iniciar a telemetria por run. Gates seguem normalmente."
    unset RALPH_RUN_ID
    return 0
  fi
  trap 'cleanup_run; telemetry_finish; cleanup_snapshot' EXIT
}

format_duration() {
  local total_seconds=$1
  local hours=$((total_seconds / 3600))
  local minutes=$(((total_seconds % 3600) / 60))
  local seconds=$((total_seconds % 60))

  if [ "$hours" -gt 0 ]; then
    printf "%dh %dm %ds" "$hours" "$minutes" "$seconds"
  elif [ "$minutes" -gt 0 ]; then
    printf "%dm %ds" "$minutes" "$seconds"
  else
    printf "%ds" "$seconds"
  fi
}

# Formata um epoch de forma portavel: GNU date usa `-d @TS`, BSD/macOS usa `-r TS`.
# Sem isso o script imprime "illegal option -- d" e horario vazio no macOS.
fmt_ts() {
  local ts="$1"
  date -r "$ts" '+%d/%m/%Y %H:%M:%S' 2>/dev/null \
    || date -d "@$ts" '+%d/%m/%Y %H:%M:%S' 2>/dev/null \
    || echo "?"
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------

resolve_input_file() {
  if [ -n "$INPUT_FILE" ]; then
    return 0
  fi

  if [ "$AUDIT" -eq 1 ]; then
    INPUT_FILE="$SEC_DIR/SURFACE.md"
    if [ ! -f "$INPUT_FILE" ]; then
      fail "Modo auditoria sem $INPUT_FILE: rode /mktux:security-recon (etapa 1) e"
      fail "/mktux:security-sandbox (etapa 2) antes de ralph --audit."
      exit 1
    fi
    return 0
  fi

  if [ -f ".spec/init/project-phases.md" ]; then
    INPUT_FILE=".spec/init/project-phases.md"
  elif [ -f ".spec/project-phases.md" ]; then
    INPUT_FILE=".spec/project-phases.md"
    warn "Usando .spec/project-phases.md (layout pre-init). O padrao atual e .spec/init/project-phases.md."
  else
    fail "Nenhum documento de fases encontrado."
    fail "Passe o caminho como argumento, ex:"
    fail "    ralph docs/features/<slug>/project-phases.md"
    fail "Sem argumento, o fallback e .spec/init/project-phases.md (cadeia /init:project-phases)."
    exit 1
  fi
}

validate_input_format() {
  local top_level
  top_level=$(grep -cE '^## Phase [0-9]+: ' "$INPUT_FILE" || true)

  if [ "$top_level" -lt 1 ]; then
    fail "Contrato de formato violado: nenhum heading '## Phase N: <titulo>' em $INPUT_FILE"
    fail "ralph quebra o documento por esse heading. Corrija o documento antes de rodar."
    exit 1
  fi

  local malformed
  malformed=$(grep -E '^## Phase' "$INPUT_FILE" | grep -vE '^## Phase [0-9]+: ' || true)
  if [ -n "$malformed" ]; then
    fail "Contrato de formato violado: headings '## Phase' fora do formato '## Phase N: <titulo>':"
    echo "$malformed" | sed 's/^/    /'
    fail "Uma fase com heading torto some silenciosamente do run. Corrija antes de gastar tokens."
    exit 1
  fi

  log "Formato do input OK ($top_level fases declaradas)"
}

# .phases/ e o estado do run; .harness/ e a telemetria que os hooks do plugin
# gravam a cada tool call. Fora do git os dois: .harness/ visivel faz toda sessao
# "escrever" (o gate 1 perde o sinal e o ciclo travado nunca e detectado) e entra
# no commit de toda fase. --git-path resolve o exclude certo tambem em worktree.
exclude_run_dirs() {
  local exclude_file entry
  exclude_file="$(git rev-parse --git-path info/exclude)"
  mkdir -p "$(dirname "$exclude_file")"
  for entry in /.phases/ /.harness/; do
    if ! grep -qxF "$entry" "$exclude_file" 2>/dev/null; then
      echo "$entry" >> "$exclude_file"
      log "Registrado $entry em .git/info/exclude (nao mexe no .gitignore do projeto)"
    fi
  done

  # Exclude nao vale para arquivo ja versionado.
  if [ -n "$(git ls-files -- .harness | head -n 1)" ]; then
    fail ".harness/ esta versionado neste repo. A telemetria dos hooks muda a cada tool"
    fail "call: entraria no commit de toda fase e o gate 1 veria escrita em toda sessao."
    fail "Tire do git antes de rodar:"
    fail "    git rm -r --cached .harness && git commit -m 'chore: untrack .harness'"
    exit 1
  fi
}

# O perfil do diretorio atual. Nao sobe: o ralph roda na raiz do projeto, e os
# caminhos que o perfil devolve (ex: wrapper do container) sao relativos a ela.
resolve_profile() {
  PROFILE="$(mktux_profile_at "$PWD" || true)"
  [ -n "$PROFILE" ] || return 0
  mktux_load_profile "$PROFILE"
  log "Perfil de stack: $PROFILE"
}

# Gate 2 so tem valor se rodar de verdade: o perfil checa, antes da 1a sessao,
# que o ambiente roda o comando (ex: containers de pe).
check_test_env() {
  [ -n "$PROFILE" ] || return 0
  profile_preflight "$TEST_CMD"
}

resolve_test_cmd() {
  resolve_profile

  if [ -n "$TEST_CMD_FLAG" ]; then
    TEST_CMD="$TEST_CMD_FLAG"
    log "Gate 2 — comando de teste (--test-cmd): $TEST_CMD"
    check_test_env
    return 0
  fi

  if [ -n "${RALPH_TEST_CMD:-}" ]; then
    TEST_CMD="$RALPH_TEST_CMD"
    log "Gate 2 — comando de teste (RALPH_TEST_CMD): $TEST_CMD"
    check_test_env
    return 0
  fi

  # O perfil vem ANTES da deteccao por manifest: num projeto cujos testes rodam
  # em container o host nao tem runtime nem banco, e o comando do manifest
  # mentiria como gate.
  if [ -n "$PROFILE" ]; then
    TEST_CMD="$(profile_test_cmd)"
  fi
  if [ -z "$TEST_CMD" ]; then
    TEST_CMD="$(mktux_generic_test_cmd)"
  fi

  if [ -n "$TEST_CMD" ]; then
    log "Gate 2 — comando de teste (detectado): $TEST_CMD"
    check_test_env
  else
    warn "Gate 2 DESABILITADO: nenhum comando de teste resolvido."
    if [ "$VERIFY_MODE" = "off" ]; then
      warn "--no-verify tambem desligou o gate 3: NENHUMA validacao mecanica ativa."
    else
      warn "Passe --test-cmd '<cmd>' ou defina RALPH_TEST_CMD. O gate 3 (verificador) roda em toda fase."
    fi
  fi
}

# Tira das sessoes do ralph os hooks e plugins de RALPH_ISOLATE (default:
# ai-memory). O caso que motivou: o SessionStart do ai-memory faz um GET
# destrutivo em /handoff e injeta o resultado como contexto. Sem isto a fase 1
# consome o handoff que o humano deixou, cada sessao recebe o "onde parou" da
# anterior (quebra a sessao fria e contamina o juiz do gate 3 — o
# --strict-mcp-config nao ajuda, hook nao e MCP) e o fim do run deixa como
# handoff a sessao do verificador. O registro do run vai por save_memory.
#
# Qualquer plugin que injete contexto no SessionStart quebra a sessao fria do
# mesmo jeito, de memoria ou nao: por isso o alvo e uma lista de nomes, nao o
# ai-memory fixo. Cada nome casa com o handler de hook cujo comando o contem e
# com o plugin <nome>@<marketplace>.
#
# Os hooks ficam na config de USUARIO e o ai-memory nao tem variavel de ambiente
# que os desligue (AI_MEMORY_CAPTURE_OWNER corta a captura, mas o handoff
# continua sendo entregue), entao a engine recebe a config sem eles:
#   claude: --setting-sources project,local + --settings com o settings.json do
#           usuario MENOS os hooks isolados. Sem o --settings a sessao perde
#           model, effortLevel, plugins e os demais hooks do usuario.
#   codex:  -c hooks.state={"<hooks.json>:<evento>:<grupo>:<handler>"={enabled=false}}
#           so para os handlers isolados. O -c faz merge em hooks.state: a
#           confianca gravada dos outros hooks (inclusive os do mktux) continua.
#
# Plugin de marketplace (ex: ai-memory@ai-memory, desde o 3.0) traz os mesmos
# hooks por outro caminho. Plugin ligado na config de usuario e desligado na
# sessao: enabledPlugins false no --settings (claude) ou
# -c plugins={"<nome>@<marketplace>"={enabled=false}} (codex, merge como o
# hooks.state).
resolve_hook_isolation() {
  ENGINE_ISOLATION_ARGS=()
  [ "$HOOK_ISOLATION" = "0" ] && return 0
  [ -n "$ISOLATE_LIST" ] || return 0

  if [[ "$ENGINE" == "claude" ]]; then
    isolate_claude_hooks
  else
    isolate_codex_hooks
  fi
}

# Defs jq compartilhadas pelas duas engines; o chamador passa --arg names.
ISOLATE_JQ_DEFS='
  def isolated_names: $names | split(" ") | map(select(. != ""));
  def isolated_hook: (.command // "") as $c
    | any(isolated_names[]; . as $n | $c | contains($n));
  def isolated_plugin: .key as $k
    | any(isolated_names[]; . as $n | $k | startswith($n + "@"));'

# isolate_mentioned <arquivo>: 0 se algum nome de RALPH_ISOLATE aparece nele.
isolate_mentioned() {
  local name names
  read -ra names <<< "$ISOLATE_LIST"
  for name in "${names[@]}"; do
    grep -qsF -- "$name" "$1" && return 0
  done
  return 1
}

require_jq_for_isolation() {
  command -v jq &> /dev/null && return 0
  fail "Hooks a isolar ($ISOLATE_LIST) em $1, mas sem jq nao da para isola-los das sessoes."
  fail "Instale o jq, ou rode com RALPH_HOOK_ISOLATION=0 (as sessoes recebem o contexto deles; no ai-memory, seus handoffs)."
  exit 1
}

isolation_read_failed() {
  fail "Nao consegui ler $1 para isolar os hooks ($ISOLATE_LIST)."
  fail "Corrija o arquivo, ou rode com RALPH_HOOK_ISOLATION=0."
  exit 1
}

isolate_claude_hooks() {
  local settings_file="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"
  isolate_mentioned "$settings_file" || return 0
  require_jq_for_isolation "$settings_file"

  # O nome pode estar fora dos hooks e do plugin (statusLine, env...): so isola
  # se algum handler de hook casa com um nome ou se o plugin dele esta ligado.
  local out rc=0
  out=$(jq -c --arg names "$ISOLATE_LIST" "$ISOLATE_JQ_DEFS"'
    if ([(.hooks // {})[][] | .hooks[]? | select(isolated_hook)] | length) == 0
       and ([(.enabledPlugins // {}) | to_entries[] | select(isolated_plugin and .value == true)]
            | length) == 0
    then empty
    else
      (if .hooks then .hooks |= (with_entries(.value |= (
          map(.hooks |= map(select(isolated_hook | not)))
          | map(select(.hooks | length > 0))))
        | with_entries(select(.value | length > 0))) else . end)
      | (if .enabledPlugins then .enabledPlugins |= with_entries(
          if isolated_plugin then .value = false else . end) else . end)
    end' "$settings_file") || rc=$?
  [ "$rc" -eq 0 ] || isolation_read_failed "$settings_file"
  [ -n "$out" ] || return 0

  ISOLATION_SETTINGS_FILE=$(mktemp "${TMPDIR:-/tmp}/ralph-settings.XXXXXX")
  trap 'cleanup_run; cleanup_snapshot' EXIT
  printf '%s\n' "$out" > "$ISOLATION_SETTINGS_FILE"
  ENGINE_ISOLATION_ARGS=(--setting-sources project,local --settings "$ISOLATION_SETTINGS_FILE")
  log "Hooks isolados das sessoes do ralph [$ISOLATE_LIST] ($settings_file)"
}

isolate_codex_hooks() {
  local codex_home="${CODEX_HOME:-$HOME/.codex}"
  local hooks_file="$codex_home/hooks.json" config_file="$codex_home/config.toml"
  local hooks="" plugins="" rc=0 sources="" key name names

  if isolate_mentioned "$hooks_file"; then
    require_jq_for_isolation "$hooks_file"
    hooks=$(jq -r --arg src "$hooks_file" --arg names "$ISOLATE_LIST" "$ISOLATE_JQ_DEFS"'
      [ (.hooks // {}) | to_entries[] | .key as $ev
        | ($ev | gsub("(?<a>[a-z0-9])(?<b>[A-Z])"; "\(.a)_\(.b)") | ascii_downcase) as $event
        | .value | to_entries[] | .key as $group
        | .value.hooks // [] | to_entries[]
        | select(.value | isolated_hook)
        | "\"\($src):\($event):\($group):\(.key)\"={enabled=false}" ]
      | if length == 0 then "" else "hooks.state={" + join(",") + "}" end' "$hooks_file") || rc=$?
    [ "$rc" -eq 0 ] || isolation_read_failed "$hooks_file"
  fi

  # O codex grava cada plugin instalado como [plugins."<nome>@<marketplace>"].
  # Desliga o plugin inteiro, nao handler a handler: a chave dos hooks dele
  # depende do layout do hooks.json do plugin, que muda de versao em versao.
  # Comparacao literal de prefixo: nome nenhum vira regex.
  if [ -f "$config_file" ]; then
    read -ra names <<< "$ISOLATE_LIST"
    while IFS= read -r key; do
      for name in "${names[@]}"; do
        if [[ "$key" == "$name@"* ]]; then
          plugins="${plugins:+$plugins,}\"$key\"={enabled=false}"
          break
        fi
      done
    done < <(sed -nE 's/^\[plugins\."([^"]+)"\][[:space:]]*$/\1/p' "$config_file")
  fi

  if [ -n "$hooks" ]; then
    ENGINE_ISOLATION_ARGS+=(-c "$hooks")
    sources="$hooks_file"
  fi
  if [ -n "$plugins" ]; then
    ENGINE_ISOLATION_ARGS+=(-c "plugins={$plugins}")
    sources="${sources:+$sources, }plugin em $config_file"
  fi
  [ -n "$sources" ] || return 0
  log "Hooks isolados das sessoes do ralph [$ISOLATE_LIST] ($sources)"
}

cleanup_run() {
  [ -z "$ISOLATION_SETTINGS_FILE" ] || rm -f "$ISOLATION_SETTINGS_FILE"
}

# Por ultimo em todo trap de EXIT: telemetry_finish ainda roda o telemetry.py
# de dentro da copia.
cleanup_snapshot() {
  [ -z "${RALPH_SNAPSHOT_DIR:-}" ] || rm -rf "$RALPH_SNAPSHOT_DIR"
}

# Memoria nativa do codex (features.memories): com ela ligada na config do
# usuario, cada sessao do ralph le o historico de sessoes anteriores — num run
# real, as fases e o verificador faziam grep num MEMORY.md de 60 KB com o
# resumo das fases passadas. Quebra a sessao fria pelo mesmo motivo do handoff
# do ai-memory, e as sessoes do ralph ainda poluem a memoria do uso interativo.
# Vai junto das flags de isolamento: smoke, impl e gate 3 recebem.
resolve_engine_memory() {
  [[ "$ENGINE" == "codex" ]] || return 0
  ENGINE_ISOLATION_ARGS+=(-c features.memories=false)
}

# doc_containment <candidato> <arquivo>...: % das linhas do candidato (sem
# espaco nas pontas, linhas com 4+ caracteres) que aparecem nos arquivos. Ha
# ferramenta de framework que copia o diretorio de diretrizes do time inteiro
# para dentro do AGENTS.md e do CLAUDE.md: num run real, 244 de 244 linhas. Arquivos so citados ficam abaixo de 45%.
doc_containment() {
  awk -v cand="$1" '
    function norm(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); gsub(/[ \t]+/, " ", s); return s }
    FILENAME != cand { l = norm($0); if (length(l) >= 4) have[l] = 1; next }
    { l = norm($0); if (length(l) < 4) next; total++; if (l in have) hit++ }
    END { print (total ? int(100 * hit / total) : 0) }' "${@:2}" "$1" 2> /dev/null || echo 0
}

# Releitura de instrucoes: o problema que mais voltou. Primeiro foram os docs do
# plano (o prompt mandava ler; resolvido com o recorte da fase). Depois, num run real,
# o preambulo dizia "LEIA AGENTS.md", e 19 de 26 sessoes de implementacao leram o
# arquivo que o Codex ja injeta em toda sessao, mais o .ai/guidelines que o
# proprio AGENTS.md manda ler e que ja esta copiado dentro dele: 11,5% do input
# do run. Aqui o ralph descobre o que ja esta no contexto, o prompt diz isso, o
# reread-guard bloqueia a leitura e o relatorio conta o que escapou.
#
# O que cada engine carrega sozinha:
#   codex:  AGENTS.md da raiz, ate project_doc_max_bytes (default 32 KiB). Acima
#           disso o Codex corta o fim em silencio, so com um aviso no log; o
#           ralph passa -c project_doc_max_bytes com folga para as sessoes dele.
#   claude: CLAUDE.md (raiz e .claude/) e os arquivos que ele importa com @caminho.
# Mais os arquivos citados neles cujo conteudo ja esta la dentro (doc_containment
# >= 90%).
resolve_instruction_docs() {
  local loaded=() f imp base size budget need cand pct via other
  LOADED_DOCS=""
  UNLOADED_DOCS=""

  if [[ "$ENGINE" == "codex" ]]; then
    if [ -f AGENTS.md ]; then
      loaded+=(AGENTS.md)
      size=$(wc -c < AGENTS.md | tr -d ' ')
      [ -f "${CODEX_HOME:-$HOME/.codex}/AGENTS.md" ] \
        && size=$((size + $(wc -c < "${CODEX_HOME:-$HOME/.codex}/AGENTS.md" | tr -d ' ')))
      budget=$(sed -nE 's/^project_doc_max_bytes[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' \
        "${CODEX_HOME:-$HOME/.codex}/config.toml" 2> /dev/null | head -n 1 || true)
      budget=${budget:-32768}
      if [ "$size" -gt "$budget" ]; then
        need=$(( (size / 4096 + 2) * 4096 ))
        ENGINE_ISOLATION_ARGS+=(-c "project_doc_max_bytes=$need")
        warn "AGENTS.md com $((size / 1024)) KiB passa do limite do Codex ($((budget / 1024)) KiB, project_doc_max_bytes): o Codex cortaria o fim do arquivo. As sessoes do ralph recebem project_doc_max_bytes=$need."
      fi
    fi
    other=CLAUDE.md
  else
    for f in CLAUDE.md .claude/CLAUDE.md; do
      [ -f "$f" ] && loaded+=("$f")
    done
    for f in ${loaded[@]+"${loaded[@]}"}; do
      base=$(dirname "$f")
      while IFS= read -r imp; do
        [ -n "$imp" ] || continue
        imp="$base/$imp"
        imp="${imp#./}"
        [ -f "$imp" ] && [[ " ${loaded[*]} " != *" $imp "* ]] && loaded+=("$imp")
      done < <(grep -oE '(^|[[:space:]])@[A-Za-z0-9_][A-Za-z0-9_./-]*' "$f" 2> /dev/null \
        | sed -E 's/^[[:space:]]*@//' | sort -u)
    done
    other=AGENTS.md
  fi

  for f in ${loaded[@]+"${loaded[@]}"}; do
    LOADED_DOCS="${LOADED_DOCS}${f}"$'\t'$'\n'
  done

  if [ ${#loaded[@]} -eq 0 ]; then
    [ -f "$other" ] && UNLOADED_DOCS="$other"
    return 0
  fi

  via=$(printf '%s, ' "${loaded[@]}"); via="${via%, }"
  while IFS= read -r cand; do
    cand="${cand#./}"
    [ -f "$cand" ] && [ -s "$cand" ] || continue
    [[ " ${loaded[*]} " == *" $cand "* ]] && continue
    case "$LOADED_DOCS" in *"$cand"$'\t'*) continue ;; esac
    pct=$(doc_containment "$cand" "${loaded[@]}")
    [ "$pct" -ge 90 ] && LOADED_DOCS="${LOADED_DOCS}${cand}"$'\t'"${via}"$'\n'
  done < <({ grep -ohE '[A-Za-z0-9_.][A-Za-z0-9_./-]*\.(md|mdc|txt)' "${loaded[@]}" 2> /dev/null; echo "$other"; } \
    | awk '!seen[$0]++' | head -n 200)

  local summary
  summary=$(printf '%s' "$LOADED_DOCS" | awk -F'\t' 'NF { printf "%s%s%s", (n++ ? ", " : ""), $1, ($2 != "" ? " (espelhado em " $2 ")" : "") }')
  log "Instrucoes ja no contexto das sessoes ($ENGINE): $summary"

  if [ "$REREAD_GUARD" != "0" ]; then
    # Em logs/, nao em state/: o split de um plano novo apaga o state/.
    mkdir -p "$LOG_DIR"
    REREAD_LOG="$PWD/$LOG_DIR/reread-blocked.tsv"
    : > "$REREAD_LOG"
    export RALPH_LOADED_DOCS="$LOADED_DOCS" RALPH_REREAD_LOG="$REREAD_LOG"
  fi
}

# Bloqueios do reread-guard gravados depois da linha <n> do log (uma sessao).
reread_blocked_since() {
  [ -n "$REREAD_LOG" ] && [ -f "$REREAD_LOG" ] || { echo 0; return; }
  awk -v from="$1" 'NR > from' "$REREAD_LOG" | wc -l | tr -d ' '
}

reread_log_lines() {
  [ -n "$REREAD_LOG" ] && [ -f "$REREAD_LOG" ] || { echo 0; return; }
  wc -l < "$REREAD_LOG" | tr -d ' '
}

# Releituras que passaram (codex): blocos `exec` do transcript que leram um
# arquivo de LOADED_DOCS e rodaram (" succeeded in"). Pega o que o reread-guard
# nao viu — hook que falhou, comando que ele nao reconhece.
session_slipped_rereads() {
  local log_file="$1" alts
  [[ "$ENGINE" == "codex" ]] && [ -n "$LOADED_DOCS" ] && [ -f "$log_file" ] || { echo 0; return; }
  alts=$(printf '%s' "$LOADED_DOCS" | awk -F'\t' 'NF { p = $1; gsub(/[.]/, "[.]", p); printf "%s%s", (n++ ? "|" : ""), p }')
  awk '
    $0 == "exec" { inblk = 1; cmd = ""; next }
    inblk && /^ (succeeded|exited|failed|declined)/ { if ($1 == "succeeded") print cmd; inblk = 0; next }
    inblk { cmd = cmd " ; " $0 }' "$log_file" \
    | grep -cE "(^|[;&|[:space:]'\"])(cat|bat|batcat|less|more|head|tail|nl|sed -n)[^;&|]*[[:space:]'\"/](\./)?(${alts})([[:space:]'\";]|$)" || true
}

# Hooks que o Codex nao rodou nesta sessao. O codex exec imprime "hook: <evento>
# Failed" e nada mais: num run real, depois que o plugin foi atualizado no meio do
# run, os hooks do mktux falharam em toda sessao das fases 7 a 11 (sem os
# guards e o formatador do perfil, sem tokens) e ninguem viu.
session_hook_failures() {
  [[ "$ENGINE" == "codex" ]] && [ -f "$1" ] || { echo 0; return; }
  grep -cE '^hook: [A-Za-z]+ Failed$' "$1" || true
}

hook_failure_advice() {
  echo "      Sem os hooks do mktux a sessao roda sem a trava de releitura, sem os hooks do perfil (guards, formatador) e sem o registro de tokens."
  echo "      Causa comum: o plugin foi atualizado ou instalado (o codex invalida a confianca nos hooks a cada versao, mesmo sem mudanca neles) e o codex exec nao roda hook sem confianca."
  echo "      Abra o codex no terminal, revise e aprove os hooks (\"Trust all and continue\"), e rode de novo."
}

# Depois de cada sessao: hooks que falharam e releituras (bloqueadas e que passaram).
session_health() {
  local log_file="$1" mode="$2" reread_from="$3" n blocked slipped
  n=$(session_hook_failures "$log_file")
  if [ "$n" -gt 0 ]; then
    HOOK_FAIL_SESSIONS=$((HOOK_FAIL_SESSIONS + 1))
    HOOK_FAIL_TOTAL=$((HOOK_FAIL_TOTAL + n))
    warn "$n hook(s) falharam nesta sessao ($mode): o $ENGINE nao os executou."
    [ "$HOOK_FAIL_SESSIONS" -eq 1 ] && hook_failure_advice | while IFS= read -r l; do warn "$l"; done
  fi
  blocked=$(reread_blocked_since "$reread_from")
  slipped=$(session_slipped_rereads "$log_file")
  REREAD_BLOCKED_TOTAL=$((REREAD_BLOCKED_TOTAL + blocked))
  REREAD_SLIPPED_TOTAL=$((REREAD_SLIPPED_TOTAL + slipped))
  [ "$blocked" -gt 0 ] && log "reread-guard: $blocked releitura(s) de instrucoes bloqueada(s) nesta sessao ($mode)"
  [ "$slipped" -gt 0 ] && warn "$slipped releitura(s) de instrucoes que ja estavam no contexto passaram nesta sessao ($mode)"
  return 0
}

# Pagina da wiki por fase: ralph/<feature>/phase-NN.md. A feature e a pasta do
# input (docs/features/<slug>/project-phases.md -> <slug>).
memory_feature_slug() {
  local slug
  slug=$(basename "$(cd "$(dirname "$INPUT_FILE")" && pwd)" | tr '[:upper:]' '[:lower:]' \
    | tr -cs 'a-z0-9-' '-' | sed 's/^-*//; s/-*$//')
  printf '%s\n' "${slug:-projeto}"
}

# Decide UMA vez se o run grava memoria, e onde. RALPH_MEMORY_CMD ganha do
# ai-memory e nao tem como ser conferido antes: a falha dele aparece por fase.
# No ai-memory, sem o binario e silencioso (quem nao usa ai-memory nao precisa
# de aviso a cada run); binario presente com o servidor fora do ar e aviso
# alto — cada fase falharia a gravacao em silencio.
resolve_memory() {
  if [ -n "${RALPH_MEM0:-}${RALPH_MEM0_USER:-}" ]; then
    warn "RALPH_MEM0/RALPH_MEM0_USER foram removidas: a memoria agora e o ai-memory (RALPH_MEMORY)."
  fi

  [ "$MEMORY_ENABLED" = "1" ] || return 0

  if [ -n "$MEMORY_CMD" ]; then
    log "Memoria por fase: RALPH_MEMORY_CMD, paginas ralph/$(memory_feature_slug)/phase-NN.md"
    return 0
  fi

  if ! command -v "$MEMORY_BIN" &> /dev/null; then
    log "ai-memory nao encontrado — pagina por fase desligada (fora do PATH? defina RALPH_MEMORY_BIN)"
    MEMORY_ENABLED=0
    return 0
  fi
  if ! "$MEMORY_BIN" status < /dev/null > /dev/null 2>&1; then
    warn "Servidor do ai-memory fora do ar ('$MEMORY_BIN status' falhou) — pagina por fase desligada neste run."
    MEMORY_ENABLED=0
    return 0
  fi
  log "Memoria por fase: ai-memory, paginas ralph/$(memory_feature_slug)/phase-NN.md"
}

# IDs que o codex oferece a esta conta, separados por virgula; $1 fica de fora.
# Vazio sem jq ou sem o models_cache.json.
codex_listed_models() {
  local cache="${CODEX_HOME:-$HOME/.codex}/models_cache.json"
  command -v jq > /dev/null 2>&1 && [ -r "$cache" ] || return 0
  jq -r --arg skip "${1:-}" '[.models[]? | select(.visibility == "list") | .slug
    | select(. != $skip)] | join(", ")' "$cache" 2> /dev/null || true
}

# Dica para quando o codex recusa o modelo no smoke test. A mensagem dele
# engana: "not supported when using Codex with a ChatGPT account" aparece tanto
# para o nome de exibicao (GPT-6.2-Sol) no lugar do ID (gpt-6.2-sol) quanto para
# um modelo que a versao instalada do codex ainda nao recebe (o servidor so
# lista modelo novo para cliente novo). O models_cache.json gravado pelo proprio
# codex mostra qual dos dois e: tem os IDs, os nomes de exibicao e a versao do
# cliente que buscou a lista.
# A comparacao e por tokens ("gpt-sol-6.2", "GPT 6.2 Sol" -> 2 6 gpt sol): pega
# caixa, espaco e ordem trocada sem confundir gpt-6-sol com gpt-6.2-sol.
codex_model_hint() {
  local out="$1" asked cache match listed cache_ver cli_ver fix
  asked=$(printf '%s\n' "$out" | sed -n 's/.*Model metadata for `\([^`]*\)` not found.*/\1/p' | head -n 1)
  if [ -z "$asked" ]; then
    printf '%s\n' "$out" | grep -q 'model is not supported' || return 0
    asked="$MODEL"
  fi
  [ -n "$asked" ] || return 0

  cache="${CODEX_HOME:-$HOME/.codex}/models_cache.json"
  if ! command -v jq > /dev/null 2>&1 || [ ! -r "$cache" ]; then
    warn "Dica: o codex nao reconheceu o modelo '$asked'. O --model espera o ID (minusculo, com hifens), nao o nome de exibicao; os IDs aparecem no /model do codex."
    return 0
  fi

  match=$(jq -r --arg m "$asked" '
    def toks: ascii_downcase | [scan("[a-z]+|[0-9]+")] | sort;
    ($m | toks) as $want
    | [.models[]? | select(((.slug // "") | toks) == $want
        or ((.display_name // "") | toks) == $want) | .slug][0] // empty' "$cache" 2> /dev/null) || match=""
  listed=$(codex_listed_models)
  cache_ver=$(jq -r '.client_version // empty' "$cache" 2> /dev/null) || cache_ver=""
  cli_ver=$(codex --version < /dev/null 2> /dev/null | awk 'NR == 1 { print $NF }') || cli_ver=""

  if [ -n "$MODEL" ]; then fix="Rode de novo com --model $match."; else fix="Ajuste o model no config.toml do codex para \"$match\"."; fi

  if [ -n "$match" ] && [ "$match" != "$asked" ]; then
    warn "Dica: o ID do modelo e '$match' ('$asked' nao e um ID que o codex aceite). $fix"
  elif [ -n "$match" ]; then
    warn "Dica: '$asked' esta na lista de modelos do codex, mas foi recusado: confira se o plano da conta da acesso a ele."
    if [ -n "$cache_ver" ] && [ -n "$cli_ver" ] && [ "$cache_ver" != "$cli_ver" ]; then
      warn "      A lista em $cache foi buscada pelo codex $cache_ver; o instalado e o $cli_ver."
    fi
  else
    warn "Dica: '$asked' nao esta entre os modelos que esta conta recebe no codex ${cache_ver:-instalado}: ${listed:-lista vazia}."
    warn "      Modelo lancado depois dessa versao so aparece atualizando o codex${cli_ver:+ (instalado: $cli_ver)}."
  fi
}

# Chama a engine uma vez com as flags reais e um prompt trivial, antes do loop.
# Pega o que a validacao estatica nao pega: modelo inexistente, effort nao
# suportado POR AQUELE modelo, auth expirada, quota zerada. Sem isso o erro so
# aparece na fase 1, ja com o split feito e o progresso em jogo.
engine_smoke_test() {
  local out rc=0

  log "Validando comando da engine (smoke test)..."

  if [[ "$ENGINE" == "codex" ]]; then
    out=$(echo 'Responda apenas: OK' | codex exec ${ENGINE_IMPL_ARGS[@]+"${ENGINE_IMPL_ARGS[@]}"} \
      ${ENGINE_ISOLATION_ARGS[@]+"${ENGINE_ISOLATION_ARGS[@]}"} \
      --color never --sandbox read-only - 2>&1) || rc=$?
  else
    # Pela stdin, o mesmo caminho das sessoes do loop (run_engine).
    out=$(echo 'Responda apenas: OK' | env -u CLAUDECODE claude ${ENGINE_IMPL_ARGS[@]+"${ENGINE_IMPL_ARGS[@]}"} \
      ${ENGINE_ISOLATION_ARGS[@]+"${ENGINE_ISOLATION_ARGS[@]}"} \
      -p --output-format text 2>&1) || rc=$?
  fi

  if [ $rc -ne 0 ]; then
    fail "$ENGINE rejeitou o comando (exit $rc). Nada foi executado. Saida:"
    echo "$out" | tail -n 15 | sed 's/^/    /'
    [[ "$ENGINE" == "codex" ]] && codex_model_hint "$out"
    exit 1
  fi

  # Claude nao falha com effort invalido: avisa e usa o default, saindo com 0.
  # Sem esta checagem o loop inteiro rodaria no effort errado achando que passou.
  if echo "$out" | grep -qi 'unknown --effort value'; then
    fail "$ENGINE nao aceitou o effort '$EFFORT' e cairia no default. Saida:"
    echo "$out" | grep -i 'unknown --effort value' | head -n 1 | sed 's/^/    /'
    exit 1
  fi

  # O smoke roda com os mesmos hooks das fases. Hook que falha aqui falha em
  # toda sessao do run; melhor saber antes da fase 1 do que pelo relatorio.
  local hook_fails=0
  if [[ "$ENGINE" == "codex" ]]; then
    hook_fails=$(printf '%s\n' "$out" | grep -cE '^hook: [A-Za-z]+ Failed$' || true)
  fi
  if [ "$hook_fails" -gt 0 ]; then
    warn "Smoke test: $hook_fails hook(s) falharam na sessao de teste — o codex nao os executou, e vai ser assim em toda fase."
    hook_failure_advice | while IFS= read -r l; do warn "$l"; done
  fi

  success "Smoke test OK"
}

preflight_checks() {
  if [[ "$ENGINE" != "codex" && "$ENGINE" != "claude" ]]; then
    fail "Engine invalida: $ENGINE. Use 'codex' ou 'claude'."
    exit 1
  fi

  # Lista estatica so pega erro de digitacao cedo; quem da a palavra final e a
  # propria engine no smoke test (um modelo pode nao suportar todos os niveis).
  local valid_efforts
  if [[ "$ENGINE" == "codex" ]]; then
    valid_efforts="low medium high xhigh max ultra"
  else
    valid_efforts="low medium high xhigh max"
  fi

  if [ -n "$EFFORT" ] && [[ " $valid_efforts " != *" $EFFORT "* ]]; then
    fail "Effort invalido para $ENGINE: '$EFFORT'. Use: ${valid_efforts// / | }"
    exit 1
  fi

  ENGINE_IMPL_ARGS=()
  if [ -n "$MODEL" ]; then
    ENGINE_IMPL_ARGS+=(--model "$MODEL")
  fi
  if [ -n "$EFFORT" ]; then
    if [[ "$ENGINE" == "codex" ]]; then
      ENGINE_IMPL_ARGS+=(-c "model_reasoning_effort=$EFFORT")
    else
      ENGINE_IMPL_ARGS+=(--effort "$EFFORT")
    fi
  fi

  if ! [[ "$FROM_PHASE" =~ ^[0-9]+$ ]]; then
    fail "Valor invalido para --from: '$FROM_PHASE'. Use um numero inteiro (ex: --from 5)."
    exit 1
  fi

  if ! [[ "$TO_PHASE" =~ ^[0-9]+$ ]]; then
    fail "Valor invalido para --to: '$TO_PHASE'. Use um numero inteiro (ex: --to 8)."
    exit 1
  fi
  if [ "$TO_PHASE" -gt 0 ] && [ "$TO_PHASE" -lt "$FROM_PHASE" ]; then
    fail "--to $TO_PHASE vem antes de --from $FROM_PHASE: nenhuma fase na faixa."
    exit 1
  fi

  if [ "$AUDIT_FULL" -eq 1 ] && [ "$AUDIT" -eq 0 ]; then
    fail "--full so existe no modo auditoria (ralph --audit --full)."
    exit 1
  fi

  if ! [[ "$MAX_CYCLES" =~ ^[0-9]+$ ]] || [ "$MAX_CYCLES" -lt 1 ]; then
    fail "Valor invalido para --max-cycles: '$MAX_CYCLES'. Use um inteiro >= 1."
    exit 1
  fi

  if ! [[ "$SESSION_TIMEOUT" =~ ^[0-9]+$ ]]; then
    fail "Valor invalido para RALPH_SESSION_TIMEOUT: '$SESSION_TIMEOUT'. Use segundos (0 desliga)."
    exit 1
  fi

  if ! [[ "$MAX_TRANSIENT_RETRIES" =~ ^[0-9]+$ ]]; then
    fail "Valor invalido para RALPH_MAX_TRANSIENT_RETRIES: '$MAX_TRANSIENT_RETRIES'. Use um inteiro >= 0."
    exit 1
  fi

  if ! [[ "$TRANSIENT_BACKOFF" =~ ^[0-9]+$ ]]; then
    fail "Valor invalido para RALPH_TRANSIENT_BACKOFF: '$TRANSIENT_BACKOFF'. Use segundos."
    exit 1
  fi

  case "$VERIFY_MODE" in
    auto|always|off) ;;
    *)
      fail "Valor invalido para RALPH_VERIFY: '$VERIFY_MODE'. Use auto, always ou off."
      exit 1
      ;;
  esac

  # Verificacao e leitura + checklist: nao precisa do modelo de implementacao.
  # No codex nao ha default seguro de modelo barato — so aplica se pedido.
  # O verificador le codigo e preenche um checklist: nao precisa do modelo de
  # implementacao. Sem um default barato por engine, o gate 3 rodaria no modelo
  # (e no effort) do config global — uma sessao cara por fase.
  # Na auditoria o verificador julga se o codigo e vulneravel — mais dificil
  # que conferir uma task: sonnet no claude, esforco medio no codex. O
  # FIXES.md da triagem (SEC_FIXES) leva o mesmo verificador: julga se o teste
  # de regressao repete o ataque do PoC.
  # No codex o default era o gpt-6-luna: num run real ele reprovou 3 ciclos de
  # uma fase com a suite verde e o codigo certo, cada vez por uma falta
  # diferente que nao existia. No mesmo prompt ele reprovou 3 de 4 vezes (com
  # esforco baixo ou medio) e o gpt-6.2-sol com esforco baixo, 0 de 8; com dois
  # defeitos plantados, o gpt-6.2-sol apontou os dois, e so eles, em 3 de 3.
  if [ -n "${RALPH_VERIFY_MODEL:-}" ]; then
    VERIFY_MODEL="$RALPH_VERIFY_MODEL"
  elif [[ "$ENGINE" == "claude" ]]; then
    if [ "$AUDIT" -eq 1 ] || [ "$SEC_FIXES" -eq 1 ]; then VERIFY_MODEL="sonnet"; else VERIFY_MODEL="haiku"; fi
  else
    VERIFY_MODEL="gpt-6.2-sol"
  fi

  # No codex o effort vem do ~/.codex/config.toml quando nao passamos flag —
  # tipicamente xhigh, desperdicio para leitura + checklist. No claude o haiku
  # ja e barato o bastante; so aplica se pedido explicitamente.
  if [ -n "${RALPH_VERIFY_EFFORT:-}" ]; then
    VERIFY_EFFORT="$RALPH_VERIFY_EFFORT"
  elif [[ "$ENGINE" == "codex" ]]; then
    if [ "$AUDIT" -eq 1 ] || [ "$SEC_FIXES" -eq 1 ]; then VERIFY_EFFORT="medium"; else VERIFY_EFFORT="low"; fi
  fi

  ENGINE_VERIFY_ARGS=()
  if [ -n "$VERIFY_MODEL" ]; then
    ENGINE_VERIFY_ARGS+=(--model "$VERIFY_MODEL")
  fi
  # Plano B: o modelo de implementacao acabou de rodar a fase, entao esta de pe.
  # Sem --model, o default da engine.
  ENGINE_VERIFY_FALLBACK_ARGS=()
  VERIFY_FALLBACK_MODEL="${MODEL:-default da engine}"
  if [ -n "$MODEL" ]; then
    ENGINE_VERIFY_FALLBACK_ARGS+=(--model "$MODEL")
  fi
  if [ -n "$VERIFY_EFFORT" ]; then
    if [[ "$ENGINE" == "codex" ]]; then
      ENGINE_VERIFY_ARGS+=(-c "model_reasoning_effort=$VERIFY_EFFORT")
      ENGINE_VERIFY_FALLBACK_ARGS+=(-c "model_reasoning_effort=$VERIFY_EFFORT")
    else
      ENGINE_VERIFY_ARGS+=(--effort "$VERIFY_EFFORT")
      ENGINE_VERIFY_FALLBACK_ARGS+=(--effort "$VERIFY_EFFORT")
    fi
  fi
  # Recurso: exatamente o modelo e o effort da implementacao. Sem --effort, o
  # default da engine — o mesmo que a sessao de implementacao recebeu.
  ENGINE_VERIFY_APPEAL_ARGS=()
  if [ -n "$MODEL" ]; then
    ENGINE_VERIFY_APPEAL_ARGS+=(--model "$MODEL")
  fi
  if [ -n "$EFFORT" ]; then
    if [[ "$ENGINE" == "codex" ]]; then
      ENGINE_VERIFY_APPEAL_ARGS+=(-c "model_reasoning_effort=$EFFORT")
    else
      ENGINE_VERIFY_APPEAL_ARGS+=(--effort "$EFFORT")
    fi
  fi

  if ! command -v "$ENGINE" &> /dev/null; then
    if [[ "$ENGINE" == "codex" ]]; then
      fail "codex CLI nao encontrado. Instale com: npm install -g @openai/codex"
    else
      fail "Claude Code CLI nao encontrado. Instale com: npm install -g @anthropic-ai/claude-code"
    fi
    exit 1
  fi

  if ! git rev-parse --is-inside-work-tree &> /dev/null 2>&1; then
    fail "Requer um repositorio git."
    exit 1
  fi

  resolve_input_file

  if [ ! -f "$INPUT_FILE" ]; then
    fail "Arquivo nao encontrado: $INPUT_FILE"
    exit 1
  fi

  validate_input_format
  exclude_run_dirs

  # Arvore limpa: 'git add -A' da primeira fase engoliria trabalho nao
  # commitado. Na auditoria, o que se audita e o codigo em HEAD.
  if [ -n "$(git status --porcelain)" ]; then
    if [ "$AUDIT" -eq 1 ]; then
      fail "Arvore de trabalho suja. A auditoria julga o codigo em HEAD e confere que a"
      fail "analise nao mexeu no projeto. Commite ou stashe antes de rodar:"
    else
      fail "Arvore de trabalho suja. ralph commita por fase e engoliria suas mudancas."
      fail "Commite ou stashe antes de rodar:"
    fi
    git status --short | sed 's/^/    /'
    exit 1
  fi

  # Auditoria nao roda suite de testes (gate 2 = PoCs no sandbox): so o perfil,
  # que acrescenta as notas do stack ao checklist por tag.
  if [ "$AUDIT" -eq 1 ]; then
    resolve_profile
  else
    resolve_test_cmd
  fi
  resolve_hook_isolation
  resolve_engine_memory
  resolve_instruction_docs
  resolve_memory

  success "Pre-checks OK (engine: $ENGINE, input: $INPUT_FILE, model: ${MODEL:-default}, effort: ${EFFORT:-default})"

  if [ "$SKIP_SMOKE" -eq 1 ]; then
    warn "Smoke test pulado (--no-smoke / RALPH_SMOKE=0)"
  else
    engine_smoke_test
  fi

  # Depois do smoke: o `up` do sandbox e a auditoria de dependencias demoram,
  # e nao valem nada se a engine nao responde.
  if [ "$AUDIT" -eq 1 ]; then
    preflight_security
  fi
}

# ---------------------------------------------------------------------------
# Split + progresso
# ---------------------------------------------------------------------------

manifest_entries() { grep -v '^#' "$MANIFEST" || true; }

split_phases() {
  log "Quebrando $INPUT_FILE em fases..."

  local new_stamp old_stamp="" progress_backup=""
  new_stamp="$(basename "$INPUT_FILE")@sha256:$(sha256sum "$INPUT_FILE" | cut -c1-12)"

  if [ -f "$MANIFEST" ]; then
    old_stamp=$(sed -n '1s/^# stamp: //p' "$MANIFEST")
  fi
  if [ -f "$PROGRESS_FILE" ]; then
    progress_backup=$(cat "$PROGRESS_FILE")
  fi

  # Apaga so o que este split regenera. `rm -rf .phases` levava junto os logs —
  # exatamente a evidencia que a mensagem de falha manda conferir, e o caminho
  # para conferir passa por re-rodar o ralph, que passa por aqui: voce perdia o
  # log no ato de ir busca-lo.
  rm -f "$PHASES_DIR"/*.md "$MANIFEST" "$PROGRESS_FILE"
  rm -rf "$PROMPT_DIR" "$STATE_DIR"
  mkdir -p "$PHASES_DIR" "$LOG_DIR" "$PROMPT_DIR" "$STATE_DIR"

  # Progresso sobrevive entre execucoes, mas so vale para o MESMO input.
  if [ -n "$progress_backup" ]; then
    if [ -n "$old_stamp" ] && [ "$old_stamp" = "$new_stamp" ]; then
      printf '%s\n' "$progress_backup" > "$PROGRESS_FILE"
      log "Progresso anterior preservado (input inalterado)"
    else
      warn "O documento de fases mudou desde a ultima execucao — progresso zerado."
      warn "Fases marcadas como feitas pertenciam a outro plano."
    fi
  fi

  echo "# stamp: $new_stamp" > "$MANIFEST"

  local current_file=""
  local phase_count=0

  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^##[[:space:]]+Phase[[:space:]]+([0-9]+):[[:space:]]*(.*)$ ]]; then
      phase_count=$((phase_count + 1))

      local phase_num="${BASH_REMATCH[1]}"
      local phase_title="${BASH_REMATCH[2]}"
      phase_title="$(echo "$phase_title" | sed 's/[[:space:]]*$//')"

      local slug
      slug=$(printf 'phase-%02d' "$phase_num")

      current_file="$PHASES_DIR/${slug}.md"
      echo "$line" > "$current_file"
      echo "${slug}.md|${phase_num}|${phase_title}" >> "$MANIFEST"
      continue
    fi

    # Heading nivel 2 que nao e "## Phase N:" (ex: "## Open Questions"):
    # encerra a captura para nao vazar a secao para a ultima fase.
    if [[ "$line" =~ ^##[[:space:]] ]]; then
      current_file=""
      continue
    fi

    if [ -n "$current_file" ]; then
      echo "$line" >> "$current_file"
    fi
  done < "$INPUT_FILE"

  success "$phase_count fases extraidas"
}

is_phase_done() {
  local phase_file="$1"
  [ -f "$PROGRESS_FILE" ] && grep -qxF "$phase_file" "$PROGRESS_FILE"
}

mark_phase_done() {
  echo "$1" >> "$PROGRESS_FILE"
}

# --from N tambem limpa do progresso as fases >= N (re-rodar de proposito).
apply_from_override() {
  [ "$FROM_PHASE" -gt 1 ] || return 0
  [ -f "$PROGRESS_FILE" ] || return 0

  local kept="" file num _rest
  while IFS='|' read -r file num _rest; do
    if [ "$num" -lt "$FROM_PHASE" ] && grep -qxF "$file" "$PROGRESS_FILE"; then
      kept+="$file"$'\n'
    fi
  done < <(manifest_entries)

  printf '%s' "$kept" > "$PROGRESS_FILE"
  log "--from $FROM_PHASE: progresso das fases >= $FROM_PHASE limpo"
}

# ---------------------------------------------------------------------------
# Estado do run (.phases/state/run.tsv)
# ---------------------------------------------------------------------------
#
# O ralph e a unica fonte de verdade do run: o painel (ralph-watch.sh) so LE.
# Publicado sempre, com ou sem --dashboard, para que outro terminal possa
# acompanhar. Escrita atomica (tmp + mv): o painel nunca le arquivo pela metade.
#
# bash 3.2 (macOS) nao tem array associativo. Tudo aqui e array indexado por
# `seq` da fase (1..PH_TOTAL); os gates usam o indice composto seq*4+gate.

PH_TOTAL=0
TSK_N=0
CUR_SEQ=""
# Arquivo da fase em execucao: tree_signature le dele os caminhos ignorados
# que a fase cita.
CUR_PHASE_FILE=""
RUN_START=0
RUN_START_ISO=""
RUN_STATUS="starting"
WAIT_ACTIVE=0
WAIT_UNTIL=0
LOG_KIND=""
LOG_PATH=""
PH_NUM=(); PH_TITLE=(); PH_STATUS=(); PH_CYCLE=(); PH_START=(); PH_DUR=()
G_STATUS=(); G_START=(); G_DUR=()
TSK_SEQ=(); TSK_IDX=(); TSK_STATUS=(); TSK_TEXT=()

state_init() {
  local seq=0 file num title idx line

  RUN_START=$(date +%s)
  RUN_START_ISO=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  RUN_STATUS="running"

  while IFS='|' read -r file num title; do
    seq=$((seq + 1))
    PH_NUM[$seq]="$num"
    PH_TITLE[$seq]="$title"
    PH_STATUS[$seq]="pending"
    PH_CYCLE[$seq]=0
    PH_START[$seq]=0
    PH_DUR[$seq]=0
    state_reset_gates "$seq"

    # Mesmo padrao do gate 3 (`- [ ]` / `- [x]`): os indices publicados aqui sao
    # os mesmos que o verificador usa nas linhas "TASK <n>: DONE|INCOMPLETE".
    idx=0
    while IFS= read -r line; do
      idx=$((idx + 1))
      TSK_N=$((TSK_N + 1))
      TSK_SEQ[$TSK_N]="$seq"
      TSK_IDX[$TSK_N]="$idx"
      TSK_STATUS[$TSK_N]="pending"
      # (manual) nasce pendente de quem conduz: nenhum gate vai julga-la.
      case "$line" in "(manual)"*) TSK_STATUS[$TSK_N]="manual" ;; esac
      TSK_TEXT[$TSK_N]="$(printf '%s' "${line:0:200}" | tr '\t' ' ' | utf8_safe)"
    done < <(phase_task_lines "$file" | sed 's/\*\*//g')
  done < <(manifest_entries)

  PH_TOTAL=$seq
  state_publish
}

state_reset_gates() {
  local seq="$1" g gi
  for g in 0 1 2 3; do
    gi=$((seq * 4 + g))
    G_STATUS[$gi]="pend"
    G_START[$gi]=0
    G_DUR[$gi]=0
  done
}

state_publish() {
  [ "$PH_TOTAL" -gt 0 ] || return 0
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0

  local tmp="$STATE_FILE.tmp.$$" i g gi gates
  {
    printf 'META\t%s\t%s\n' \
      engine     "$ENGINE" \
      model      "${MODEL:-default}" \
      effort     "${EFFORT:-default}" \
      verify     "$VERIFY_MODE" \
      max_cycles "$MAX_CYCLES" \
      test_cmd   "${TEST_CMD:-}" \
      input      "${INPUT_FILE:-}" \
      repo       "$PWD" \
      branch     "$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')" \
      pid        "$$" \
      total      "$PH_TOTAL" \
      start      "$RUN_START" \
      start_iso  "$RUN_START_ISO" \
      updated    "$(date +%s)" \
      status     "$RUN_STATUS" \
      run_log    "$RUN_LOG" \
      dashboard  "$DASHBOARD" \
      mode       "$([ "$AUDIT" -eq 1 ] && echo audit || echo impl)"
    if [ "$AUDIT" -eq 1 ]; then
      printf 'META\t%s\t%s\n' \
        findings "${SEC_FINDINGS_META:-}" \
        reused   "${SEC_REUSED:-0}" \
        activity "${SEC_ACTIVITY:-}"
    fi

    for ((i = 1; i <= PH_TOTAL; i++)); do
      gates=""
      for g in 0 1 2 3; do
        gi=$((i * 4 + g))
        gates="${gates}${gates:+,}${g}:${G_STATUS[$gi]:-pend}:${G_DUR[$gi]:-0}"
      done
      printf 'PHASE\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$i" "${PH_NUM[$i]}" "${PH_STATUS[$i]}" "${PH_CYCLE[$i]}" \
        "${PH_START[$i]}" "${PH_DUR[$i]}" "$gates" "${PH_TITLE[$i]}"
    done

    for ((i = 1; i <= TSK_N; i++)); do
      printf 'TASK\t%s\t%s\t%s\t%s\n' \
        "${TSK_SEQ[$i]}" "${TSK_IDX[$i]}" "${TSK_STATUS[$i]}" "${TSK_TEXT[$i]}"
    done

    printf 'WAIT\t%s\t%s\t%s\t%s\n' "$WAIT_ACTIVE" "$WAIT_UNTIL" "$LIMIT_WAITS" "$MAX_LIMIT_WAITS"
    printf 'LOG\t%s\t%s\n' "${LOG_KIND:-}" "${LOG_PATH:-}"
  } > "$tmp" 2> /dev/null && mv -f "$tmp" "$STATE_FILE" 2> /dev/null || rm -f "$tmp" 2> /dev/null

  return 0
}

state_phase() {
  local seq="$1" status="$2"
  [ "$PH_TOTAL" -gt 0 ] || return 0
  PH_STATUS[$seq]="$status"
  case "$status" in
    running)
      PH_START[$seq]=$(date +%s)
      ;;
    done|failed)
      if [ "${PH_START[$seq]:-0}" -gt 0 ]; then
        PH_DUR[$seq]=$(($(date +%s) - ${PH_START[$seq]}))
      fi
      ;;
  esac
  state_publish
}

state_cycle() {
  local seq="$1" cycle="$2"
  [ "$PH_TOTAL" -gt 0 ] || return 0
  PH_CYCLE[$seq]="$cycle"
  state_reset_gates "$seq"
  state_publish
}

# state_gate <0..3> <pend|run|pass|fail|skip> — sempre na fase corrente.
state_gate() {
  local g="$1" status="$2" gi now
  [ -n "$CUR_SEQ" ] || return 0
  [ "$PH_TOTAL" -gt 0 ] || return 0

  gi=$((CUR_SEQ * 4 + g))
  now=$(date +%s)
  if [ "$status" = "run" ]; then
    G_START[$gi]=$now
    G_DUR[$gi]=0
  elif [ "${G_START[$gi]:-0}" -gt 0 ]; then
    G_DUR[$gi]=$((now - ${G_START[$gi]}))
  fi
  G_STATUS[$gi]="$status"
  state_publish
}

state_log() {
  LOG_KIND="$1"
  LOG_PATH="$2"
  state_publish
}

state_wait() {
  WAIT_ACTIVE="$1"
  WAIT_UNTIL="$2"
  state_publish
}

state_run_status() {
  RUN_STATUS="$1"
  state_publish
}

# Marca todas as tasks de uma fase de uma vez (fase concluida ou re-iniciada).
# Pendencia manual ((manual) ou NOT-CODE) nao vira "done" com o commit: o
# codigo fechou, o procedimento continua por fazer.
state_tasks_all() {
  local seq="$1" status="$2" i
  [ "$TSK_N" -gt 0 ] || return 0
  for ((i = 1; i <= TSK_N; i++)); do
    if [ "${TSK_SEQ[$i]}" = "$seq" ]; then
      if [ "$status" = "done" ] && [ "${TSK_STATUS[$i]}" = "manual" ]; then
        continue
      fi
      TSK_STATUS[$i]="$status"
    fi
  done
  state_publish
}

# Aplica o veredito do gate 3 ("<n>: DONE|INCOMPLETE" por linha) nas tasks da
# fase — a unica leitura task a task que o run produz.
state_tasks_verdicts() {
  local seq="$1" verdicts="$2" i n v
  [ "$TSK_N" -gt 0 ] || return 0

  while read -r n v; do
    [ -n "${n:-}" ] || continue
    n="${n%:}"
    for ((i = 1; i <= TSK_N; i++)); do
      if [ "${TSK_SEQ[$i]}" = "$seq" ] && [ "${TSK_IDX[$i]}" = "$n" ]; then
        case "$v" in
          DONE)     TSK_STATUS[$i]="done" ;;
          NOT-CODE) TSK_STATUS[$i]="manual" ;;
          *)        TSK_STATUS[$i]="failed" ;;
        esac
      fi
    done
  done <<< "$verdicts"

  state_publish
}

# ---------------------------------------------------------------------------
# Painel embutido (--dashboard)
# ---------------------------------------------------------------------------
#
# O ralph continua imprimindo o log linear de sempre — so que em run.log. O
# painel roda como filho, falando direto com /dev/tty. Sem TTY ou sem o script
# do painel, cai no comportamento normal em vez de abortar o run.

DASHBOARD_PID=""

start_dashboard() {
  [ "$DASHBOARD" -eq 1 ] || return 0

  local watch
  watch="$(cd "$(dirname "$0")" && pwd)/ralph-watch.sh"

  if [ ! -f "$watch" ]; then
    warn "--dashboard: $watch nao encontrado; seguindo com o log linear"
    DASHBOARD=0
    return 0
  fi
  if [ ! -t 1 ] || [ ! -e /dev/tty ]; then
    warn "--dashboard exige um terminal; seguindo com o log linear"
    DASHBOARD=0
    return 0
  fi

  mkdir -p "$LOG_DIR"
  # Append, com cabecalho: um run retomado 3 vezes deixava so a ultima invocacao
  # no run.log, e a evidencia das anteriores sumia. Rotaciona em 5 MB.
  if [ -f "$RUN_LOG" ] && [ "$(wc -c < "$RUN_LOG")" -gt 5242880 ]; then
    mv -f "$RUN_LOG" "$RUN_LOG.1"
  fi
  printf '\n===== ralph %s — %s =====\n' "$(date '+%d/%m/%Y %H:%M:%S')" "$INPUT_FILE" >> "$RUN_LOG"

  # fd 9/10 guardam o terminal: o relatorio final volta para a tela depois que
  # o painel morre.
  exec 9>&1 10>&2
  exec >> "$RUN_LOG" 2>&1

  bash "$watch" --embedded "$PWD" < /dev/tty > /dev/tty 2>&1 &
  DASHBOARD_PID=$!

  trap 'stop_dashboard; cleanup_run; telemetry_finish; cleanup_snapshot' EXIT
  trap 'stop_dashboard; exit 130' INT
  trap 'stop_dashboard; exit 143' TERM
}

stop_dashboard() {
  [ -n "$DASHBOARD_PID" ] || return 0
  kill "$DASHBOARD_PID" 2> /dev/null || true
  wait "$DASHBOARD_PID" 2> /dev/null || true
  DASHBOARD_PID=""
  exec 1>&9 2>&10
  exec 9>&- 10>&-
  log "Painel encerrado — log completo do run em $RUN_LOG"
}

# ---------------------------------------------------------------------------
# Prompts (auto-contidos — cada sessao e nova)
# ---------------------------------------------------------------------------

context_preamble() {
  local phase_file="$1"

  # "LEIA AGENTS.md" aqui fez 19 de 26 sessoes de um run real relerem o arquivo que o
  # Codex ja injeta (ver resolve_instruction_docs). O preambulo diz o que JA
  # esta no contexto e so manda ler o que a engine nao carrega.
  echo "## Descubra a stack e as convencoes antes de escrever codigo"
  echo "Este projeto pode ser de qualquer linguagem ou framework. NAO assuma nenhuma"
  echo "stack."
  if [ -n "$LOADED_DOCS" ]; then
    echo
    echo "As instrucoes do projeto JA ESTAO no seu contexto: a engine carregou no"
    echo "inicio desta sessao, inteiros,"
    printf '%s' "$LOADED_DOCS" | awk -F'\t' 'NF { print "  - " $1 ($2 != "" ? " (o conteudo esta copiado dentro de " $2 ")" : "") }'
    echo "Nao abra esses arquivos (cat, sed, head, Read): reler repete o mesmo texto em"
    if [ "$REREAD_GUARD" != "0" ]; then
      echo "todos os turnos seguintes, e o ralph bloqueia a leitura. Vale mesmo quando"
    else
      echo "todos os turnos seguintes. Vale mesmo quando"
    fi
    echo "um deles manda ler outro desta lista. Para achar um trecho especifico, use"
    echo "rg -n '<termo>' <arquivo>."
  elif [ -n "$UNLOADED_DOCS" ]; then
    echo
    echo "Leia uma vez, no inicio, $UNLOADED_DOCS — convencoes, comandos e regras do"
    echo "projeto. A engine nao carrega esse arquivo sozinha."
  fi
  echo
  echo "Parta tambem do contexto desta fase, recortado abaixo pelo ralph, se houver."
  echo "Use os comandos de build, teste e execucao definidos pelas instrucoes do"
  echo "projeto e pelo tooling ja presente no repositorio."
  cat <<'PREAMBLE'

Esta sessao e fria de proposito: nao consulte memoria de sessoes anteriores
(ferramentas ou servidores de memoria, memorias da engine). O estado do projeto
e o codigo, o git e as instrucoes acima.
PREAMBLE

  # Os documentos de contexto vivem ao lado do plano de fases (ex:
  # docs/features/<slug>/{feature-description,user-stories,database-schema}.md).
  # Listar os que EXISTEM de verdade, derivados do input, em vez de caminhos
  # fixos: um caminho hardcoded que nao existe faz TODA sessao — implementacao e
  # cada ciclo de correcao — queimar tool calls procurando arquivo fantasma.
  #
  # "Leia antes de escrever codigo" fazia a sessao ler todos, inteiros, e o
  # arquivo de fases junto: ~19k tokens no contexto de cada turno, em 25 de 26
  # sessoes de um run real. Agora o ralph recorta o que a fase cita, e os
  # caminhos ficam para consulta pontual. O feature-brief e o rascunho humano
  # que o feature-description substitui: entra no recorte quando citado, fora da
  # lista de consulta.
  local doc_dir sibling extract docs=""
  doc_dir="$(dirname "$INPUT_FILE")"
  for sibling in "$doc_dir"/*.md; do
    [ -f "$sibling" ] || continue
    case "$(basename "$sibling")" in
      "$(basename "$INPUT_FILE")"|feature-brief.md) continue ;;
    esac
    docs="${docs}  - ${sibling}"$'\n'
  done

  extract=$(phase_context "$PHASES_DIR/$phase_file" "$doc_dir" "$INPUT_FILE")
  if [ -n "$extract" ]; then
    echo
    echo "## Contexto desta fase"
    echo "O ralph recortou dos documentos do plano o que esta fase cita — secoes,"
    echo "regras, tabelas, stories. Parta daqui."
    printf '%s\n' "$extract"
  fi

  if [ -n "$docs" ]; then
    echo
    echo "## Documentos do plano (consulta pontual)"
    echo "Nao leia inteiros, e nao abra o arquivo de fases: a fase abaixo e toda a sua"
    echo "tarefa. Precisou de algo que nao esta no contexto acima? Busque pelo id ou"
    echo "pelo titulo (ex: rg -n 'US-2.3' <arquivo>) e leia so aquele trecho."
    printf '%s' "$docs"
  fi

  # O gate 2 roda ESTE comando. Se o agente rodar outro (ex: o runner no host em
  # vez de dentro do container), ele ve verde e o gate ve vermelho.
  #
  # O gate 2 roda a suite completa fora da sessao. Na implementacao, testes
  # focados evitam repetir esse trabalho; a suite pode ser util para investigar.
  if [ -n "$TEST_CMD" ]; then
    echo
    echo "## Comando de teste deste projeto"
    echo "A fase e validada pelo ralph, depois da sessao, com:"
    echo
    echo "    $TEST_CMD"
    echo
    echo "- Durante o trabalho, rode os testes afetados pelo mesmo runner, com filtro"
    echo "  por nome ou caminho de arquivo, e corrija as falhas encontradas."
    echo "- O gate 2 roda o comando completo apos esta sessao e devolve a falha ao"
    echo "  proximo ciclo. Rode a suite completa aqui se precisar investigar uma falha"
    echo "  ou se as instrucoes do projeto ou desta fase a exigirem."
    echo "- Se delegar testes, passe so raiz do projeto, comando resolvido, arquivo ou"
    echo "  filtro, notas do perfil e formato do resumo. Preserve as instrucoes locais"
    echo "  obrigatorias. Se a engine permitir, nao herde a conversa inteira nessa tarefa."
    # Stdin fechado: nao ha humano na sessao. Num run real um
    # teste pediu confirmacao, o runner via container anexou o TTY da sessao, e
    # a sessao esperou a resposta por 2h.
    echo "- Rode testes e comandos do projeto com stdin fechado (\`<comando> < /dev/null\`)"
    echo "  e nunca em modo interativo ou watch: nao ha ninguem para responder um prompt."
    if [ "$SESSION_TIMEOUT" -gt 0 ]; then
      echo "  A sessao que passar de $(format_duration "$SESSION_TIMEOUT") e encerrada pelo ralph."
    fi
    if [ -n "$PROFILE" ]; then
      profile_prompt_notes
    fi
  fi
}

# Saida para plano errado. A sessao que achava a task errada nao tinha como
# dizer. Num run real ela confirmou no config do CSS que o
# token pedido nao existia e usou o certo; o verificador, que le so a fase,
# reprovou; o ciclo de correcao obedeceu e a borda saiu branca. Na fase 4 o
# mesmo caminho tirou um filtro correto. Na fase 3 a sessao explicou o impasse
# em prosa, que o ralph nao le. A linha RALPH-CONTEST e lida da mensagem final
# (session_contests) e vai para o verificador, que confere a evidencia. O run
# nunca para esperando alguem: e feito para rodar a noite sem contato humano.
contest_instructions() {
  local phase_file="$1"
  cat <<'CONTEST'

## Quando a fase manda algo errado
A fase foi escrita antes do codigo e pode errar. Se cumprir uma task como esta
escrita exige algo que voce CONFIRMOU ser errado — cita classe, metodo, rota,
token ou arquivo que nao existe; contradiz uma regra (BR) ou story (US); obriga
a quebrar um teste de codigo que esta fase proibe tocar — nao obedeca e nao
desvie em silencio. Faca o resto da fase e termine a resposta com uma linha por
task contestada:

RALPH-CONTEST: TASK <n> — <o que esta errado, com a evidencia (arquivo:linha)>

O verificador recebe a contestacao e confere a evidencia no codigo: se procede,
julga a task pelo objetivo dela, nao pela letra; se nao procede, a task volta
incompleta com o motivo. Suite vermelha nunca e aceita: se deixar a suite verde
exige mexer em algo que esta fase proibe tocar, nao mexa e conteste. Com a suite
vermelha, um juiz confere a contestacao; se ela procede, o ciclo de correcao
recebe autorizacao para a menor mudanca nesse ponto. Contestar nao e saida para
task dificil ou trabalhosa: sem evidencia no codigo, cumpra a task.
CONTEST
  echo
  echo "Numeracao das tasks desta fase (a mesma do verificador):"
  phase_task_lines "$phase_file" | awk '{ t = $0; gsub(/\*\*/, "", t); if (length(t) > 120) t = substr(t, 1, 120) "..."; print NR ". " t }' | utf8_safe
}

build_impl_prompt() {
  local phase_file="$1" cycle="$2"
  local prompt_file="$PROMPT_DIR/${phase_file%.md}.cycle-${cycle}.txt"

  {
    echo "Voce e um desenvolvedor senior implementando uma fase deste projeto."
    echo
    context_preamble "$phase_file"
    cat <<'TASK'

## Sua tarefa agora
Implemente COMPLETAMENTE a fase descrita abaixo.

Para cada item:
1. Implemente o codigo completo (nao deixe TODOs ou placeholders)
2. Crie os testes listados, seguindo o framework de testes do projeto: pelo
   menos um caso de teste por cenario listado, com nome que descreva o cenario
3. Rode SO os testes desse item (teste focado, pelo runner do projeto)
4. Se um teste falhar, corrija o codigo e rode novamente
5. So passe pro proximo item quando esses testes passarem

Com todos os itens prontos, deixe os testes afetados verdes. O gate 2 executa
a suite completa fora desta sessao; se falhar, a causa volta para correcao.

## Regras obrigatorias
- Use SEMPRE os comandos, o runner de testes e as ferramentas ja adotados pelo
  projeto (nao introduza uma stack ou ferramenta nova por conta propria)
- Testes e fixtures/factories devem criar todas as dependencias necessarias
- Nomes de classes, arquivos e metodos devem seguir EXATAMENTE o que esta descrito
- Nao pule nenhum item marcado com [ ]
- Item "(manual)" e procedimento de quem conduz o PR e nenhum gate o verifica.
  Rode-o se for um comando deste repositorio que voce consegue rodar aqui; se
  exige uma pessoa ou um aparelho, siga em frente
TASK
    contest_instructions "$phase_file"
    echo
    echo "## Fase a implementar"
    cat "$PHASES_DIR/$phase_file"
  } > "$prompt_file"

  echo "$prompt_file"
}

# Prompt de correcao: auto-contido. Carrega a fase inteira + a causa REAL
# da falha (nunca "os testes falharam" generico).
build_fix_prompt() {
  local phase_file="$1" cycle="$2" gate="$3" cause="$4"
  local prompt_file="$PROMPT_DIR/${phase_file%.md}.cycle-${cycle}.txt"

  {
    echo "Voce e um desenvolvedor senior corrigindo uma fase parcialmente implementada."
    echo
    context_preamble "$phase_file"
    cat <<'INTRO'

## Situacao
Uma sessao anterior tentou implementar a fase abaixo e NAO passou na verificacao.
Voce esta numa sessao nova: nao tem memoria do que foi feito. Leia o codigo atual
antes de mudar qualquer coisa.

## Regras obrigatorias
- Corrija APENAS o que falta. Nao reimplemente o que ja esta correto e testado.
- Nao deixe TODOs, placeholders ou testes pulados.
- Durante a correcao, rode os testes afetados e corrija as falhas. O gate 2
  executa a suite completa fora desta sessao e devolve a causa se falhar.
- Motivo do gate 3 vem de um verificador que le so a fase, nao os documentos
  do plano: se o que ele pede e justamente o erro, conteste em vez de obedecer.
INTRO
    contest_instructions "$phase_file"
    # A sessao nova nao sabe o que a anterior contestou. Sem isto ela refazia o
    # que tinha sido recusado de proposito, ou desistia de uma contestacao que
    # ainda estava de pe.
    if [ -n "$PHASE_CONTESTS" ]; then
      echo
      echo "## Contestacoes de sessoes anteriores desta fase"
      echo "O verificador ja as recebeu. Recusada aparece no motivo abaixo como"
      echo "\"contestacao recusada\", ou na lista do juiz: cumpra a task. As demais"
      echo "continuam de pe; repita a linha se continuar valendo."
      echo
      printf '%s\n' "$PHASE_CONTESTS"
    fi
    # Sem isto a sessao de correcao respeita a trava de novo, nao escreve nada e
    # a fase para: foi assim em duas fases de um run real, as duas com a
    # contestacao correta.
    if [ -n "$PHASE_UNLOCKS" ]; then
      echo
      echo "## Travas liberadas pelo juiz"
      echo "Com a suite vermelha, um juiz independente conferiu estas contestacoes e"
      echo "confirmou que a fase esta errada. Faca a mudanca descrita em cada uma, mesmo"
      echo "que ela toque algo que a fase proibe, e nada alem dela: o resto do que a fase"
      echo "protege continua valendo. Nao conteste de novo o que ja foi liberado."
      echo
      printf '%s\n' "$PHASE_UNLOCKS"
    fi
    if [ -n "$PHASE_REFUSALS" ]; then
      echo
      echo "## Contestacoes recusadas pelo juiz"
      echo "Um juiz independente conferiu estas contestacoes e nao confirmou. Cumpra a"
      echo "task como escrita, pelo caminho que o juiz indica."
      echo
      printf '%s\n' "$PHASE_REFUSALS"
    fi
    echo
    echo "## Motivo da falha ($gate)"
    echo '```'
    echo "$cause"
    echo '```'
    echo
    echo "## Fase a completar"
    cat "$PHASES_DIR/$phase_file"
  } > "$prompt_file"

  echo "$prompt_file"
}

# Primeira linha de cada task da fase (`- [ ]` / `- [x]`, em qualquer nivel de
# indentacao), na ordem. O mesmo padrao do gate 3 e do painel: a posicao aqui e
# o <n> do veredito.
phase_task_lines() {
  sed -n 's/^[[:space:]]*- \[[ x]\][[:space:]]*//p' "$PHASES_DIR/$1"
}

# Descarta sequencias UTF-8 incompletas. O awk do macOS conta bytes: o corte da
# task no meio de um acento deixava o prompt invalido, o codex recusava o stdin
# inteiro e a fase parava "sem veredito" com a suite verde. O iconv GNU sai com
# 1 quando descarta algo; a saida continua certa.
utf8_safe() {
  if command -v iconv > /dev/null 2>&1; then
    iconv -f UTF-8 -t UTF-8 -c 2> /dev/null || true
  else
    cat
  fi
}

# Task `- [ ] (manual) ...`: procedimento de quem conduz o PR (formatador, build,
# aparelho real). Tipada no plano, fica fora do gate 3 por construcao: nenhum
# veredito pedido, nenhum aceito. Deixar o verificador classificar NOT-CODE
# sozinho fazia o destino da fase depender dele acertar toda vez — e com o codigo
# byte-identico ele ja trocou NOT-CODE por INCOMPLETE ("aguardando a suite").
# Mantem a posicao na fase: o <n> do veredito, do painel e do prompt de correcao
# continua o mesmo, so com lacunas.
# Negrito fora antes de casar, como no painel: `**(manual)**` tambem vale.
phase_judged_positions() {
  phase_task_lines "$1" | sed 's/\*\*//g' | awk '!/^\(manual\)/ { print NR }'
}

phase_manual_positions() {
  phase_task_lines "$1" | sed 's/\*\*//g' | awk '/^\(manual\)/ { print NR }'
}

# Arquivos que a fase mexeu ate aqui: a arvore contra HEAD, que e o commit da
# fase anterior. Vazio quando a fase ja estava implementada.
phase_changed_files() {
  git status --porcelain --untracked-files=all 2> /dev/null | cut -c4-
}

build_verify_prompt() {
  local phase_file="$1" cycle="$2"
  local prompt_file="$PROMPT_DIR/${phase_file%.md}.verify-${cycle}.txt"
  local tasks n n_all judged changed n_changed ignored

  # O ralph numera as tasks. Contando sozinho, lendo o markdown, o verificador
  # errava: num run real emitiu TASK 9 numa fase de 8, e o ralph reprovou uma
  # fase completa, com a suite verde, por indice fora da faixa.
  tasks=$(phase_task_lines "$phase_file")
  n_all=$(printf '%s\n' "$tasks" | grep -c . || true)
  judged=$(phase_judged_positions "$phase_file")
  n=$(printf '%s\n' "$judged" | grep -c . || true)
  changed=$(phase_changed_files)
  n_changed=$(printf '%s\n' "$changed" | grep -c . || true)

  {
    cat <<'VERIFY'
RALPH_VERIFY

Voce e um verificador independente. NAO escreva, edite ou crie nenhum arquivo.
Seu unico trabalho e ler o codigo real e dizer o que esta feito e o que nao esta.
VERIFY
    echo
    echo "## Tasks a julgar"
    if [ "$n" -eq "$n_all" ]; then
      echo "O ralph numerou as $n tasks da fase abaixo, na ordem em que aparecem. Use"
      echo "EXATAMENTE estes numeros, de 1 a $n: um veredito por numero, nem mais nem menos."
    else
      echo "O ralph numerou as tasks da fase abaixo, na ordem em que aparecem, e tirou"
      echo "desta lista as marcadas (manual): sao procedimento de quem conduz o PR, sem"
      echo "veredito. Julgue EXATAMENTE estes $n numeros: $(printf '%s\n' "$judged" | paste -sd, - | sed 's/,/, /g')."
      echo "Um veredito por numero, nem mais nem menos."
    fi
    echo
    printf '%s\n' "$tasks" | awk '{ l = $0; gsub(/\*\*/, "", l) } l ~ /^\(manual\)/ { next } { t = $0; if (length(t) > 300) t = substr(t, 1, 300) "..."; print NR ". " t }' | utf8_safe
    cat <<'VERIFY'

Para cada uma, confira os acceptance criteria (na fase completa, abaixo) contra
o codigo real — arquivos, classes, testes, rotas, migrations, o que a task
exigir — e emita EXATAMENTE UMA linha:

TASK <n>: DONE
TASK <n>: INCOMPLETE — <o que falta>
TASK <n>: NOT-CODE — <quem precisa fazer e como>

Antes de julgar, pergunte: esta task afirma algo sobre o codigo?

Task que afirma algo sobre o codigo descreve um ESTADO que voce pode confirmar
lendo arquivos: uma classe existe, uma coluna foi adicionada, um teste cobre um
caso. Julgue essa com DONE ou INCOMPLETE.

Task que NAO afirma nada sobre o codigo descreve uma ACAO de quem conduz o
trabalho, e depois de executada o codigo fica igual: rodar um formatador,
conferir algo num aparelho real, escrever na descricao do PR, decidir se roda a
suite inteira, perguntar algo a alguem. Nao ha o que ler. Emita NOT-CODE e diga
o que ela exige de quem for executa-la.

NOT-CODE e sobre a NATUREZA da task, nunca sobre a sua confianca: task de codigo
que voce nao conseguiu confirmar e INCOMPLETE, nao NOT-CODE.

Task de teste com cenarios listados (sub-bullets "situacao → resultado"): a
lista e fechada. DONE quando cada cenario listado tem um caso de teste que monta
aquela situacao e verifica aquele resultado. Nao exija cenario, classe ou camada
que a lista nao pede. Caso de teste alem da lista nao reprova a task, mesmo que
ela diga "one test case each". INCOMPLETE cita o cenario que falta pelo texto do
bullet.
Cenario que cita um PoC ("(PoC `...`)"): o PoC e a referencia do achado, nao um
roteiro a copiar. DONE quando o caso manda a entrada do cenario com o input que
o cenario descreve e verifica o resultado; valores, setup e passos do PoC podem
ser outros, e o teste nunca roda o PoC.
VERIFY
    # Sem lista fechada o verificador monta a dele a cada ciclo: num run real, a
    # mesma task de teste reprovou no ciclo 1 por tres gates e, com eles
    # cobertos, no ciclo 2 por um teste "direto" de outra classe que o plano
    # nunca pediu. Citar o bullet da a correcao um alvo que nao se move.
    # O verificador le so a fase: sem isto ele cobrava a letra de uma task
    # errada e o ciclo de correcao desfazia o que a sessao tinha feito certo.
    if [ -n "$PHASE_CONTESTS" ]; then
      echo
      echo "## Contestacoes da sessao de implementacao"
      echo "A sessao que implementou a fase contestou tasks, dizendo que como escritas"
      echo "estao erradas:"
      echo
      printf '%s\n' "$PHASE_CONTESTS"
      cat <<'VERIFY'

Para cada task contestada, abra o que a evidencia cita e confira:
- procede (o que a task pede nao existe, contradiz a regra citada, ou quebraria
  um teste que a fase proibe tocar): julgue pelo objetivo da task, nao pela
  letra. DONE se o codigo faz o que a evidencia mostra ser o certo.
- nao procede: TASK <n>: INCOMPLETE — contestacao recusada: <o que voce viu>.
Contestacao sem evidencia verificavel nao procede.
VERIFY
    fi
    if [ -n "$PHASE_UNLOCKS" ]; then
      echo
      echo "## Travas liberadas pelo juiz"
      echo "Com a suite vermelha, um juiz confirmou estas contestacoes e autorizou a"
      echo "mudanca descrita, mesmo em algo que a fase protege. Mudanca dentro do que"
      echo "foi autorizado nao reprova a task."
      echo
      printf '%s\n' "$PHASE_UNLOCKS"
    fi
    cat <<'VERIFY'

## Onde olhar
VERIFY
    # Sem ponto de partida o verificador explora o repo inteiro: num run real,
    # 1,3M tokens de input por sessao, cada arquivo lido duas vezes, tipos de
    # dependencia de terceiros e um typecheck — mais do que a implementacao.
    if [ "$n_changed" -gt 0 ]; then
      echo "Arquivos alterados nesta fase (ponto de partida, nao limite):"
      printf '%s\n' "$changed" | head -n 80 | sed 's/^/  /'
      if [ "$n_changed" -gt 80 ]; then
        echo "  ... e mais $((n_changed - 80))"
      fi
    else
      echo "Nenhum arquivo alterado nesta fase: o codigo pode ja estar em HEAD. Procure"
      echo "pelos caminhos e nomes que as tasks citam."
    fi
    # Entrega em caminho ignorado nao aparece no diff acima.
    ignored=$(phase_cited_ignored_entries "$phase_file" | sed -nE 's/^(file|dir) //p') || true
    if [ -n "$ignored" ]; then
      echo "Caminhos que as tasks citam e o .gitignore exclui (fora do diff):"
      printf '%s\n' "$ignored" | head -n 40 | sed 's/^/  /'
    fi
    # "Leia cada arquivo uma vez" sozinho virou "leia um trecho e pare": num run
    # real o verificador leu as linhas 1-260 de um arquivo
    # de 397 e reprovou os metodos que ficavam depois, "o arquivo lido termina
    # antes desses metodos". A fase travou com o codigo certo.
    # Lockfile proibido sem excecao travou uma fase num run real: a task
    # "o lockfile lista as dependencias novas" virou INCOMPLETE "nao
    # foi possivel confirmar porque o lockfile nao foi lido", no verificador e no
    # recurso, com a suite verde. Busca pelo nome confirma sem ler o arquivo.
    cat <<'VERIFY'

- Comece pelos arquivos acima. Abra outro so quando a task ou uma contestacao o
  citar, ou o codigo o importar.
- Leia cada arquivo ate o fim, uma vez. Arquivo grande vai em trechos seguidos
  ate a ultima linha, sem reler trecho: o que fica depois de uma leitura cortada
  continua no arquivo.
- NAO rode build, testes, typecheck nem lint: outro gate ja cuida disso.
- NAO leia codigo de dependencias de terceiros (node_modules, vendor, .venv).
- Lockfile so quando uma task ou contestacao o citar, e nunca inteiro: busque
  nele o nome de cada pacote que ela cita. Lockfile e excecao ao "leia ate o
  fim".

## Regras
- Uma linha TASK para cada numero da lista acima, sem excecao, sem agrupar.
- Nao emita nenhum outro texto alem das linhas TASK.
- Codigo ausente, TODO, placeholder ou teste faltando => INCOMPLETE.
- INCOMPLETE diz o que falta no CODIGO. Trecho que voce nao leu nao e falta:
  leia antes de julgar.
- Na duvida entre DONE e INCOMPLETE, depois de ler, INCOMPLETE.

## Fase a verificar
VERIFY
    cat "$PHASES_DIR/$phase_file"
  } > "$prompt_file"

  echo "$prompt_file"
}

# ---------------------------------------------------------------------------
# Limite de uso (item 5) — so olha o FIM do log, com padroes por engine
# ---------------------------------------------------------------------------

# Ecoa o epoch de reset se encontrado, "0" para limite sem horario.
# Retorna 0 quando detecta limite, 1 quando nao ha limite.
# Log de UMA linha so? No claude o modo impl usa --output-format json, que
# emite o objeto inteiro numa linha: ali `tail -n` nao isola fim nenhum.
log_is_single_line() {
  [ "$(wc -l < "$1" 2>/dev/null || echo 0)" -le 1 ]
}

# Trecho final do log da engine, para virar causa de ciclo de correcao.
# Num log de uma linha so, `tail -n 40` devolveria o JSON completo — transcript
# da sessao inteira mais metadata de usage — para dentro do prompt de correcao.
# Cap por bytes limita a causa sem depender de um parser de JSON.
engine_tail() {
  local log_file="$1" n="${2:-40}"

  if log_is_single_line "$log_file"; then
    tail -c 4000 "$log_file" 2>/dev/null || true
  else
    tail -n "$n" "$log_file" 2>/dev/null || true
  fi
}

# "try again at 8:25 PM" -> epoch da proxima ocorrencia de 20:25.
# Ecoa vazio quando nao acha horario nenhum, para o chamador cair no fallback.
parse_wallclock_reset() {
  local txt="$1" hhmm h m ampm today_epoch now

  hhmm=$(grep -oiE 'try again at [0-9]{1,2}:[0-9]{2} ?(am|pm)?' <<< "$txt" | tail -1 || true)
  [ -n "$hhmm" ] || return 0

  h=$(grep -oE '[0-9]{1,2}:[0-9]{2}' <<< "$hhmm" | cut -d: -f1)
  m=$(grep -oE '[0-9]{1,2}:[0-9]{2}' <<< "$hhmm" | cut -d: -f2)
  ampm=$(grep -oiE '(am|pm)$' <<< "$hhmm" | tr '[:upper:]' '[:lower:]' || true)

  # 12h -> 24h. "12 AM" e meia-noite e "12 PM" e meio-dia: os dois quebram a
  # regra de somar 12, por isso o 12 e zerado antes.
  h=$((10#$h)); m=$((10#$m))
  if [ "$ampm" = "pm" ] || [ "$ampm" = "am" ]; then
    [ "$h" -eq 12 ] && h=0
    [ "$ampm" = "pm" ] && h=$((h + 12))
  fi
  [ "$h" -lt 24 ] && [ "$m" -lt 60 ] || return 0

  today_epoch=$(date -j -f '%Y-%m-%d %H:%M:%S' "$(date '+%Y-%m-%d') $(printf '%02d:%02d:00' "$h" "$m")" '+%s' 2>/dev/null \
    || date -d "$(date '+%Y-%m-%d') $(printf '%02d:%02d:00' "$h" "$m")" '+%s' 2>/dev/null || true)
  [ -n "$today_epoch" ] || return 0

  # Horario ja passado hoje significa o reset de amanha.
  now=$(date '+%s')
  if [ "$today_epoch" -le "$now" ]; then
    today_epoch=$((today_epoch + 86400))
  fi

  echo "$today_epoch"
}

detect_usage_limit() {
  local log_file="$1"
  local tail_txt pattern epoch

  # Limite real de uso sempre sai como erro. Sessao que terminou limpa
  # (is_error=false no JSON do claude) nao esta em limite, por mais que o
  # proprio agente tenha escrito "usage limit reached" no meio da resposta —
  # e nesse log de uma linha so o `tail` abaixo nao filtraria nada.
  if grep -qE '"is_error"[[:space:]]*:[[:space:]]*false' "$log_file" 2>/dev/null; then
    return 1
  fi

  # A mensagem de limite sai no FIM da execucao. Olhar o log inteiro faz output
  # de teste do projeto ("429", "Too Many Requests") disparar espera de 30min.
  tail_txt=$(engine_tail "$log_file" 20)

  # Os provedores nao escrevem a mesma frase duas vezes. O codex ja saiu com
  # "You've hit your usage limit. (...) try again at 8:25 PM", que nao casa com
  # nenhuma variante de "<algo> limit reached" — o invariante 4 nao disparou, a
  # fase queimou um ciclo de correcao e o relatorio culpou as tasks. Casar o
  # NUCLEO da frase ("usage limit", "rate limit") em vez da frase inteira.
  # Alargar so e seguro porque isto le o tail, nao o log todo: um "429" no meio
  # da saida de teste do projeto nao chega aqui.
  if [[ "$ENGINE" == "claude" ]]; then
    pattern='usage limit|rate limit'
  else
    pattern='usage limit|rate limit|quota exceeded|too many requests|insufficient_quota'
  fi

  grep -qiE "$pattern" <<< "$tail_txt" || return 1

  epoch=$(grep -oiE 'usage limit reached[^0-9]*[0-9]{10,13}' <<< "$tail_txt" \
    | grep -oE '[0-9]{10,13}' | tail -1 || true)

  if [ -z "$epoch" ]; then
    epoch=$(grep -oiE 'reset[a-z ]*[0-9]{10,13}' <<< "$tail_txt" \
      | grep -oE '[0-9]{10,13}' | tail -1 || true)
  fi

  # Nem todo provedor da o reset em epoch. O codex responde "try again at
  # 8:25 PM" — relogio de parede. Sem isto o epoch fica vazio e a espera cai no
  # fallback cego de 30min, que tanto pode acordar cedo demais (e queimar outra
  # tentativa) quanto tarde demais.
  if [ -z "$epoch" ]; then
    epoch=$(parse_wallclock_reset "$tail_txt")
  fi

  echo "${epoch:-0}"
  return 0
}

# Erro passageiro do provedor: modelo sem capacidade, sobrecarga, 5xx, stream
# cortado. Nao e limite de uso (nao ha reset a esperar) nem falha da fase: a
# mesma sessao, minutos depois, passa. Num run real o
# verificador morreu em 4s com "Selected model is at capacity", o ralph leu a
# falta de veredito como fase incompleta, abriu uma correcao sem nada a corrigir
# e o memo do gate 3 guardou a reprovacao — fase travada com o codigo certo.
#
# So conta sessao que falhou: exit code, is_error do claude, ou codex sem
# mensagem final (-o). Sessao que terminou limpa pode ter citado o erro.
detect_transient_error() {
  local log_file="$1" rc="$2" tail_txt

  [ "$SESSION_TIMED_OUT" -eq 1 ] && return 1
  grep -qE '"is_error"[[:space:]]*:[[:space:]]*false' "$log_file" 2> /dev/null && return 1

  if [ "$rc" -eq 0 ]; then
    if [[ "$ENGINE" == "claude" ]]; then
      grep -qE '"is_error"[[:space:]]*:[[:space:]]*true' "$log_file" 2> /dev/null || return 1
    else
      [ -s "$(last_message_file "$log_file")" ] && return 1
    fi
  fi

  tail_txt=$(engine_tail "$log_file" 20)

  if [[ "$ENGINE" == "claude" ]]; then
    grep -qiE 'API Error: 5[0-9]{2}|overloaded' <<< "$tail_txt"
  else
    # O codex encerra o turno com uma linha "ERROR: <mensagem>". Casar so nela
    # evita confundir a saida de teste do projeto com erro do provedor.
    grep -E '^ERROR:' <<< "$tail_txt" \
      | grep -qiE 'capacity|overloaded|different model|temporarily unavailable|service unavailable|internal server error|bad gateway|gateway timeout|stream disconnected|error sending request|connection (reset|refused|closed)|status 5[0-9]{2}'
  fi
}

# Primeira linha de erro do provedor, para o aviso na tela.
transient_error_line() {
  engine_tail "$1" 20 | grep -iE '^ERROR:|API Error|overloaded' | head -n 1 | cut -c1-160
}

wait_for_reset() {
  local epoch="$1"
  local now wait_secs
  now=$(date +%s)

  LIMIT_WAITS=$((LIMIT_WAITS + 1))
  if [ "$LIMIT_WAITS" -gt "$MAX_LIMIT_WAITS" ]; then
    fail "Limite de uso atingido $LIMIT_WAITS vezes seguidas nesta fase (cap: $MAX_LIMIT_WAITS)."
    fail "Abortando em vez de dormir indefinidamente."
    exit 1
  fi

  if [[ "$epoch" =~ ^[0-9]+$ ]] && [ "$epoch" -gt 0 ]; then
    if [ "${#epoch}" -ge 13 ]; then
      epoch=$((epoch / 1000))
    fi
    wait_secs=$((epoch - now + LIMIT_BUFFER))
    if [ "$wait_secs" -lt "$LIMIT_BUFFER" ]; then
      wait_secs=$LIMIT_BUFFER
    fi
    warn "Limite de uso atingido. Reset previsto para $(fmt_ts "$epoch")."
  else
    wait_secs=$LIMIT_WAIT_DEFAULT
    warn "Limite de uso atingido. Sem horario de reset no output; aguardando fallback."
  fi

  warn "Espera $LIMIT_WAITS/$MAX_LIMIT_WAITS — aguardando $(format_duration "$wait_secs") ate retomar a MESMA fase..."
  state_wait 1 $((now + wait_secs))

  local remaining=$wait_secs chunk
  while [ "$remaining" -gt 0 ]; do
    chunk=60
    [ "$remaining" -lt 60 ] && chunk=$remaining
    sleep "$chunk"
    remaining=$((remaining - chunk))
    if [ "$remaining" -gt 0 ]; then
      log "Retomando em $(format_duration "$remaining")..."
      state_publish
    fi
  done

  state_wait 0 0
  success "Reset provavelmente concluido. Retomando execucao."
}

# ---------------------------------------------------------------------------
# Engine
# ---------------------------------------------------------------------------

# Encerra um processo e todos os descendentes. Coleta os filhos ANTES de matar o
# pai: depois, orfaos sao adotados pelo init e `pgrep -P` nao os acha mais.
kill_tree() {
  local pid="$1" kid kids
  kids=$(pgrep -P "$pid" 2> /dev/null || true)
  kill -TERM "$pid" 2> /dev/null || true
  for kid in $kids; do
    kill_tree "$kid"
  done
}

# Roda o comando da engine mandando TUDO para o log. O codex streama raciocinio,
# patches e tool calls no stdout; espelhar isso na tela enterra as linhas do
# proprio ralph (fases, gates, causa de falha). Com --verbose / RALPH_VERBOSE=1
# o comportamento antigo volta.
#
# run_logged <log_file> <stdin_file> <cmd...>
#
# A engine roda em background sob um watchdog: passou de RALPH_SESSION_TIMEOUT,
# o ralph encerra a arvore inteira e devolve 124. Num run real
# um teste pediu confirmacao a um TTY que nunca respondeu, e a sessao ficou 2h
# "aguardando o codigo de saida" ate alguem matar na mao.
#
# O stdin vai explicito: comando assincrono sem redirecionamento proprio le de
# /dev/null, e o codex perderia o prompt.
#
# Comando assincrono tambem ignora SIGINT. Sem o trap, Ctrl-C matava o ralph e
# deixava a engine escrevendo na arvore. O trap encerra a arvore e devolve o
# codigo do sinal, que o run_engine ja trata como interrupcao.
run_logged() {
  local log_file="$1" stdin_file="$2"
  shift 2

  local flag="${log_file%.log}.timeout"
  rm -f "$flag"
  SESSION_TIMED_OUT=0

  if [ "$VERBOSE" -eq 1 ]; then
    ( "$@" < "$stdin_file" 2>&1 | tee "$log_file" ) &
  else
    "$@" < "$stdin_file" > "$log_file" 2>&1 &
  fi
  local pid=$! rc=0 signal=0 watchdog=""

  if [ "$SESSION_TIMEOUT" -gt 0 ]; then
    (
      elapsed=0
      while kill -0 "$pid" 2> /dev/null; do
        sleep 1
        elapsed=$((elapsed + 1))
        if [ "$elapsed" -ge "$SESSION_TIMEOUT" ]; then
          touch "$flag"
          kill_tree "$pid"
          break
        fi
      done
    ) &
    watchdog=$!
  fi

  local saved_int saved_term
  saved_int=$(trap -p INT)
  saved_term=$(trap -p TERM)
  trap 'signal=130' INT
  trap 'signal=143' TERM

  wait "$pid" || rc=$?
  if [ "$signal" -ne 0 ]; then
    kill_tree "$pid"
    wait "$pid" 2> /dev/null || true
    rc=$signal
  fi
  # Com a flag gravada o watchdog esta no meio do kill_tree: espera, nunca mata.
  # Mata-lo ali o interrompia depois do pai e antes dos filhos, e o comando que
  # travou a sessao ficava orfao. Sem flag, mata: esperar o `sleep 1` dele
  # custava ate 1s por sessao.
  if [ -n "$watchdog" ]; then
    [ -f "$flag" ] || kill "$watchdog" 2> /dev/null || true
    wait "$watchdog" 2> /dev/null || true
  fi

  if [ -n "$saved_int" ]; then eval "$saved_int"; else trap - INT; fi
  if [ -n "$saved_term" ]; then eval "$saved_term"; else trap - TERM; fi

  if [ "$signal" -eq 0 ] && [ -f "$flag" ]; then
    rm -f "$flag"
    SESSION_TIMED_OUT=1
    echo "[ralph] sessao encerrada: passou de RALPH_SESSION_TIMEOUT (${SESSION_TIMEOUT}s)" >> "$log_file"
    return 124
  fi
  rm -f "$flag"
  return "$rc"
}

# run_engine <prompt_file> <log_file> <mode: impl|verify>
# Loop de resiliencia a limite de uso: nao consome ciclo de correcao.
run_engine() {
  local prompt_file="$1" log_file="$2" mode="$3"

  export RALPH_ENGINE="$ENGINE"
  export RALPH_PHASE_MAX_ATTEMPTS="$MAX_CYCLES"
  export RALPH_SESSION_MODE="$mode"
  # O subagent test-runner resolve o comando por mktux-profile.sh, que le isto
  # primeiro: dentro de um run ele roda exatamente o comando do gate 2.
  export RALPH_TEST_CMD="$TEST_CMD"

  # verify (gate 3) e judge (contestacao com o gate 2 vermelho) sao sessoes de
  # leitura: mesmo modelo barato, mesmas travas de escrita.
  local model_args=() read_only=0
  if [[ "$mode" == "verify" || "$mode" == "judge" || "$mode" == "audit-verify" ]]; then
    read_only=1
    if [ "$ENGINE_VERIFY_APPEAL" -eq 1 ]; then
      model_args=(${ENGINE_VERIFY_APPEAL_ARGS[@]+"${ENGINE_VERIFY_APPEAL_ARGS[@]}"})
    elif [ "$ENGINE_FORCE_FALLBACK" -eq 1 ]; then
      model_args=(${ENGINE_VERIFY_FALLBACK_ARGS[@]+"${ENGINE_VERIFY_FALLBACK_ARGS[@]}"})
      warn "Sessao $mode com o modelo de implementacao ($VERIFY_FALLBACK_MODEL)"
    else
      model_args=(${ENGINE_VERIFY_ARGS[@]+"${ENGINE_VERIFY_ARGS[@]}"})
    fi
  fi

  local transient=0 delay cap shift_by
  ENGINE_TRANSIENT_EXHAUSTED=0

  while true; do
    local rc=0

    if [ "$VERBOSE" -eq 0 ]; then
      log "Rodando $ENGINE ($mode) — output em $log_file"
    fi

    state_log "$mode" "$log_file"
    local reread_from
    reread_from=$(reread_log_lines)

    # A mensagem final de uma tentativa anterior nao pode passar por esta: e
    # dela que saem o veredito do gate 3 e o sinal de sessao que falhou.
    [[ "$ENGINE" == "codex" ]] && rm -f "$(last_message_file "$log_file")"

    if [[ "$ENGINE" == "codex" ]]; then
      if [ "$read_only" -eq 1 ]; then
        # -o: so a mensagem final, sem o transcript nem o bloco que o `codex
        # exec` reimprime depois do resumo de tokens. O gate 3 le dali.
        run_logged "$log_file" "$prompt_file" codex exec --color never --sandbox read-only \
          ${ENGINE_ISOLATION_ARGS[@]+"${ENGINE_ISOLATION_ARGS[@]}"} \
          ${model_args[@]+"${model_args[@]}"} \
          -o "$(last_message_file "$log_file")" - || rc=$?
      elif [ "$mode" = "audit" ]; then
        # Analise da auditoria: escreve so em .spec/security/audit/ e nunca
        # executa o PoC. workspace-write tira a rede e o socket do Docker da
        # sessao (quem roda PoC e o ralph, no sandbox); a escrita fora de
        # audit/ o gate 1 pega.
        run_logged "$log_file" "$prompt_file" codex exec --color never --sandbox workspace-write \
          ${ENGINE_ISOLATION_ARGS[@]+"${ENGINE_ISOLATION_ARGS[@]}"} \
          ${ENGINE_IMPL_ARGS[@]+"${ENGINE_IMPL_ARGS[@]}"} \
          -o "$(last_message_file "$log_file")" - || rc=$?
      else
        # -o tambem aqui: a mensagem final carrega as contestacoes da sessao e
        # e o que o relatorio de falha mostra.
        run_logged "$log_file" "$prompt_file" codex exec --color never --sandbox danger-full-access \
          ${ENGINE_ISOLATION_ARGS[@]+"${ENGINE_ISOLATION_ARGS[@]}"} \
          ${ENGINE_IMPL_ARGS[@]+"${ENGINE_IMPL_ARGS[@]}"} \
          -o "$(last_message_file "$log_file")" - || rc=$?
      fi
    else
      # Prompt pela stdin, como no codex: claude -p le a stdin quando nao e TTY.
      # Pelo argv (-p "$(cat ...)") o Linux recusa o exec de qualquer argumento
      # acima de 128 KiB (MAX_ARG_STRLEN, "Argument list too long", exit 126) e
      # a fase caia no gate 0 como se fosse falha de infra; o macOS aceitava
      # ate ~1 MiB e escondia isso. O arquivo na stdin tambem impede o claude de
      # consumir o stream de quem chamou (ex: o manifest do loop de fases).
      if [ "$read_only" -eq 1 ]; then
        # --disallowedTools, nao --allowedTools: sob --dangerously-skip-permissions
        # a allowlist nao restringe nada (tudo ja esta auto-aprovado), e o
        # "verificador read-only" conseguia escrever. Se ele consertasse a task
        # que ia reprovar, o veredito viria DONE e o `git add -A` commitaria
        # codigo que o gate 2 — que roda ANTES do gate 3 — nunca testou.
        # --strict-mcp-config: le codigo com Read/Glob/Grep, nao precisa de
        # nenhum MCP server; carregar os schemas custa ~4k tokens por fase.
        # --tools: so essas tres existem na sessao (nem Agent, que abriria um
        # subagent com escrita); o deny fica como segunda trava.
        # --disable-slash-commands: sem a listagem de skills no contexto.
        # verify em JSON: o num_turns diz se o verificador usou alguma
        # ferramenta (verify_session_reads), e o .result vira o veredito.
        local ro_format=text
        [ "$mode" = "verify" ] && ro_format=json
        run_logged "$log_file" "$prompt_file" env -u CLAUDECODE claude --dangerously-skip-permissions \
          --strict-mcp-config --disable-slash-commands \
          --tools "Read,Glob,Grep" \
          ${ENGINE_ISOLATION_ARGS[@]+"${ENGINE_ISOLATION_ARGS[@]}"} \
          ${model_args[@]+"${model_args[@]}"} \
          -p \
          --disallowedTools "Write,Edit,NotebookEdit,Bash" \
          --output-format "$ro_format" || rc=$?
      elif [ "$mode" = "audit" ]; then
        # Analise da auditoria: le o codigo e escreve findings e PoCs; sem
        # shell (quem roda PoC e o ralph, no sandbox). --tools tira o resto da
        # sessao (sob --dangerously-skip-permissions a allowlist nao restringe).
        # A escrita fora de audit/ o gate 1 pega e aborta o run.
        run_logged "$log_file" "$prompt_file" env -u CLAUDECODE claude --dangerously-skip-permissions \
          --strict-mcp-config --disable-slash-commands \
          --tools "Read,Glob,Grep,Write,Edit" \
          ${ENGINE_ISOLATION_ARGS[@]+"${ENGINE_ISOLATION_ARGS[@]}"} \
          ${ENGINE_IMPL_ARGS[@]+"${ENGINE_IMPL_ARGS[@]}"} \
          -p \
          --disallowedTools "Bash,NotebookEdit" \
          --output-format json || rc=$?
      else
        # JSON: o exit code do CLI e sinal fraco; o gate 0 le is_error.
        run_logged "$log_file" "$prompt_file" env -u CLAUDECODE claude --dangerously-skip-permissions \
          ${ENGINE_ISOLATION_ARGS[@]+"${ENGINE_ISOLATION_ARGS[@]}"} \
          ${ENGINE_IMPL_ARGS[@]+"${ENGINE_IMPL_ARGS[@]}"} \
          -p \
          --output-format json || rc=$?
      fi
    fi

    session_health "$log_file" "$mode" "$reread_from"

    # Stop pode nao disparar em erro, timeout ou Ctrl-C. Registre a tentativa e
    # reconcilie o transcript disponivel antes de decidir retry ou abort.
    if [ -n "${RALPH_RUN_ID:-}" ]; then
      python3 "$TELEMETRY_BIN" record --run-id "$RALPH_RUN_ID" --root "$PWD" \
        --engine "$ENGINE" --log "$log_file" --rc "$rc" > /dev/null 2>&1 || true
    fi

    # Ctrl-C (130) ou SIGTERM (143) sao decisao de quem esta olhando a tela, nao
    # falha de implementacao. Sem isto o gate 0 trata a interrupcao como fase
    # ruim e abre um ciclo de correcao: o usuario aperta Ctrl-C e o ralph
    # responde subindo OUTRA sessao.
    if [ "$rc" -eq 130 ] || [ "$rc" -eq 143 ]; then
      echo
      fail "Execucao interrompida (sinal $rc). Abortando o run."
      if [ -n "$(git status --porcelain)" ]; then
        fail "O trabalho parcial ficou na arvore. Antes de rodar de novo:"
        fail "    commite como 'feat(phase-${RALPH_PHASE_NUM:-N}): ${RALPH_PHASE_TITLE:-<titulo>}' (o ralph revalida a fase contra HEAD, sem sessao)"
        fail "    ou 'git checkout -- . && git clean -fd' (descarta)"
      fi
      exit "$rc"
    fi

    local reset_epoch
    if reset_epoch=$(detect_usage_limit "$log_file"); then
      # O retry usa o mesmo caminho de log. Guarde a tentativa anterior para
      # reconciliar uso tardio mesmo quando o Stop nao tiver disparado.
      cp "$log_file" "${log_file%.log}.limit-$((LIMIT_WAITS + 1)).log" 2> /dev/null || true
      wait_for_reset "$reset_epoch"
      continue
    fi

    # Erro passageiro: a MESMA sessao de novo, com backoff, sem consumir ciclo
    # de correcao (invariante 4, como o limite de uso). Sessao de leitura muda
    # para o modelo de implementacao a partir da 2a re-execucao: "at capacity"
    # costuma ser do modelo, e o de implementacao acabou de responder.
    if detect_transient_error "$log_file" "$rc"; then
      transient=$((transient + 1))
      cp "$log_file" "${log_file%.log}.transient-$transient.log" 2> /dev/null || true
      if [ "$transient" -gt "$MAX_TRANSIENT_RETRIES" ]; then
        fail "Erro do provedor persistiu apos $MAX_TRANSIENT_RETRIES re-execucoes ($mode): $(transient_error_line "$log_file")"
        ENGINE_TRANSIENT_EXHAUSTED=1
        [ "$rc" -eq 0 ] && rc=1
        return "$rc"
      fi
      cap=600
      [ "$TRANSIENT_BACKOFF" -gt "$cap" ] && cap=$TRANSIENT_BACKOFF
      # Expoente limitado: com muitas re-execucoes o shift estouraria o inteiro.
      shift_by=$((transient - 1))
      [ "$shift_by" -gt 10 ] && shift_by=10
      delay=$((TRANSIENT_BACKOFF << shift_by))
      [ "$delay" -gt "$cap" ] && delay=$cap
      warn "Erro passageiro do provedor ($mode): $(transient_error_line "$log_file")"
      warn "Re-execucao $transient/$MAX_TRANSIENT_RETRIES da MESMA sessao em $(format_duration "$delay") — nao consome ciclo de correcao"
      if [ "$read_only" -eq 1 ] && [ "$transient" -ge 2 ] && [ "$ENGINE_FORCE_FALLBACK" -eq 0 ] \
        && [ "$ENGINE_VERIFY_APPEAL" -eq 0 ]; then
        model_args=(${ENGINE_VERIFY_FALLBACK_ARGS[@]+"${ENGINE_VERIFY_FALLBACK_ARGS[@]}"})
        warn "Sessao $mode passa para o modelo de implementacao ($VERIFY_FALLBACK_MODEL)"
      fi
      [ "$delay" -gt 0 ] && sleep "$delay"
      continue
    fi

    return "$rc"
  done
}

# ---------------------------------------------------------------------------
# Gates
# ---------------------------------------------------------------------------

# Gate 0 — o engine terminou de verdade?
# Preenche GATE_CAUSE quando vermelho.
GATE_CAUSE=""

session_timeout_cause() {
  printf '%s' "A sessao passou de RALPH_SESSION_TIMEOUT ($(format_duration "$SESSION_TIMEOUT")) e o ralph a encerrou. Causa mais comum: um comando esperando input que nunca chega (prompt de confirmacao, modo watch, servidor em primeiro plano). Rode testes e comandos do projeto com stdin fechado (< /dev/null) e nunca em modo interativo."
}

gate0_engine_finished() {
  local log_file="$1" rc="$2"

  # Antes do JSON do claude: a sessao morta pelo watchdog nunca emite resultado,
  # e "terminou sem emitir um resultado" esconderia o motivo.
  if [ "$SESSION_TIMED_OUT" -eq 1 ]; then
    GATE_CAUSE="$(session_timeout_cause) Ultimas linhas do output:"$'\n'"$(engine_tail "$log_file" 40)"
    state_gate 0 fail
    return 1
  fi

  if [[ "$ENGINE" == "claude" ]]; then
    if ! grep -qF '"type":"result"' "$log_file" && ! grep -qF '"type": "result"' "$log_file"; then
      GATE_CAUSE="O engine terminou sem emitir um resultado. Ultimas linhas do output:"$'\n'"$(engine_tail "$log_file" 40)"
      state_gate 0 fail
      return 1
    fi
    if grep -qE '"is_error"[[:space:]]*:[[:space:]]*true' "$log_file"; then
      GATE_CAUSE="O engine reportou is_error=true. Ultimas linhas do output:"$'\n'"$(engine_tail "$log_file" 40)"
      state_gate 0 fail
      return 1
    fi
  fi

  if [ "$rc" -ne 0 ]; then
    GATE_CAUSE="O engine saiu com codigo $rc. Ultimas linhas do output:"$'\n'"$(engine_tail "$log_file" 40)"
    state_gate 0 fail
    return 1
  fi

  state_gate 0 pass
  return 0
}

# Caminhos que as tasks julgadas da fase citam entre crases e que o .gitignore
# exclui. Num run real toda a entrega de uma fase ficava num diretorio ignorado,
# privado por regra da feature: o ralph disse duas vezes "a sessao nao escreveu
# nada" com os arquivos criados, e a trava de ciclo sem mudanca pararia a fase
# se o gate 3 reprovasse. So o citado entra: o resto da arvore ignorada e cache
# de teste, dependencia e build, que mudam a cada suite sem ser entrega. Task
# sobre o proprio .gitignore cita padroes (`out/`, `node_modules/`), nao entrega.
phase_cited_ignored_paths() {
  local phase_file="$1"
  [ -n "$phase_file" ] && [ -f "$PHASES_DIR/$phase_file" ] || return 0
  awk '
    /^[[:space:]]*- \[[ x]\]/ {
      t = $0
      sub(/^[[:space:]]*- \[[ x]\][[:space:]]*/, "", t)
      gsub(/\*\*/, "", t)
      keep = (t !~ /^\(manual\)/ && t !~ /\.gitignore/)
      block = 1
      if (keep) print
      next
    }
    /^[^[:space:]]/ { block = 0; next }
    block && keep { print }
  ' "$PHASES_DIR/$phase_file" \
    | grep -oE '`[^`]+`' | tr -d '`' \
    | grep -E '^[A-Za-z0-9._@+/-]+$' \
    | grep -vE '^[/-]|(^|/)\.\.(/|$)' \
    | sed -e 's#^\./##' -e 's#/*$##' \
    | grep -vE '^$|^(\.git|\.phases|\.harness)(/|$)' \
    | sort -u \
    | git check-ignore --stdin 2> /dev/null || true
}

# Um caminho de phase_cited_ignored_paths por linha, com o tipo na frente:
# file, dir, absent ou big. big e diretorio com mais de IGNORED_SIG_MAX_FILES
# arquivos — dependencia que a fase so cita no .gitignore, como node_modules/ —
# e entra na assinatura so pelo nome.
IGNORED_SIG_MAX_FILES=500

phase_cited_ignored_entries() {
  local p n
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ -f "$p" ]; then
      echo "file $p"
    elif [ -d "$p" ]; then
      n=$(find "$p" -type f 2> /dev/null | head -n $((IGNORED_SIG_MAX_FILES + 1)) | wc -l | tr -d ' ') || true
      if [ "${n:-0}" -gt "$IGNORED_SIG_MAX_FILES" ]; then
        echo "big $p"
      else
        echo "dir $p"
      fi
    else
      echo "absent $p"
    fi
  done < <(phase_cited_ignored_paths "$1")
}

cited_ignored_signature() {
  local kind p
  while read -r kind p; do
    case "$kind" in
      file) sha256sum "$p" 2> /dev/null || true ;;
      dir) { find "$p" -type f -print0 2> /dev/null | sort -z | xargs -0 -r sha256sum 2> /dev/null; } || true ;;
      *) echo "$kind $p" ;;
    esac
  done < <(phase_cited_ignored_entries "$CUR_PHASE_FILE")
}

# Assinatura da arvore: rastreados (status + diff), nao-rastreados (conteudo) e
# os ignorados que a fase cita (conteudo). Sem mutar o index.
tree_signature() {
  {
    git status --porcelain
    git diff HEAD
    git ls-files --others --exclude-standard -z | xargs -0 -r sha256sum 2> /dev/null
    cited_ignored_signature
  } 2> /dev/null | sha256sum | cut -c1-16
}

# Gate 1 — esta sessao escreveu codigo?
#
# SINAL, nao veredito. Uma fase pode ja estar implementada antes da sessao
# (tasks `[x]`, run anterior commitada, dev implementou a mao). Nesse caso o
# engine correto NAO escreve nada, e reprovar aqui seria um falso negativo:
# so os gates 2 e 3 sabem se o codigo esta completo.
#
# O retorno alimenta a causa do ciclo de correcao ("a sessao nao escreveu
# nada") quando algum gate posterior reprova.
gate1_session_wrote() {
  local sig_before="$1"
  [ "$(tree_signature)" != "$sig_before" ]
}

# Ferramentas que a sessao de trabalho (impl, audit) chamou. No codex, as marcas
# que o `codex exec` imprime a cada chamada: shell, patch, MCP (a linha de
# subida do servidor, "mcp: nome ready", nao conta) e o hook PreToolUse que o
# plugin instala, que pega qualquer outra. Vazio quando o log nao traz o sinal:
# formato desconhecido nao acusa ninguem.
session_tool_calls() {
  local log_file="$1"
  if [[ "$ENGINE" == "codex" ]]; then
    grep -qx 'codex' "$log_file" 2> /dev/null || return 0
    grep -cE '^(exec|apply patch|hook: PreToolUse)$|^mcp: [^ ]+/[^ ]+ ' \
      "$log_file" 2> /dev/null || true
  else
    claude_tool_turns "$log_file"
  fi
}

# Sessao que terminou limpa sem chamar nenhuma ferramenta: o modelo respondeu ao
# prompt e nao abriu o projeto. Num run real um modelo fez isso em fases
# seguidas, em segundos, com um texto educado ("posso ajudar com a revisao...")
# que nenhum padrao de recusa pega; o ralph abria ciclos de correcao, e
# reescrever o plano nao adiantou. Medido depois, com o mesmo prompt: aquele
# modelo trabalhou em 1 de 57 sessoes; quatro outros do mesmo provedor, em 17 de
# 17. Por isso a fase para na primeira e a causa manda trocar o modelo.
# Contestacao conta como trabalho: quem julga e o gate 3.
session_did_nothing() {
  local log_file="$1"
  [ -z "$(session_contests "$log_file")" ] && [ "$(session_tool_calls "$log_file")" = "0" ]
}

no_action_cause() {
  local phase_num="$1" other=codex models=""
  if [[ "$ENGINE" == "codex" ]]; then
    other=claude
    models=$(codex_listed_models "$MODEL")
  fi
  echo "A sessao respondeu sem chamar nenhuma ferramenta: ${MODEL:-o modelo default da engine} ($ENGINE) nao leu nem alterou nada do projeto."
  echo "O problema e o modelo, nao o plano: outra sessao igual tende a dar no mesmo, entao a fase nao ganha ciclo de correcao. Nao reescreva as tasks por isso."
  echo "Rode a fase com outro modelo: --model <id> --from $phase_num --to $phase_num${models:+ (esta conta tem: $models)}"
  echo "ou com a outra engine: --engine $other --from $phase_num --to $phase_num"
}

# Assinatura do CONTEUDO da arvore (rastreados + nao-rastreados fora do
# .gitignore, mais os ignorados que a fase cita), sem olhar o commit: o mesmo
# codigo antes e depois do commit_phase da a mesma assinatura. Usa uma copia do
# index (o stat cache evita re-hashear o repo inteiro); o index real nao muda.
content_signature() {
  local idx real tree=""
  real=$(git rev-parse --git-path index 2> /dev/null) || return 0
  mkdir -p "$STATE_DIR"
  idx="$STATE_DIR/gate2-signature.index"
  rm -f "$idx"
  [ -f "$real" ] && cp "$real" "$idx" 2> /dev/null
  if GIT_INDEX_FILE="$idx" git add -A > /dev/null 2>&1; then
    tree=$(GIT_INDEX_FILE="$idx" git write-tree 2> /dev/null || true)
  fi
  rm -f "$idx"
  [ -n "$tree" ] || return 0
  printf '%s-%s\n' "$tree" "$(cited_ignored_signature 2> /dev/null | sha256sum | cut -c1-16)"
}

# Gate 2 — a suite do projeto passa, rodada PELO ralph (fora da sessao do agente)?
#
# Codigo identico ao da ultima suite verde deste run: reaproveita o resultado.
# Num run real o gate 2 levou 96 dos 167 minutos do run (15 execucoes de ~6,4 min),
# e na fase 11 rodou duas vezes sobre o mesmo codigo da fase 10 — a fase so de
# verificacao contra HEAD e, depois, a correcao que nao escreveu nada.
# RALPH_GATE2_REUSE=0 roda sempre.
gate2_tests_pass() {
  local test_log="$1" sig=""

  if [ -z "$TEST_CMD" ]; then
    state_gate 2 skip
    return 0
  fi

  if [ "$GATE2_REUSE" != "0" ]; then
    sig=$(content_signature)
    if [ -n "$sig" ] && [ "$sig" = "$GATE2_GREEN_SIG" ]; then
      GATE2_REUSED=$((GATE2_REUSED + 1))
      printf 'Gate 2 reaproveitado: o codigo (assinatura %s) e identico ao da suite verde em %s\n' \
        "$sig" "$GATE2_GREEN_LOG" > "$test_log"
      success "Gate 2 — suite verde reaproveitada: codigo identico ao da ultima execucao ($GATE2_GREEN_LOG)"
      state_log test "$GATE2_GREEN_LOG"
      state_gate 2 pass
      return 0
    fi
  fi

  log "Gate 2 — rodando a suite do projeto: $TEST_CMD"
  state_gate 2 run
  state_log test "$test_log"
  local rc=0
  # < /dev/null: teste via container (docker compose exec) anexa stdin e
  # consumiria o stream de quem chamou, alem de poder travar esperando input.
  bash -c "$TEST_CMD" < /dev/null > "$test_log" 2>&1 || rc=$?

  if [ "$rc" -ne 0 ]; then
    GATE_CAUSE="O comando de teste do projeto ('$TEST_CMD') falhou com codigo $rc. Saida:"$'\n'"$(tail -n 200 "$test_log")"
    state_gate 2 fail
    return 1
  fi

  success "Gate 2 — suite verde"
  state_gate 2 pass
  # A assinatura de ANTES da suite: e o codigo que ela testou.
  if [ -n "$sig" ]; then
    GATE2_GREEN_SIG="$sig"
    GATE2_GREEN_LOG="$test_log"
  fi
  return 0
}

# Gate 3 — sessao verificadora independente, read-only, task a task.
# O gate final: roda em toda fase por default (always). Modo auto economiza,
# rodando so quando o veredito do gate 2 nao basta:
#   - a sessao nao escreveu nada (claim "ja implementada" — so a verificacao
#     independente confirma isso sem confiar na palavra do engine)
#   - ciclo de correcao (a fase ja reprovou uma vez)
#   - gate 2 desabilitado (sem suite, o verificador e o unico gate)
# GATE3_RAN diz ao caminho "ja implementada" quais gates de fato validaram HEAD.
GATE3_RAN=0

# Onde o codex grava a mensagem final da sessao (-o), impl ou verificador. Ao
# lado do log.
last_message_file() {
  printf '%s\n' "${1%.log}.last.txt"
}

# Mensagem final da sessao: o -o do codex, o .result do JSON do claude. Vazio
# quando a engine nao deixou nenhuma (crash, timeout, claude sem jq).
session_final_message() {
  local log_file="$1" last
  last=$(last_message_file "$log_file")
  if [ -s "$last" ]; then
    cat "$last"
  elif [[ "$ENGINE" == "claude" ]] && command -v jq > /dev/null 2>&1; then
    jq -r 'select(.type == "result") | .result // empty' "$log_file" 2> /dev/null || true
  fi
}

# Linhas RALPH-CONTEST da sessao. Sem mensagem final, le o log: o exemplo do
# prompt (`TASK <n>`) nao casa com `TASK [0-9]+`. No JSON do claude (sem jq) a
# linha termina no primeiro \n escapado ou na aspa que fecha a string.
session_contests() {
  local log_file="$1" msg
  msg=$(session_final_message "$log_file")
  {
    if [ -n "$msg" ]; then
      printf '%s\n' "$msg" | grep -oE 'RALPH-CONTEST: TASK [0-9]+.*'
    elif [[ "$ENGINE" == "claude" ]]; then
      grep -oE 'RALPH-CONTEST: TASK [0-9]+[^"]*' "$log_file" 2> /dev/null | sed -E 's/\\n.*//; s/\\$//'
    else
      grep -oE 'RALPH-CONTEST: TASK [0-9]+.*' "$log_file" 2> /dev/null
    fi
  } | awk '!seen[$0]++' | head -n 20 || true
}

# O .result do JSON do claude, decodificado: a mensagem final do verificador,
# que o codex grava com -o. Em awk para nao depender de jq no gate 3.
claude_json_result() {
  awk '
    match($0, /"result"[ \t]*:[ \t]*"/) {
      s = substr($0, RSTART + RLENGTH); out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\") {
          i++; c = substr(s, i, 1)
          if (c == "n") c = "\n"; else if (c == "t") c = "\t"
        } else if (c == "\"") {
          break
        }
        out = out c
      }
      res = out
    }
    END { if (res != "") print res }
  ' "$1" 2> /dev/null || true
}

# Leituras da sessao verificadora: blocos `exec` no transcript do codex (todo
# acesso a arquivo passa pelo shell), turnos alem do primeiro no JSON do claude
# (cada rodada de ferramenta abre um turno). Vazio quando o log nao traz o
# sinal — formato que o ralph nao reconhece nao recusa veredito nenhum.
verify_session_reads() {
  local log_file="$1"
  if [[ "$ENGINE" == "codex" ]]; then
    grep -qx 'codex' "$log_file" 2> /dev/null || return 0
    grep -cx 'exec' "$log_file" 2> /dev/null || true
  else
    claude_tool_turns "$log_file"
  fi
}

claude_tool_turns() {
  local turns
  turns=$(grep -oE '"num_turns"[[:space:]]*:[[:space:]]*[0-9]+' "$1" 2> /dev/null \
    | tail -n 1 | grep -oE '[0-9]+$') || true
  [ -n "$turns" ] && echo $((turns - 1))
  return 0
}

gate3_verify_uncached() {
  local phase_file="$1" cycle="$2" session_wrote="$3"
  local verify_log="$LOG_DIR/${phase_file%.md}.verify-${cycle}.log"

  GATE3_RAN=0
  GATE3_NO_VERDICT=0

  case "$VERIFY_MODE" in
    off)
      log "Gate 3 pulado (--no-verify)"
      state_gate 3 skip
      return 0
      ;;
    auto)
      if [ "$cycle" -eq 1 ] && [ "$session_wrote" -eq 1 ] && [ -n "$TEST_CMD" ]; then
        log "Gate 3 pulado: a sessao escreveu codigo e a suite passou (RALPH_VERIFY=always para rodar sempre)"
        state_gate 3 skip
        return 0
      fi
      ;;
  esac

  local total expected judged manual n_manual=0
  total=$(grep -cE '^[[:space:]]*- \[[ x]\]' "$PHASES_DIR/$phase_file" || true)
  judged=$(phase_judged_positions "$phase_file")
  expected=$(printf '%s\n' "$judged" | grep -c . || true)
  manual=$(phase_manual_positions "$phase_file")
  [ -n "$manual" ] && n_manual=$(printf '%s\n' "$manual" | grep -c .)

  if [ "$total" -eq 0 ]; then
    warn "Gate 3 pulado: a fase nao declara nenhuma task '- [ ]'"
    state_gate 3 skip
    return 0
  fi

  if [ "$expected" -eq 0 ]; then
    warn "Gate 3 pulado: toda task da fase ($total) e (manual) — nada no codigo a julgar"
    state_gate 3 skip
    return 0
  fi

  GATE3_RAN=1
  if [ "$ENGINE_VERIFY_APPEAL" -eq 1 ]; then
    log "Gate 3 — recurso: sessao verificadora nova ($expected tasks, modelo: $VERIFY_FALLBACK_MODEL${EFFORT:+, effort: $EFFORT})"
  else
    log "Gate 3 — sessao verificadora independente ($expected tasks${VERIFY_MODEL:+, modelo: $VERIFY_MODEL}${VERIFY_EFFORT:+, effort: $VERIFY_EFFORT})"
  fi
  state_gate 3 run

  local prompt_file verdict_src last_msg engine_rc=0
  prompt_file=$(build_verify_prompt "$phase_file" "$cycle")
  # Logs sobrevivem ao re-run com o mesmo nome: a mensagem final de um run
  # anterior nao pode passar pelo veredito deste.
  last_msg=$(last_message_file "$verify_log")
  rm -f "$last_msg"
  run_engine "$prompt_file" "$verify_log" verify || engine_rc=$?
  if [[ "$ENGINE" == "claude" ]]; then
    claude_json_result "$verify_log" > "$last_msg"
  fi

  # A mensagem final quando existe (codex -o, .result do claude); o log inteiro
  # senao.
  verdict_src="$verify_log"
  [ -s "$last_msg" ] && verdict_src="$last_msg"

  local task_lines
  task_lines=$(sed 's/^[[:space:]]*//' "$verdict_src" | grep -E '^TASK [0-9]+: (DONE|INCOMPLETE|NOT-CODE)' || true)

  # Sem veredito nao e reprovacao: ninguem julgou o codigo. Retorno 2, que o
  # memo nao guarda e o ciclo de correcao nao recebe — a sessao de correcao nao
  # tem o que corrigir num verificador que nao respondeu.
  if [ -z "$task_lines" ]; then
    GATE3_NO_VERDICT=1
    GATE_CAUSE=""
    [ "$SESSION_TIMED_OUT" -eq 1 ] && GATE_CAUSE="$(session_timeout_cause)"$'\n'
    if [ "$engine_rc" -ne 0 ]; then
      GATE_CAUSE="${GATE_CAUSE}A sessao do verificador falhou (exit $engine_rc) antes de julgar a fase — falha de infra (provedor, rede, cota), nao das tasks. Ultimas linhas do verificador:"$'\n'"$(engine_tail "$verify_log" 40)"
    else
      GATE_CAUSE="${GATE_CAUSE}O verificador independente nao emitiu nenhuma linha 'TASK <n>: DONE|INCOMPLETE|NOT-CODE' — o codigo nao foi julgado. Ultimas linhas do verificador:"$'\n'"$(engine_tail "$verify_log" 40)"
    fi
    state_gate 3 fail
    return 2
  fi

  # Veredito sem leitura nao julgou o codigo: o prompt so traz a fase, e todo
  # DONE ou INCOMPLETE sai de algum arquivo. Num run real, numa fase
  # revalidada contra HEAD, o verificador rodou zero comandos e devolveu 11/11
  # DONE em 8s. NOT-CODE nao depende de leitura e passa.
  local reads
  reads=$(verify_session_reads "$verify_log")
  if [ "$reads" = "0" ] && printf '%s\n' "$task_lines" | grep -qE '^TASK [0-9]+: (DONE|INCOMPLETE)'; then
    GATE3_NO_VERDICT=1
    GATE_CAUSE="O verificador emitiu veredito sem ler nenhum arquivo — o codigo nao foi julgado. Linhas emitidas:"$'\n'"$task_lines"
    warn "Gate 3 — veredito emitido sem nenhuma leitura de arquivo; descartado"
    state_gate 3 fail
    return 2
  fi

  # Consolida por NUMERO da task, nao por linha. Sem o -o (codex antigo, ou
  # engine que falhou antes de gravar) o veredito sai do log, onde o `codex
  # exec` reimprime a ultima mensagem depois do resumo de tokens: o bloco TASK
  # aparece duas vezes, e contar linhas cruas reprovaria toda fase por
  # "cobertura incompleta". INCOMPLETE em qualquer emissao vence DONE — na
  # duvida, incompleto, igual a instrucao dada ao verificador.
  local verdicts
  verdicts=$(printf '%s\n' "$task_lines" | awk '{
      n = $2; sub(":", "", n);
      v = ($0 ~ /INCOMPLETE/) ? "INCOMPLETE" : ($0 ~ /NOT-CODE/) ? "NOT-CODE" : "DONE";
      if (!(n in seen) || v == "INCOMPLETE") { seen[n] = v }
    }
    END { for (n in seen) { print n": "seen[n] } }' | sort -n)

  # Veredito para task (manual) nao foi pedido: descarta, nunca reprova. Mesmo
  # listada fora, o verificador ve a fase inteira e as vezes julga assim mesmo.
  if [ -n "$manual" ]; then
    verdicts=$(printf '%s\n' "$verdicts" | awk -v man=" $(printf '%s ' $manual)" '{
        n = $1; sub(":", "", n);
        if (index(man, " " (n + 0) " ") == 0) { print }
      }')
  fi

  local parsed
  parsed=$(printf '%s\n' "$verdicts" | grep -c . || true)

  # Task fora da lista pedida e emissao malformada: o verificador inventou indice.
  local out_of_range
  out_of_range=$(printf '%s\n' "$verdicts" | awk -v ok=" $(printf '%s ' $judged)" '{
      n = $1; sub(":", "", n);
      if (n != "" && index(ok, " " (n + 0) " ") == 0) { print }
    }')

  if [ -n "$out_of_range" ]; then
    local asked="1..$total"
    [ "$n_manual" -gt 0 ] && asked=$(printf '%s\n' "$judged" | paste -sd, - | sed 's/,/, /g')
    GATE_CAUSE="O verificador emitiu indices de task fora da lista pedida ($asked):"$'\n'"$out_of_range"$'\n'"Linhas originais:"$'\n'"$task_lines"
    state_gate 3 fail
    return 1
  fi

  # Indices dentro do intervalo: da para espelhar o veredito task a task no painel.
  state_tasks_verdicts "${CUR_SEQ:-0}" "$verdicts"

  if [ "$parsed" -ne "$expected" ]; then
    GATE_CAUSE="O verificador cobriu $parsed de $expected tasks — cobertura incompleta. Veredito por task:"$'\n'"$verdicts"
    state_gate 3 fail
    return 1
  fi

  # Reporta a LINHA ORIGINAL da task incompleta, nao o veredito consolidado: o
  # texto depois do travessao ("— falta o teste X") e a causa que vai no prompt
  # de correcao.
  local incomplete
  incomplete=$(printf '%s\n' "$verdicts" \
    | awk '/INCOMPLETE/ { n = $1; sub(":", "", n); print n }' \
    | while read -r task_num; do
        [ -n "$task_num" ] || continue
        printf '%s\n' "$task_lines" | grep -m1 -E "^TASK $task_num: INCOMPLETE" || true
      done)

  # NOT-CODE nao reprova, mas tambem nao e um "confirmado": e trabalho que
  # continua pendente do lado de fora do repositorio. Sai no relatorio para que
  # quem abre o PR saiba o que ainda lhe cabe.
  local not_code n_not_code=0
  not_code=$(printf '%s\n' "$verdicts" | awk '/NOT-CODE/ { n = $1; sub(":", "", n); print n }')
  [ -n "$not_code" ] && n_not_code=$(printf '%s\n' "$not_code" | grep -c .)

  if [ -n "$incomplete" ]; then
    GATE_CAUSE="O verificador independente encontrou tasks incompletas:"$'\n'"$incomplete"
    state_gate 3 fail
    return 1
  fi

  local manual_note=""
  [ "$n_manual" -gt 0 ] && manual_note=" (+$n_manual manual, fora do gate)"

  if [ -n "$not_code" ]; then
    success "Gate 3 — $((parsed - n_not_code))/$expected tasks confirmadas no codigo$manual_note"
    warn "Gate 3 — $n_not_code task(s) fora do codigo, pendentes de quem conduz:"
    local task_num
    while read -r task_num; do
      [ -n "$task_num" ] || continue
      printf '%s\n' "$task_lines" | grep -m1 -E "^TASK $task_num: NOT-CODE" | sed 's/^/    /' || true
    done <<< "$not_code"
  else
    success "Gate 3 — $parsed/$expected tasks confirmadas no codigo$manual_note"
  fi

  state_gate 3 pass
  return 0
}

# Memo do gate 3, por assinatura de arvore. Invalidado a cada fase em run_phase:
# uma fase que fecha sem commitar deixa HEAD e arvore intactos, e sem o reset a
# fase seguinte herdaria o veredito da anterior.
GATE3_MEMO_CODE_SIG=""
GATE3_MEMO_EVIDENCE_SIG=""
GATE3_MEMO_RC=0
GATE3_MEMO_CAUSE=""
GATE3_MEMO_RAN=0
# 1 quando o gate 3 terminou sem veredito (verificador nao respondeu). Lido por
# run_phase: nao abre ciclo de correcao.
GATE3_NO_VERDICT=0
# 1 depois do recurso da fase: um por fase, como o juiz por contestacao.
GATE3_APPEALED=0

gate3_memo_reset() {
  GATE3_MEMO_CODE_SIG=""
  GATE3_MEMO_EVIDENCE_SIG=""
  GATE3_MEMO_RC=0
  GATE3_MEMO_CAUSE=""
  GATE3_MEMO_RAN=0
  GATE3_APPEALED=0
}

# Fase operacional: a propria fase se declara com `**Operational phase**` numa
# linha sozinha. Sao as fases de close out — rodar formatador, build, a suite —
# em que quase nada e afirmacao sobre o codigo. Ali o gate 3 nao tem o que
# julgar, e reprovar abre um ciclo de correcao sem nada a corrigir: o veredito
# passaria a depender de o verificador classificar certo N vezes seguidas.
#
# Declarado, nao inferido: contar quantas tasks vieram NOT-CODE faria o destino
# da fase depender do mesmo verificador que ja se mostrou instavel. Quem escreve
# o plano sabe se a fase e operacional; o ralph so le a declaracao.
#
# O gate 3 continua rodando e reportando — perde o poder de reprovar, nao a voz.
# Quem garante corretude nessa fase e o gate 2, que roda a suite fora do agente.
phase_is_operational() {
  grep -qE '^[[:space:]]*\*\*Operational phase\*\*' "$PHASES_DIR/$1" 2>/dev/null
}

# Fase so de verificacao: `**Check-only phase**` numa linha sozinha. E a fase de
# fechamento que so afirma estado ("nenhuma migration a mais", "o sw.js nao cita
# storage"): o codigo ja esta em HEAD e nao ha o que escrever. O ralph roda os
# gates 2 e 3 contra HEAD antes de abrir sessao; so abre se reprovar. Num run
# real a sessao nao escreveu nada e custou 2,4M tokens de input,
# subagents inclusive, para chegar no mesmo veredito.
#
# Declarado, nao inferido, pelo mesmo motivo da fase operacional. Diferente
# dela, o gate 3 mantem o poder de reprovar: a fase so pula a sessao.
phase_is_check_only() {
  grep -qE '^[[:space:]]*\*\*Check-only phase\*\*' "$PHASES_DIR/$1" 2>/dev/null
}

# Fase ja commitada neste branch com a mensagem que o ralph usa. Acontece quando
# o run e retomado depois de uma fase fechada fora dele — alguem commitou a mao o
# trabalho de uma fase que travou —, ou quando o plano mudou e zerou o
# .progress. Num run real o commit manual estava la e o ralph
# abriu uma sessao inteira para ela nao escrever nada. Os gates contra HEAD
# decidem: a mensagem do commit so escolhe o caminho, nunca aprova.
# Sem -q: com pipefail, o grep que sai no primeiro match mata o git log com
# SIGPIPE e o pipeline "falha" justamente quando achou.
phase_committed() {
  git log -n 500 --format=%s 2> /dev/null | grep -xF "feat(phase-$1): $2" > /dev/null
}

# O gate 3 e uma funcao do codigo: bytes identicos tem que dar o mesmo veredito.
# Codigo e evidencia usam assinaturas separadas: evidencia nova invalida o memo,
# sem apagar uma reprovacao para os mesmos bytes que exige recurso.
# Sem memo, um ciclo de correcao que nao escreveu nada paga OUTRA sessao de
# verificacao para julgar exatamente os mesmos bytes — e verificador fraco muda
# de ideia. Num run real tres NOT-CODE viraram dois DONE e um
# INCOMPLETE sem uma linha mudar, e esse INCOMPLETE reprovou a fase.
gate3_independent_verify() {
  local phase_file="$1" cycle="$2" session_wrote="$3"
  local code_sig evidence_sig evidence_changed=0 rc=0
  GATE3_NO_VERDICT=0

  # Codigo e evidencia sao estados distintos: evidencia nova invalida o memo,
  # mas nao apaga a reprovacao que pode exigir recurso para os mesmos bytes.
  code_sig=$(tree_signature)
  evidence_sig=$(printf '%s\n%s' "$PHASE_CONTESTS" "$PHASE_UNLOCKS" | sha256sum | cut -c1-16)

  if [ -n "$GATE3_MEMO_CODE_SIG" ] && [ "$code_sig" = "$GATE3_MEMO_CODE_SIG" ]; then
    [ "$evidence_sig" != "$GATE3_MEMO_EVIDENCE_SIG" ] && evidence_changed=1
    if [ "$GATE3_MEMO_RC" -ne 0 ] && [ "$GATE3_MEMO_RAN" -eq 1 ] && [ "$GATE3_APPEALED" -eq 0 ]; then
      gate3_appeal "$phase_file" "$cycle" "$session_wrote" "$code_sig" "$evidence_sig" "$evidence_changed" && return 0
      return 1
    fi
    if [ "$evidence_changed" -eq 0 ]; then
      GATE_CAUSE="$GATE3_MEMO_CAUSE"
      GATE3_RAN="$GATE3_MEMO_RAN"
      if [ "$GATE3_MEMO_RC" -eq 0 ]; then
        success "Gate 3 — codigo e contestacoes identicos ao ciclo anterior; veredito mantido (aprovado)"
        state_gate 3 pass
      else
        warn "Gate 3 — codigo e contestacoes identicos ao ciclo anterior; veredito mantido (reprovado), sem re-julgar"
        state_gate 3 fail
      fi
      return "$GATE3_MEMO_RC"
    fi
  fi

  gate3_verify_uncached "$phase_file" "$cycle" "$session_wrote" || rc=$?

  # Sem veredito: uma sessao verificadora nova, com o modelo de implementacao.
  # Nao quando o erro do provedor ja esgotou as re-execucoes — run_engine ja
  # tentou os dois modelos.
  if [ "$rc" -eq 2 ] && [ "$ENGINE_TRANSIENT_EXHAUSTED" -eq 0 ]; then
    local verify_log="$LOG_DIR/${phase_file%.md}.verify-${cycle}.log"
    cp "$verify_log" "${verify_log%.log}.no-verdict.log" 2> /dev/null || true
    warn "Gate 3 — o verificador terminou sem veredito; nova sessao verificadora (log anterior: ${verify_log%.log}.no-verdict.log)"
    ENGINE_FORCE_FALLBACK=1
    rc=0
    gate3_verify_uncached "$phase_file" "$cycle" "$session_wrote" || rc=$?
    ENGINE_FORCE_FALLBACK=0
  fi

  if [ "$rc" -ne 0 ] && phase_is_operational "$phase_file"; then
    warn "Gate 3 — fase declarada operacional (**Operational phase**); reporta, nao reprova"
    warn "Gate 3 — corretude desta fase fica por conta do gate 2 (suite do projeto). Pendente:"
    printf '%s\n' "$GATE_CAUSE" | sed 's/^/    /'
    GATE_CAUSE=""
    GATE3_NO_VERDICT=0
    rc=0
    state_gate 3 pass
  fi

  if [ "$rc" -eq 2 ]; then
    return 1
  fi

  GATE3_MEMO_CODE_SIG="$code_sig"
  GATE3_MEMO_EVIDENCE_SIG="$evidence_sig"
  GATE3_MEMO_RC="$rc"
  GATE3_MEMO_CAUSE="$GATE_CAUSE"
  GATE3_MEMO_RAN="$GATE3_RAN"
  return "$rc"
}

# Recurso: a correcao leu a reprovacao, conferiu o codigo e nao mudou nada. Sao
# duas leituras discordando, e o memo ficava com a do verificador barato. Se a
# correcao trouxer nova contestacao, o recurso recebe essa evidencia atualizada.
# Num run real ele leu as linhas 1-260 de um arquivo de 397,
# reprovou os metodos que nao chegou a ler, a correcao confirmou que estavam la,
# e a fase travou com o codigo certo. O mesmo codigo vai uma vez por fase a uma
# sessao verificadora nova, com o modelo e o effort de implementacao. Reprovar
# de novo e trava de verdade: as duas leituras concordam.
gate3_appeal() {
  local phase_file="$1" cycle="$2" session_wrote="$3"
  local code_sig="$4" evidence_sig="$5" evidence_changed="$6" rc=0 reason
  GATE3_APPEALED=1
  if [ "$evidence_changed" -eq 1 ]; then
    reason="contestacoes novas/evidencia atualizada"
  else
    reason="contestacoes identicas"
  fi
  warn "Gate 3 — a correcao nao mudou o codigo reprovado; recurso com o modelo de implementacao (motivo: $reason)"
  ENGINE_VERIFY_APPEAL=1
  gate3_verify_uncached "$phase_file" "$cycle" "$session_wrote" || rc=$?
  ENGINE_VERIFY_APPEAL=0

  # Recurso sem veredito nao julgou nada: vale a reprovacao que ja existia.
  if [ "$rc" -eq 2 ]; then
    warn "Gate 3 — recurso sem veredito; mantida a reprovacao anterior"
    GATE3_NO_VERDICT=0
    GATE_CAUSE="$GATE3_MEMO_CAUSE"
    GATE3_RAN="$GATE3_MEMO_RAN"
    state_gate 3 fail
    return 1
  fi

  if [ "$rc" -eq 0 ]; then
    success "Gate 3 — recurso aprovou: o verificador anterior reprovou o mesmo codigo"
  else
    warn "Gate 3 — recurso tambem reprovou: o modelo de implementacao confirma a reprovacao"
    GATE_CAUSE="O recurso com o modelo de implementacao julgou o mesmo codigo e tambem reprovou."$'\n'"$GATE_CAUSE"
  fi

  GATE3_MEMO_CODE_SIG="$code_sig"
  GATE3_MEMO_EVIDENCE_SIG="$evidence_sig"
  GATE3_MEMO_RC="$rc"
  GATE3_MEMO_CAUSE="$GATE_CAUSE"
  GATE3_MEMO_RAN="$GATE3_RAN"
  return "$rc"
}

# Juiz das contestacoes com o gate 2 vermelho. O gate 3 so roda com a suite
# verde, entao a contestacao "deixar a suite verde exige mexer no que a fase
# protege" nunca era julgada: o ciclo de correcao respeitava a trava, nao
# escrevia nada e o ralph encerrava o run com a fase travada. Em duas fases de
# um run real as duas contestacoes estavam certas, e a correcao feita a mao de
# manha foi exatamente a que a sessao descreveu.
#
# Mesma engine, modelo e travas de leitura do verificador. Cada contestacao e
# julgada uma vez por fase; no ultimo ciclo nao ha correcao que use o veredito.
PHASE_JUDGED=""
PHASE_UNLOCKS=""
PHASE_REFUSALS=""
JUDGE_NEW_UNLOCK=0
UNLOCK_NOTES=()

build_judge_prompt() {
  local phase_file="$1" cycle="$2" pending="$3" test_log="$4"
  local prompt_file="$PROMPT_DIR/${phase_file%.md}.judge-${cycle}.txt"
  local doc_dir active_plan_path context_phase_file cited_context

  doc_dir="$(dirname "$INPUT_FILE")"
  active_plan_path="$(cd "$doc_dir" && pwd -P)/$(basename "$INPUT_FILE")"
  context_phase_file="$PROMPT_DIR/${phase_file%.md}.judge-${cycle}.context.md"
  {
    cat "$PHASES_DIR/$phase_file"
    printf '\n%s\n' "$pending"
  } > "$context_phase_file"
  # Reuse the phase-context extractor. Include the pending contestations when
  # collecting BR/US IDs, since they can cite a rule absent from the phase.
  cited_context="$(phase_context "$context_phase_file" "$doc_dir" "$INPUT_FILE")"
  rm -f "$context_phase_file"

  {
    cat <<'JUDGE'
RALPH_JUDGE

Voce e um juiz independente. NAO escreva, edite ou crie nenhum arquivo.

## Situacao
A sessao que implementou a fase abaixo contestou tasks: diz que, como escritas,
elas estao erradas. A suite de testes do projeto terminou vermelha, e o
verificador das tasks so roda com a suite verde. Sem o seu julgamento a fase
trava: a sessao de correcao respeita o que a fase proibe tocar e nao tem como
deixar a suite verde.

## Contestacoes a julgar
JUDGE
    printf '%s\n' "$pending"
    cat <<'JUDGE'

## Plano ativo e trechos pertinentes
JUDGE
    printf 'Plano de fases ativo: `%s`\n' "$active_plan_path"
    printf 'Documentos da feature ativa: `%s`\n' "$(dirname "$active_plan_path")"
    printf 'Fatia da fase julgada: `%s/%s`\n' "$PHASES_DIR" "$phase_file"
    if [ -n "$cited_context" ]; then
      echo "Os trechos abaixo foram recortados dos documentos ao lado do plano ativo,"
      echo "usando os titulos e IDs citados pela fase ou pelas contestacoes pendentes."
      printf '%s\n' "$cited_context"
    else
      echo "Nenhum trecho citado foi encontrado nos documentos ao lado do plano ativo."
    fi
    echo
    echo "## Fim da saida da suite"
    echo '```'
    tail -n 80 "$test_log" 2> /dev/null || true
    echo '```'
    cat <<'JUDGE'

## O que decidir
Para cada contestacao, abra o que a evidencia cita e o que a suite reprovou:
- procede: a fase esta errada como a sessao diz, e deixar a suite verde exige
  mexer em algo que a fase protege (arquivo que ela proibe tocar, teste que ela
  manda passar sem mudanca) ou fazer diferente do que a task manda. Diga a menor
  mudanca que resolve, com o arquivo.
- nao procede: a evidencia nao confere, ou a suite fica verde sem mexer no que a
  fase protege. Diga o que a sessao de correcao deve fazer.

Emita EXATAMENTE uma linha por contestacao, com o numero da task contestada:

CONTEST TASK <n>: UPHELD — <arquivo>: <menor mudanca autorizada>
CONTEST TASK <n>: REJECTED — <o que voce viu e o que a sessao deve fazer>

## Regras
- Contestacao sem evidencia verificavel nao procede.
- A mudanca autorizada e a menor que deixa a suite verde: nunca apagar, pular ou
  esvaziar teste, e nunca afrouxar uma checagem alem do que o objetivo da task
  exige.
- Comece pelos arquivos que a evidencia cita e pelos testes que falharam. Leia
  cada arquivo ate o fim, uma vez; arquivo grande em trechos seguidos.
- Comece as consultas pelo caminho exato do plano ativo, pelos trechos citados
  acima e pelos caminhos/simbolos da contestacao.
- Nao execute buscas recursivas na raiz do repositorio (rg/grep em "." ou
  Glob "**/*"). Busque simbolos somente nos arquivos citados ou nos diretorios
  de codigo/testes pertinentes. Se faltar o caminho de um teste, procure seu
  nome nos diretorios de testes, sem ampliar a busca aos documentos de features.
- Para documentos, restrinja Read/Glob/Grep e comandos equivalentes ao diretorio da feature ativa
  indicado acima. Nao consulte documentos de outras features, nem pesquise o
  diretorio que reune todas as features, mesmo que contenham os mesmos simbolos ou IDs BR/US.
- Siga imports e dependencias do projeto quando precisar confirmar a evidencia.
- Nao use Glob para listar planos de fases ou documentos de outras features.
  Consulte somente o plano ativo e os arquivos pertinentes a evidencia.
- NAO rode build, testes, typecheck nem lint: a saida da suite esta acima.
- NAO leia codigo de dependencias de terceiros (node_modules, vendor, .venv).
- Lockfile so quando a contestacao ou a saida da suite o citar, e nunca
  inteiro: busque nele o nome de cada pacote citado.
- Nao emita nenhum outro texto alem das linhas CONTEST.

## Fase
JUDGE
    cat "$PHASES_DIR/$phase_file"
  } > "$prompt_file"

  echo "$prompt_file"
}

# contest_judge <phase_file> <cycle> — julga as contestacoes pendentes depois de
# um gate 2 vermelho. Alimenta PHASE_UNLOCKS/PHASE_REFUSALS para o prompt de
# correcao e liga JUDGE_NEW_UNLOCK quando liberou algo novo: o ciclo seguinte
# recebe outro prompt, entao nao escrever nada neste nao e fase travada.
contest_judge() {
  local phase_file="$1" cycle="$2"
  local judge_log="$LOG_DIR/${phase_file%.md}.judge-${cycle}.log"
  local test_log="$LOG_DIR/${phase_file%.md}.test-${cycle}.log"
  local pending n_pending prompt_file last_msg verdict_src lines judged_nums line num

  JUDGE_NEW_UNLOCK=0
  [ "$VERIFY_MODE" != "off" ] || return 0
  [ "$cycle" -lt "$MAX_CYCLES" ] || return 0

  # -F -x: contestacao e texto livre (caminho com \, colchete, ponto).
  if [ -n "$PHASE_JUDGED" ]; then
    pending=$(printf '%s\n' "$PHASE_CONTESTS" | grep . | grep -vxF -f <(printf '%s\n' "$PHASE_JUDGED" | grep .) || true)
  else
    pending=$(printf '%s\n' "$PHASE_CONTESTS" | grep . || true)
  fi
  [ -n "$pending" ] || return 0
  n_pending=$(printf '%s\n' "$pending" | grep -c .)

  log "Juiz — suite vermelha com contestacao: julgando $n_pending contestacao(oes)${VERIFY_MODEL:+ (modelo: $VERIFY_MODEL)}"
  prompt_file=$(build_judge_prompt "$phase_file" "$cycle" "$pending" "$test_log")
  last_msg=$(last_message_file "$judge_log")
  rm -f "$last_msg"
  run_engine "$prompt_file" "$judge_log" judge || true

  verdict_src="$judge_log"
  [ -s "$last_msg" ] && verdict_src="$last_msg"
  lines=$(sed 's/^[[:space:]]*//' "$verdict_src" | grep -E '^CONTEST TASK [0-9]+: (UPHELD|REJECTED)' | awk '!seen[$0]++' || true)

  if [ -z "$lines" ]; then
    warn "Juiz — nenhum veredito 'CONTEST TASK <n>: UPHELD|REJECTED'; contestacoes seguem sem julgamento (log: $judge_log)"
    return 0
  fi

  # Julgada e so a contestacao cuja task recebeu veredito: a que o juiz pulou
  # volta no proximo gate 2 vermelho.
  judged_nums=$(printf '%s\n' "$lines" | sed -E 's/^CONTEST TASK ([0-9]+):.*/\1/' | sort -u)
  while IFS= read -r line; do
    num=$(printf '%s\n' "$line" | sed -nE 's/^RALPH-CONTEST: TASK ([0-9]+).*/\1/p')
    if [ -n "$num" ] && grep -qx "$num" <<< "$judged_nums"; then
      PHASE_JUDGED=$(printf '%s\n%s\n' "$PHASE_JUDGED" "$line" | awk 'NF && !seen[$0]++')
    fi
  done <<< "$pending"

  local upheld refused
  upheld=$(printf '%s\n' "$lines" | grep -E '^CONTEST TASK [0-9]+: UPHELD' | sed -E 's/^CONTEST (TASK [0-9]+): UPHELD/\1: liberado pelo juiz/' || true)
  refused=$(printf '%s\n' "$lines" | grep -E '^CONTEST TASK [0-9]+: REJECTED' | sed -E 's/^CONTEST (TASK [0-9]+): REJECTED/\1: contestacao recusada pelo juiz/' || true)

  if [ -n "$upheld" ]; then
    success "Juiz — contestacao procede; o ciclo de correcao pode mexer no que a fase protegia:"
    printf '%s\n' "$upheld" | sed 's/^/    /'
    PHASE_UNLOCKS=$(printf '%s\n%s\n' "$PHASE_UNLOCKS" "$upheld" | awk 'NF && !seen[$0]++')
    JUDGE_NEW_UNLOCK=1
  fi
  if [ -n "$refused" ]; then
    warn "Juiz — contestacao nao procede; o ciclo de correcao recebe a recusa:"
    printf '%s\n' "$refused" | sed 's/^/    /'
    PHASE_REFUSALS=$(printf '%s\n%s\n' "$PHASE_REFUSALS" "$refused" | awk 'NF && !seen[$0]++')
  fi
  return 0
}

record_unlocks() {
  local phase_num="$1" line
  [ -n "$PHASE_UNLOCKS" ] || return 0
  while IFS= read -r line; do
    if [ -n "$line" ]; then
      UNLOCK_NOTES+=("Phase $phase_num: $line")
    fi
  done <<< "$PHASE_UNLOCKS"
}

# ---------------------------------------------------------------------------
# Execucao de fase
# ---------------------------------------------------------------------------

# Grava uma pagina de memoria, corpo na stdin: write_memory_page <pagina> <feature>.
# RALPH_MEMORY_CMD recebe a pagina em $1; sem ele, `ai-memory write-page`.
write_memory_page() {
  if [ -n "$MEMORY_CMD" ]; then
    bash -c "$MEMORY_CMD" ralph-memory "$1"
  else
    "$MEMORY_BIN" write-page --path "$1" --tier episodic --tag ralph --tag "$2" --body -
  fi
}

# Grava a fase como pagina de memoria, FORA do run agentico e sem LLM: no
# default, `ai-memory write-page` e um POST deterministico, sem sessao extra
# nem tool call que o agente pode esquecer de fazer. A pagina e upsert por
# caminho (ralph/<feature>/phase-NN.md): re-rodar com --from atualiza, nao
# duplica. Vale para as duas engines — as sessoes rodam isoladas dos hooks de
# memoria (resolve_hook_isolation), entao esta pagina e o registro do run.
#
# Chamada DEPOIS do commit: o SHA e o `git show --stat` sao da fase fechada.
save_memory() {
  local phase_file="$1" phase_num="$2" phase_title="$3" cycles="$4" duration="$5"

  [ "$MEMORY_ENABLED" = "1" ] || return 0

  local feature page mem_log
  feature=$(memory_feature_slug)
  page="ralph/$feature/$phase_file"
  mem_log="$LOG_DIR/${phase_file%.md}.memory.log"

  local body
  body="# $feature — Phase $phase_num: $phase_title

- Feature: \`$feature\` (plano: \`$INPUT_FILE\`)
- Commit: \`$(git rev-parse --short HEAD)\` em \`$(git rev-parse --abbrev-ref HEAD)\`
- Engine: $ENGINE (model: ${MODEL:-default}, effort: ${EFFORT:-default})
- Ciclos: $cycles de $MAX_CYCLES, $(format_duration "$duration")
- Registrado pelo ralph em $(date '+%Y-%m-%d %H:%M')

## Arquivos alterados

\`\`\`
$(git show --stat --format= HEAD | tail -n 41)
\`\`\`

## Plano da fase

$(cat "$PHASES_DIR/$phase_file")"

  local sink="ai-memory"
  [ -z "$MEMORY_CMD" ] || sink="RALPH_MEMORY_CMD"
  # Here-string, nao pipe: um comando que nao le a stdin nao derruba o printf
  # com SIGPIPE (com pipefail, a gravacao ok viraria falha).
  if write_memory_page "$page" "$feature" <<< "$body" > "$mem_log" 2>&1; then
    success "Memoria da fase gravada ($sink): $page"
  else
    warn "Falha ao gravar a memoria da fase ($sink; log: $mem_log) — fase segue valida"
  fi
}

commit_phase() {
  local phase_num="$1" phase_title="$2"
  git add -A
  if git diff --cached --quiet; then
    fail "Nada para commitar apos os gates — estado inesperado."
    return 1
  fi
  git commit -q -m "feat(phase-${phase_num}): ${phase_title}"
  log "Commit criado: feat(phase-${phase_num}): ${phase_title}"
}

commit_wip() {
  local phase_num="$1"
  [ -n "$(git status --porcelain)" ] || return 0
  git add -A
  git commit -q -m "wip(phase-${phase_num}): incomplete — see .phases/logs/"
  warn "Commit wip criado para a fase $phase_num — a proxima fase parte de arvore limpa"
}

# Contestacoes da fase corrente, de todos os ciclos: vao para o verificador e
# para o prompt de correcao. As de fases que fecharam verdes (o verificador
# aceitou a evidencia) saem no relatorio final para conferir antes do PR.
PHASE_CONTESTS=""
CONTEST_NOTES=()

record_contests() {
  local phase_num="$1" contests="$2" line
  [ -n "$contests" ] || return 0
  while IFS= read -r line; do
    if [ -n "$line" ]; then
      CONTEST_NOTES+=("Phase $phase_num: ${line#RALPH-CONTEST: }")
    fi
  done <<< "$contests"
}

# Logs de uma execucao anterior desta fase saem do caminho antes dela reabrir.
# Os nomes se repetem entre runs e entre features (phase-03.cycle-2.log), entao
# o ciclo 3 de uma feature de semana passada aparecia ao lado do ciclo 1 de hoje
# e parecia parte do run. Vao para logs/archive/<inicio deste run>/; ficam os 10
# arquivos mais recentes.
LOG_ARCHIVE_KEEP=10

archive_phase_logs() {
  local phase_file="$1" dest old
  compgen -G "$LOG_DIR/${phase_file%.md}.*" > /dev/null || return 0
  dest="$LOG_DIR/archive/$RUN_STAMP"
  mkdir -p "$dest"
  mv -f "$LOG_DIR/${phase_file%.md}."* "$dest"/
  ls -1d "$LOG_DIR/archive"/*/ 2> /dev/null | sort -r | tail -n +$((LOG_ARCHIVE_KEEP + 1)) \
    | while IFS= read -r old; do rm -rf "$old"; done
  log "Logs anteriores de ${phase_file%.md} arquivados em $dest/"
}

# Logs de fase que o plano atual nao tem: phase-12.* de uma feature anterior com
# mais fases. archive_phase_logs so move os da fase que vai rodar, entao estes
# ficavam ao lado do run novo para sempre — num projeto real, os de um run antigo junto com
# os do novo.
archive_orphan_logs() {
  local f base known dest moved=0
  known=$(manifest_entries | cut -d'|' -f1 | sed 's/\.md$//')
  dest="$LOG_DIR/archive/$RUN_STAMP"
  for f in "$LOG_DIR"/phase-*; do
    [ -f "$f" ] || continue
    base=$(basename "$f")
    base="${base%%.*}"
    if grep -qxF "$base" <<< "$known"; then
      continue
    fi
    mkdir -p "$dest"
    mv -f "$f" "$dest"/
    moved=$((moved + 1))
  done
  if [ "$moved" -gt 0 ]; then
    log "Logs de fases fora deste plano ($moved arquivo(s)) arquivados em $dest/"
  fi
}

# Relatorio de fase que falhou. cycles_run 0: falhou nos gates contra HEAD,
# antes de abrir sessao.
report_phase_failure() {
  local phase_file="$1" phase_num="$2" phase_title="$3" seq="$4" cycles_run="$5" phase_start="$6" log_file="$7"
  local phase_duration=$(($(date +%s) - phase_start)) how
  how="apos $cycles_run ciclo(s)"
  [ "$cycles_run" -eq 0 ] && how="sem sessao"
  state_phase "$seq" failed
  fail "Phase $phase_num: $phase_title — FALHOU $how ($(format_duration "$phase_duration"))"
  fail "Ultima causa ($LAST_GATE):"
  printf '%s\n' "$GATE_CAUSE" | head -n 20 | sed 's/^/    /'
  # A sessao costuma saber por que travou — num run real ela
  # disse que o comando que quebrava era proibido nesta fase — e so o log
  # guardava isso.
  local final_msg=""
  [ -n "$log_file" ] && final_msg=$(session_final_message "$log_file")
  if [ -n "$final_msg" ]; then
    fail "Ultima mensagem da sessao (fim):"
    printf '%s\n' "$final_msg" | grep -v '^[[:space:]]*$' | tail -n 12 | sed 's/^/    /'
  fi
  if [ -n "$PHASE_UNLOCKS$PHASE_REFUSALS" ]; then
    fail "Julgamento das contestacoes (juiz, suite vermelha):"
    printf '%s\n%s\n' "$PHASE_UNLOCKS" "$PHASE_REFUSALS" | grep . | sed 's/^/    /'
  fi
  fail "Logs em: $LOG_DIR/${phase_file%.md}.*"

  # O trabalho parcial fica na arvore; o preflight da proxima execucao exige
  # arvore limpa. Diga o que fazer em vez de deixar o dev descobrir no abort.
  if [ -n "$(git status --porcelain)" ]; then
    warn "O trabalho parcial desta fase ficou na arvore. Antes de re-rodar o ralph:"
    warn "    commite como 'feat(phase-$phase_num): $phase_title' (o ralph revalida a fase contra HEAD, sem sessao)"
    warn "    ou 'git checkout -- . && git clean -fd' (descarta)"
  fi
  return 1
}

# run_phase <phase_file> <phase_num> <phase_title> <seq> <total>
run_phase() {
  local phase_file="$1" phase_num="$2" phase_title="$3" seq="$4" total="$5"
  local phase_start contests="" log_file=""
  phase_start=$(date +%s)
  PHASE_CONTESTS=""
  PHASE_JUDGED=""
  PHASE_UNLOCKS=""
  PHASE_REFUSALS=""

  export RALPH_PHASE_TITLE="$phase_title"
  export RALPH_PHASE_NUM="$phase_num"
  export RALPH_PHASE_TOTAL="$total"
  # 0 ate o loop de ciclos: a verificacao contra HEAD antes da sessao e o
  # ciclo 0 (test-0, verify-0), e o valor da fase anterior nao pode vazar.
  export RALPH_PHASE_ATTEMPT=0

  LIMIT_WAITS=0
  GATE_CAUSE=""
  gate3_memo_reset
  CUR_SEQ="$seq"
  CUR_PHASE_FILE="$phase_file"
  state_phase "$seq" running

  echo ""
  log "[$seq/$total] Phase $phase_num: $phase_title"
  archive_phase_logs "$phase_file"

  # Fase so de verificacao, ou ja commitada neste branch: gates 2 e 3 contra
  # HEAD, sem sessao. Verde fecha a fase como "ja implementada"; vermelho abre o
  # ciclo 1 ja como correcao, com a causa. Sem gate 3 (--no-verify) nao ha quem
  # confirme as afirmacoes: segue o fluxo normal. Logs deste passo levam o
  # numero 0 (test-0, verify-0).
  local precheck_failed=0 precheck_what=""
  if [ "$VERIFY_MODE" != "off" ]; then
    if phase_is_check_only "$phase_file"; then
      precheck_what="Fase so de verificacao"
      log "Fase so de verificacao (**Check-only phase**) — gates contra HEAD, sem sessao"
    elif phase_committed "$phase_num" "$phase_title"; then
      precheck_what="Fase ja commitada neste branch"
      log "Fase ja commitada neste branch (feat(phase-$phase_num)) — gates contra HEAD, sem sessao"
    fi
  fi
  if [ -n "$precheck_what" ]; then
    state_cycle "$seq" 1
    state_gate 0 skip
    state_gate 1 skip
    if ! gate2_tests_pass "$LOG_DIR/${phase_file%.md}.test-0.log"; then
      LAST_GATE="gate 2 — suite de testes do projeto"
      precheck_failed=1
    elif ! gate3_independent_verify "$phase_file" 0 0; then
      LAST_GATE="gate 3 — verificacao independente"
      precheck_failed=1
      # Sessao de implementacao nao destrava um verificador que nao responde.
      if [ "$GATE3_NO_VERDICT" -eq 1 ]; then
        LAST_GATE="gate 3 — verificador sem veredito"
        fail "Gate 3 sem veredito — o codigo em HEAD nao foi julgado; nenhuma sessao aberta"
        report_phase_failure "$phase_file" "$phase_num" "$phase_title" "$seq" 0 "$phase_start" ""
        return 1
      fi
    elif [ -z "$(git status --porcelain)" ]; then
      success "Phase $phase_num: $phase_title — VERIFICADA sem sessao ($(format_duration $(($(date +%s) - phase_start))))"
      log "Gates 2 e 3 verdes contra o codigo em HEAD; nenhum commit criado."
      mark_phase_done "$phase_file"
      state_tasks_all "$seq" done
      state_phase "$seq" done
      return 0
    fi
    if [ "$precheck_failed" -eq 1 ]; then
      fail "$precheck_what reprovou contra HEAD ($LAST_GATE) — abrindo sessao de correcao"
      GATE_CAUSE="$precheck_what: o ralph rodou os gates contra o codigo em HEAD, sem sessao de implementacao, e eles reprovaram. Corrija o que falta."$'\n'"$GATE_CAUSE"
    fi
  fi

  # 1 quando alguma sessao da fase mudou a assinatura da arvore. Com a arvore
  # limpa no fim, foi escrita so em caminho ignorado que a fase cita.
  local cycle=1 cycles_run=0 phase_wrote=0
  while [ "$cycle" -le "$MAX_CYCLES" ]; do
    cycles_run="$cycle"
    JUDGE_NEW_UNLOCK=0
    export RALPH_PHASE_ATTEMPT="$cycle"
    [ "$cycle" -gt 1 ] && warn "Ciclo de correcao $cycle/$MAX_CYCLES..."
    state_cycle "$seq" "$cycle"

    local prompt_file rc=0 sig_before
    log_file="$LOG_DIR/${phase_file%.md}.cycle-${cycle}.log"

    if [ "$cycle" -eq 1 ] && [ "$precheck_failed" -eq 0 ]; then
      prompt_file=$(build_impl_prompt "$phase_file" "$cycle")
    else
      prompt_file=$(build_fix_prompt "$phase_file" "$cycle" "$LAST_GATE" "$GATE_CAUSE")
    fi

    sig_before=$(tree_signature)
    run_engine "$prompt_file" "$log_file" impl || rc=$?

    GATE_CAUSE=""
    contests=$(session_contests "$log_file")
    if [ -n "$contests" ]; then
      warn "A sessao contestou a fase:"
      printf '%s\n' "$contests" | sed 's/^/    /'
      PHASE_CONTESTS=$(printf '%s\n%s\n' "$PHASE_CONTESTS" "$contests" | awk 'NF && !seen[$0]++')
    fi

    # Gate 1 e sinal, nao veredito: uma fase ja implementada faz o engine
    # (corretamente) nao escrever nada. Quem decide sao os gates 2 e 3.
    # O sinal tambem alimenta o modo auto do gate 3: sessao sem escrita e
    # exatamente o caso em que a verificacao independente e obrigatoria.
    local no_change_note="" session_wrote=1
    if ! gate1_session_wrote "$sig_before"; then
      session_wrote=0
      no_change_note="A sessao anterior terminou sem alterar nenhum arquivo. "
      warn "Gate 1 — a sessao nao escreveu nada"
      state_gate 1 skip
    else
      phase_wrote=1
      state_gate 1 pass
    fi

    if ! gate0_engine_finished "$log_file" "$rc"; then
      # Recusa do provedor pela politica de conteudo (num run real, o
      # classificador de ciberseguranca do provedor recusou a mesma fase em
      # todos os ciclos): o mesmo prompt seria recusado de novo. Sem ciclo de
      # correcao; a causa manda rodar a fase com a outra engine.
      local refusal
      refusal=$(sec_provider_refusal "$log_file")
      if [ -n "$refusal" ]; then
        LAST_GATE="gate 0 — recusa do provedor"
        GATE_CAUSE="O provedor da engine ($ENGINE) recusou a sessao pela politica de conteudo:"$'\n'"$refusal"$'\n'"O mesmo prompt seria recusado de novo, entao a fase nao ganha ciclo de correcao. Rode-a com a outra engine (--engine $( [[ "$ENGINE" == "codex" ]] && echo claude || echo codex ) --from $phase_num --to $phase_num) ou com o acesso que a mensagem do provedor indica."
        fail "Gate 0 vermelho — o provedor ($ENGINE) recusou a sessao (politica de conteudo)"
        break
      fi
      LAST_GATE="gate 0 — engine nao concluiu"
      fail "Gate 0 vermelho"
    elif [ "$session_wrote" -eq 0 ] && session_did_nothing "$log_file"; then
      LAST_GATE="gate 1 — sessao sem nenhuma acao"
      GATE_CAUSE=$(no_action_cause "$phase_num")
      state_gate 1 fail
      fail "Gate 1 vermelho — a sessao terminou sem chamar nenhuma ferramenta; sem ciclo de correcao"
      break
    elif ! gate2_tests_pass "$LOG_DIR/${phase_file%.md}.test-${cycle}.log"; then
      LAST_GATE="gate 2 — suite de testes do projeto"
      GATE_CAUSE="${no_change_note}${GATE_CAUSE}"
      fail "Gate 2 vermelho — testes do projeto falharam"
      contest_judge "$phase_file" "$cycle"
    elif ! gate3_independent_verify "$phase_file" "$cycle" "$session_wrote"; then
      # Sem veredito, o ciclo de correcao recebe "nada reprovado" e nao escreve
      # nada — e o ralph encerrava a fase culpando as tasks. Encerra ja, com a
      # causa certa: o codigo continua na arvore para o proximo run julgar.
      if [ "$GATE3_NO_VERDICT" -eq 1 ]; then
        LAST_GATE="gate 3 — verificador sem veredito"
        fail "Gate 3 sem veredito — o codigo da fase nao foi julgado; sem ciclo de correcao (nao ha o que corrigir)"
        break
      fi
      LAST_GATE="gate 3 — verificacao independente"
      GATE_CAUSE="${no_change_note}${GATE_CAUSE}"
      fail "Gate 3 vermelho — implementacao incompleta"
    else
      local phase_duration=$(($(date +%s) - phase_start))

      # Gates verdes e nada a commitar => a fase ja estava implementada em HEAD
      # (run anterior commitada, tasks [x], codigo escrito a mao), ou escreveu
      # so em caminho ignorado que ela cita.
      if [ -z "$(git status --porcelain)" ]; then
        if [ "$phase_wrote" -eq 1 ]; then
          success "Phase $phase_num: $phase_title — COMPLETA ($(format_duration "$phase_duration")), so em caminhos que o .gitignore exclui"
          log "A fase escreveu so em arquivos ignorados pelo git; nenhum commit criado."
        elif [ "$GATE3_RAN" -eq 1 ]; then
          success "Phase $phase_num: $phase_title — JA IMPLEMENTADA (nada a commitar)"
          log "Gates 2 e 3 verdes contra o codigo em HEAD; nenhum commit criado."
        else
          success "Phase $phase_num: $phase_title — JA IMPLEMENTADA (nada a commitar)"
          log "Gate 2 verde contra o codigo em HEAD; nenhum commit criado."
        fi
        mark_phase_done "$phase_file"
        record_contests "$phase_num" "$PHASE_CONTESTS"
        record_unlocks "$phase_num"
        state_tasks_all "$seq" done
        state_phase "$seq" done
        return 0
      fi

      success "Phase $phase_num: $phase_title — COMPLETA ($(format_duration "$phase_duration"))"

      if ! commit_phase "$phase_num" "$phase_title"; then
        LAST_GATE="commit"
        state_phase "$seq" failed
        return 1
      fi
      save_memory "$phase_file" "$phase_num" "$phase_title" "$cycles_run" "$phase_duration"
      mark_phase_done "$phase_file"
      record_contests "$phase_num" "$PHASE_CONTESTS"
      record_unlocks "$phase_num"
      state_tasks_all "$seq" done
      state_phase "$seq" done
      return 0
    fi

    # Chegar aqui significa gate vermelho. Se a sessao de correcao nao escreveu
    # nada, o proximo ciclo recebe o mesmo codigo e o mesmo prompt de correcao —
    # nao ha de onde vir um resultado diferente. A fase esta travada, nao
    # incompleta. (No ciclo 1 nao escrever e legitimo: a fase pode ja estar em
    # HEAD; por isso a condicao so vale da segunda tentativa em diante.) Trava
    # que o juiz acabou de liberar muda o prompt seguinte: ai vale tentar.
    if [ "$cycle" -gt 1 ] && [ "$session_wrote" -eq 0 ] && [ "$JUDGE_NEW_UNLOCK" -eq 0 ]; then
      warn "Ciclo $cycle nao alterou nenhum arquivo — parando em vez de repetir"
      # Sessao que nao escreveu porque JULGOU e sessao que nao escreveu porque
      # MORREU pedem investigacao em lugares opostos. Culpar as tasks quando a
      # engine caiu por cota manda quem le auditar um plano que estava correto —
      # foi o que aconteceu num run real.
      case "$LAST_GATE" in
        "gate 0"*)
          GATE_CAUSE="A engine nao concluiu e nao deixou veredito nenhum. Isso quase sempre e falha de infra — cota estourada, rede, crash ou timeout — e nao um problema das tasks. Leia o fim do log da engine abaixo ANTES de suspeitar do plano."$'\n'"$GATE_CAUSE"
          ;;
        *)
          GATE_CAUSE="A sessao de correcao terminou sem alterar nenhum arquivo. Repetir daria o mesmo codigo e o mesmo prompt: a fase esta travada, nao incompleta. Revise as tasks abaixo — podem ser impossiveis, contraditorias ou nao ser sobre codigo."$'\n'"$GATE_CAUSE"
          ;;
      esac
      break
    fi

    cycle=$((cycle + 1))
  done

  report_phase_failure "$phase_file" "$phase_num" "$phase_title" "$seq" "$cycles_run" "$phase_start" "$log_file"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

LAST_GATE=""
RUN_STAMP="$(date '+%Y%m%d-%H%M%S')"

main() {
  preflight_checks
  telemetry_start
  if [ "$AUDIT" -eq 1 ]; then
    sec_main
    return
  fi
  split_phases
  apply_from_override
  archive_orphan_logs

  local total_phases
  total_phases=$(manifest_entries | wc -l)

  if [ "$total_phases" -eq 0 ]; then
    fail "Nenhuma fase extraida de $INPUT_FILE."
    exit 1
  fi

  if [ "$FROM_PHASE" -gt "$total_phases" ]; then
    fail "--from $FROM_PHASE excede o total de fases ($total_phases)."
    exit 1
  fi

  echo ""
  log "$total_phases fases para implementar (engine: $ENGINE, max-cycles: $MAX_CYCLES)"
  [ "$FROM_PHASE" -gt 1 ] && log "Iniciando a partir da fase $FROM_PHASE"
  [ "$TO_PHASE" -gt 0 ] && log "Parando depois da fase $TO_PHASE"
  echo ""

  state_init

  local file num title listed=0
  while IFS='|' read -r file num title; do
    listed=$((listed + 1))
    if [ "$num" -lt "$FROM_PHASE" ]; then
      echo -e "  ${BLUE}[$num] $title (pulada por --from)${NC}"
      PH_STATUS[$listed]="skipped"
    elif [ "$TO_PHASE" -gt 0 ] && [ "$num" -gt "$TO_PHASE" ]; then
      echo -e "  ${BLUE}[$num] $title (pulada por --to)${NC}"
      PH_STATUS[$listed]="skipped"
    elif is_phase_done "$file"; then
      echo -e "  ${GREEN}[$num] $title (ja completada)${NC}"
      PH_STATUS[$listed]="done"
      state_tasks_all "$listed" done
    else
      echo -e "  ${YELLOW}[$num] $title${NC}"
    fi
  done < <(manifest_entries)
  state_publish
  start_dashboard

  local start_time
  start_time=$(date +%s)
  echo ""
  log "Inicio: $(date '+%d/%m/%Y %H:%M:%S')"

  local seq=0
  local failed_phases=() skipped_phases=() completed_phases=()

  # fd 3, nunca stdin: comandos do corpo (claude -p, teste via docker compose
  # exec) leem stdin quando nao e TTY e engoliriam o resto do manifest — o run
  # pararia apos a primeira fase.
  while IFS='|' read -r -u 3 file num title; do
    seq=$((seq + 1))

    if [ "$num" -lt "$FROM_PHASE" ]; then
      log "Pulando Phase $num: $title (antes de --from $FROM_PHASE)"
      skipped_phases+=("$title")
      continue
    fi

    if [ "$TO_PHASE" -gt 0 ] && [ "$num" -gt "$TO_PHASE" ]; then
      log "Pulando Phase $num: $title (depois de --to $TO_PHASE)"
      skipped_phases+=("$title")
      continue
    fi

    if is_phase_done "$file"; then
      log "Pulando Phase $num: $title (ja completada)"
      skipped_phases+=("$title")
      continue
    fi

    if run_phase "$file" "$num" "$title" "$seq" "$total_phases"; then
      completed_phases+=("$title")
    else
      failed_phases+=("$title")
      if $KEEP_GOING; then
        warn "--keep-going: seguindo para a proxima fase"
        commit_wip "$num"
      else
        warn "Parando na primeira fase que falhou (use --keep-going para continuar)"
        break
      fi
    fi
  done 3< <(manifest_entries)

  local end_time total_duration
  end_time=$(date +%s)
  total_duration=$((end_time - start_time))

  CUR_SEQ=""
  LOG_KIND=""
  LOG_PATH=""
  if [ ${#failed_phases[@]} -eq 0 ]; then
    state_run_status done
  else
    state_run_status failed
  fi

  # O relatorio final e do run inteiro: sai na tela, nao no run.log do painel.
  stop_dashboard

  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  log "RELATORIO FINAL (engine: $ENGINE)"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  local phase
  if [ ${#completed_phases[@]} -gt 0 ]; then
    echo ""
    success "Completadas (${#completed_phases[@]}):"
    for phase in "${completed_phases[@]}"; do printf '    %b%s%b\n' "$GREEN" "$phase" "$NC"; done
  fi

  if [ ${#skipped_phases[@]} -gt 0 ]; then
    echo ""
    log "Puladas (${#skipped_phases[@]}):"
    for phase in "${skipped_phases[@]}"; do printf '    %s\n' "$phase"; done
  fi

  if [ ${#failed_phases[@]} -gt 0 ]; then
    echo ""
    fail "Falharam (${#failed_phases[@]}):"
    for phase in "${failed_phases[@]}"; do printf '    %b%s%b\n' "$RED" "$phase" "$NC"; done
    echo ""
    fail "Verifique os logs em $LOG_DIR/"
  fi

  # Checklist de quem abre o PR: tasks (manual) do plano e vereditos NOT-CODE,
  # so das fases concluidas. Sem isto elas ficavam espalhadas no log por fase.
  local i pending=()
  for ((i = 1; i <= TSK_N; i++)); do
    [ "${TSK_STATUS[$i]}" = "manual" ] || continue
    [ "${PH_STATUS[${TSK_SEQ[$i]}]}" = "done" ] || continue
    pending+=("Phase ${PH_NUM[${TSK_SEQ[$i]}]}: ${TSK_TEXT[$i]#(manual) }")
  done
  if [ ${#pending[@]} -gt 0 ]; then
    echo ""
    warn "Pendencias manuais (${#pending[@]}) — de quem conduz, antes do PR:"
    for phase in "${pending[@]}"; do printf '    %s\n' "$phase"; done
  fi

  if [ ${#CONTEST_NOTES[@]} -gt 0 ]; then
    echo ""
    warn "Contestacoes aceitas pelo verificador (${#CONTEST_NOTES[@]}) — a sessao desviou da letra da task; confira antes do PR:"
    for phase in "${CONTEST_NOTES[@]}"; do printf '    %s\n' "$phase"; done
  fi

  if [ ${#UNLOCK_NOTES[@]} -gt 0 ]; then
    echo ""
    warn "Travas liberadas pelo juiz (${#UNLOCK_NOTES[@]}) — a sessao mexeu no que a fase protegia; confira antes do PR:"
    for phase in "${UNLOCK_NOTES[@]}"; do printf '    %s\n' "$phase"; done
  fi

  if [ "$HOOK_FAIL_TOTAL" -gt 0 ]; then
    echo ""
    warn "Hooks que o $ENGINE nao executou: $HOOK_FAIL_TOTAL, em $HOOK_FAIL_SESSIONS sessao(oes) deste run."
    hook_failure_advice | while IFS= read -r l; do warn "$l"; done
  fi

  if [ "$REREAD_BLOCKED_TOTAL" -gt 0 ] || [ "$REREAD_SLIPPED_TOTAL" -gt 0 ]; then
    echo ""
    log "Releitura de instrucoes que ja estavam no contexto: $REREAD_BLOCKED_TOTAL bloqueada(s) pelo reread-guard, $REREAD_SLIPPED_TOTAL passaram."
    if [ -n "$REREAD_LOG" ] && [ -s "$REREAD_LOG" ]; then
      awk -F'\t' '{ n[$4]++ } END { for (f in n) printf "    %dx %s\n", n[f], f }' "$REREAD_LOG" | sort -rn
    fi
    if [ "$REREAD_SLIPPED_TOTAL" -gt 0 ]; then
      warn "    As que passaram estao nos transcripts das sessoes (blocos exec com cat/sed/head do arquivo)."
    fi
  fi

  if [ "$GATE2_REUSED" -gt 0 ]; then
    echo ""
    log "Gate 2 reaproveitado $GATE2_REUSED vez(es): codigo identico ao da ultima suite verde."
  fi

  echo ""
  log "Inicio: $(fmt_ts "$start_time")"
  log "Fim:    $(fmt_ts "$end_time")"
  log "Duracao total: $(format_duration "$total_duration")"
  echo ""

  [ ${#failed_phases[@]} -eq 0 ] || exit 1
}

main
