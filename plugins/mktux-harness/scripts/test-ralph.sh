#!/usr/bin/env bash
#
# test-ralph.sh — suite red/green do scripts/ralph.sh com engine mock.
#
# Nenhuma chamada de rede, nenhum token gasto: binarios fake `claude` e `codex`
# entram no PATH e o comportamento e escolhido por MOCK_SCENARIO.
#
# Uso: scripts/test-ralph.sh [nome-do-caso]   (exit 0 = tudo verde)

set -uo pipefail

# Os scripts sob teste sao IRMAOS deste arquivo. Com ".." o caminho apontava
# para a raiz do plugin, onde nao ha ralph.sh: toda a suite saia 127.
SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
# RALPH_BIN permite apontar para uma copia patchada (prova red dos testes).
RALPH="${RALPH_BIN:-$SCRIPTS/ralph.sh}"
WATCH="${WATCH_BIN:-$SCRIPTS/ralph-watch.sh}"
# Uma copia patchada do ralph.sh fora de scripts/ acha a lib de perfis por
# aqui. Fixo neste plugin: o MKTUX_HARNESS_ROOT de quem roda pode ser outro clone.
export MKTUX_HARNESS_ROOT
MKTUX_HARNESS_ROOT="$(cd "$SCRIPTS/.." && pwd)"
ONLY="${1:-}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
CURRENT=""

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

ok()   { PASS=$((PASS + 1)); echo -e "  ${GREEN}ok${NC}   $1"; }
bad()  { FAIL=$((FAIL + 1)); echo -e "  ${RED}FAIL${NC} $1"; }

assert_eq() {
  local expected="$1" actual="$2" msg="$3"
  if [ "$expected" = "$actual" ]; then ok "$msg"; else bad "$msg (esperado '$expected', veio '$actual')"; fi
}

assert_contains() {
  local haystack_file="$1" needle="$2" msg="$3"
  if grep -qF -- "$needle" "$haystack_file"; then ok "$msg"; else bad "$msg (nao achou '$needle')"; fi
}

assert_not_contains() {
  local haystack_file="$1" needle="$2" msg="$3"
  if grep -qF -- "$needle" "$haystack_file"; then bad "$msg (achou '$needle')"; else ok "$msg"; fi
}

# ---------------------------------------------------------------------------
# Mock engine — vale para claude e codex (dispatch por basename)
# ---------------------------------------------------------------------------

make_mocks() {
  local bin="$1"
  mkdir -p "$bin"

  cat > "$bin/mock-engine" <<'MOCK'
#!/usr/bin/env bash
set -uo pipefail

name=$(basename "$0")
state="${MOCK_STATE:?}"
scenario="${MOCK_SCENARIO:-ok}"
prompt=""
verify=0

# `codex --version` da dica de modelo: responde antes de contar sessao e sem ler
# a stdin (o mock leria o terminal de quem roda a suite).
if [ "$name" = "codex" ] && [ "${1:-}" = "--version" ]; then
  echo "codex-cli ${MOCK_CODEX_VERSION:-0.172.0}"
  exit 0
fi

# O ralph exporta o comando do gate 2 para as sessoes (o test-runner le dali).
printf '%s\n' "${RALPH_TEST_CMD-<unset>}" >> "$state/session_test_cmd"
# Fase, ciclo e modo: o log-tokens grava os tres em cada linha do tokens.jsonl.
printf '%s %s %s\n' "${RALPH_PHASE_NUM-}" "${RALPH_PHASE_ATTEMPT-}" "${RALPH_SESSION_MODE-}" >> "$state/session_env"
printf '%s\n' "${RALPH_RUN_ID-}" >> "$state/session_run_ids"
# Instrucoes que o ralph diz que ja estao no contexto (reread-guard) e a copia
# do plugin de onde o run roda.
printf '%s' "${RALPH_LOADED_DOCS-<unset>}" > "$state/session_loaded_docs"
snap_ok=0
[ -n "${RALPH_SNAPSHOT_DIR:-}" ] && [ -f "${RALPH_SNAPSHOT_DIR}/scripts/ralph.sh" ] && snap_ok=1
printf '%s %s\n' "$snap_ok" "${MKTUX_HARNESS_ROOT-}" >> "$state/session_snapshot"

bump() {
  local f="$state/$1" n=0
  [ -f "$f" ] && n=$(cat "$f")
  n=$((n + 1))
  echo "$n" > "$f"
  echo "$n"
}

model=""
effort=""
disallowed=""
strict=0
tools=""
noskills=0
last=""
fmt=""

# Os hooks do plugin gravam telemetria na raiz do projeto a cada tool call.
if [ "${MOCK_HARNESS:-0}" = "1" ]; then
  mkdir -p .harness
  echo "{\"session\":\"$name\"}" >> .harness/events.jsonl
fi

if [ "$name" = "claude" ]; then
  # claude -p real le o prompt da stdin quando nao e TTY. Se o ralph deixasse a
  # stdin herdada, o mock engoliria o stream de quem chamou (ex: manifest do
  # loop). Prompt no argv fica registrado: no Linux, acima de 128 KiB, o exec
  # nem chega a acontecer.
  [ -t 0 ] || prompt=$(cat)
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -p|--print)
        shift
        if [[ $# -gt 0 && "$1" != -* ]]; then
          echo "${#1}" >> "$state/claude_argv_prompt"
          shift
        fi
        ;;
      --allowedTools) verify=1; shift 2 ;;
      --disallowedTools) disallowed="$2"; shift 2 ;;
      --tools) tools="$2"; shift 2 ;;
      --disable-slash-commands) noskills=1; shift ;;
      --strict-mcp-config) strict=1; shift ;;
      --model) model="$2"; shift 2 ;;
      --effort) effort="$2"; shift 2 ;;
      --output-format) fmt="$2"; shift 2 ;;
      # Isolamento dos hooks do ai-memory: uma linha por sessao que o recebeu.
      --setting-sources) echo "$2" >> "$state/setting_sources"; shift 2 ;;
      --settings)
        echo "$2" > "$state/settings_path"
        if [ -f "$2" ]; then
          cat "$2" > "$state/settings_json"
          ls -l "$2" | cut -c1-10 > "$state/settings_perm"
        else
          printf '%s\n' "$2" > "$state/settings_json"
        fi
        shift 2 ;;
      *) shift ;;
    esac
  done
else
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --sandbox) [ "$2" = "read-only" ] && verify=1; shift 2 ;;
      --model) model="$2"; shift 2 ;;
      -o|--output-last-message) last="$2"; shift 2 ;;
      -c)
        case "$2" in
          model_reasoning_effort=*) effort="${2#*=}" ;;
          hooks.state=*) echo "$2" >> "$state/hook_overrides" ;;
          plugins=*) echo "$2" >> "$state/plugin_overrides" ;;
          features.memories=*) echo "$2" >> "$state/codex_memories" ;;
          project_doc_max_bytes=*) echo "$2" >> "$state/project_doc_overrides" ;;
        esac
        shift 2 ;;
      *) shift ;;
    esac
  done
  prompt=$(cat)
fi

# Modelo que o codex nao conhece: o texto real do codex 0.172 com conta ChatGPT.
if [ "$scenario" = "codex-model-unknown" ] && [ "$name" = "codex" ]; then
  echo "warning: Model metadata for \`$model\` not found. Defaulting to fallback metadata; this can degrade performance and cause issues."
  echo "ERROR: The '$model' model is not supported when using Codex with a ChatGPT account."
  exit 1
fi

grep -q '^RALPH_VERIFY' <<< "$prompt" && verify=1

# Hooks do plugin que o codex nao conseguiu rodar: o que o codex exec imprime.
if [ "$scenario" = "hook-failed" ] && [ "$name" = "codex" ]; then
  echo "hook: PreToolUse Completed"
  echo "hook: PreToolUse Failed"
  echo "hook: Stop Failed"
fi

# --- juiz das contestacoes (gate 2 vermelho) --------------------------------
# Procede nos cenarios contest-protected*: a fase proibe tocar no arquivo que a
# suite precisa. Nos demais recusa, com o numero da primeira contestacao.
if grep -q '^RALPH_JUDGE' <<< "$prompt"; then
  n=$(bump judge_calls)
  ro=0
  [ "$name" = "claude" ] && [[ "$disallowed" == *Write* ]] && ro=1
  [ "$name" = "codex" ] && [ "$verify" -eq 1 ] && ro=1
  echo "$ro" > "$state/judge_readonly"
  echo "$model" > "$state/judge_model"
  cnum=$(grep -oE '^RALPH-CONTEST: TASK [0-9]+' <<< "$prompt" | head -1 | grep -oE '[0-9]+$' || true)
  case "$scenario" in
    contest-protected|contest-protected-late|contest-judge-context)
      verdict="CONTEST TASK ${cnum:-1}: UPHELD — src/protected.txt: aceitar o tipo que o framework passa" ;;
    *)
      verdict="CONTEST TASK ${cnum:-1}: REJECTED — a suite fica verde sem mexer em src/protected.txt" ;;
  esac
  [ -n "$last" ] && printf '%s' "$verdict" > "$last"
  echo "$verdict"
  exit 0
fi

# Grava o modelo pedido para a sessao verificadora (assert do teste de modelo).
if [ "$verify" -eq 1 ] && [ -n "$model" ]; then
  echo "$model" > "$state/verify_model"
fi
if [ "$verify" -eq 1 ] && [ -n "$effort" ]; then
  echo "$effort" > "$state/verify_effort"
fi
if [ "$verify" -eq 1 ] && [ "$name" = "claude" ]; then
  echo "$disallowed" > "$state/verify_disallowed"
  echo "$strict" > "$state/verify_strict"
  echo "$tools" > "$state/verify_tools"
  echo "$noskills" > "$state/verify_noskills"
fi
if [ "$verify" -eq 1 ] && [ "$name" = "codex" ]; then
  echo "$last" > "$state/verify_last_path"
fi
if [ "$verify" -eq 0 ] && [ "$name" = "codex" ] && [ -n "$last" ]; then
  echo "$last" > "$state/impl_last_path"
fi
if [ "$verify" -eq 0 ] && [ -n "$effort" ]; then
  echo "$effort" > "$state/impl_effort"
fi

# --- verificador independente ------------------------------------------------
# Verifica o CODIGO REAL, como o verificador de verdade: sem arquivo de
# implementacao no repo, a fase esta incompleta.
verify_body() {
  n=$(bump verify_calls)
  rm -f "$state/verify_reads"
  tasks=$(grep -cE '^[[:space:]]*- \[[ x]\]' <<< "$prompt")
  echo "${model:-<default>}" >> "$state/verify_models"
  echo "${effort:-<default>}" >> "$state/verify_efforts"

  # Provedor fora do ar: o texto que cada CLI imprime ao cair por capacidade.
  provider_down() {
    if [ "$name" = "claude" ]; then
      echo 'API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}'
    else
      echo "ERROR: Selected model is at capacity. Please try a different model."
    fi
    exit 1
  }
  # Sessao que terminou limpa sem o formato pedido.
  no_verdict() {
    [ -n "$last" ] && printf '%s' "Li os arquivos; parece tudo certo." > "$last"
    echo "Li os arquivos; parece tudo certo."
    exit 0
  }
  case "$scenario" in
    capacity-verify-once) [ "$n" -eq 1 ] && provider_down ;;
    capacity-verify-twice) [ "$n" -le 2 ] && provider_down ;;
    capacity-verify-always) provider_down ;;
    no-verdict-once) [ "$n" -eq 1 ] && no_verdict ;;
    no-verdict-always) no_verdict ;;
    verify-appeal-no-verdict) [ "$model" = "impl-model" ] && no_verdict ;;
  esac

  # Leituras: o ralph conta os blocos exec do transcript do codex e o
  # num_turns do JSON do claude. verify-no-reads-*: o verificador julga sem
  # abrir nenhum arquivo. verify-unknown-format: log sem nenhum dos sinais.
  reads=1
  case "$scenario" in
    verify-no-reads-always|verify-no-reads-notcode) reads=0 ;;
    verify-no-reads-once) [ "$n" -eq 1 ] && reads=0 ;;
  esac
  echo "$reads" > "$state/verify_reads"
  if [ "$name" = "codex" ] && [ "$scenario" != "verify-unknown-format" ]; then
    if [ "$reads" -eq 1 ]; then
      echo "exec"
      echo "/bin/zsh -lc 'cat src/impl-1.txt' in $PWD"
      echo " succeeded in 0ms:"
    fi
    echo "codex"
  fi

  implemented=0
  compgen -G "src/impl-*.txt" > /dev/null 2>&1 && implemented=1
  # ignored-output: a entrega da fase 1 fica em private/, fora do git.
  if [ "$scenario" = "ignored-output" ] && grep -q '^## Phase 1:' <<< "$prompt"; then
    implemented=0
    [ -f private/config.txt ] && implemented=1
  fi

  last_dest=/dev/null
  if [ "$name" = "codex" ] && [ -n "$last" ] && [ "${MOCK_CODEX_NO_LAST:-0}" != "1" ]; then
    last_dest="$last"
  fi

  if [ "$implemented" -eq 0 ]; then
    for i in $(seq 1 "$tasks"); do echo "TASK $i: INCOMPLETE — nenhum codigo encontrado"; done \
      | tee "$last_dest"
    exit 0
  fi

  emit_tasks() {
    if [ "$scenario" = "verify-manual-incomplete" ]; then
      # Julga a task (manual) mesmo sem ela estar na lista pedida.
      local i=0 l
      while IFS= read -r l; do
        i=$((i + 1))
        case "$l" in
          *"(manual)"*) echo "TASK $i: INCOMPLETE — aguardando o formatador" ;;
          *) echo "TASK $i: DONE" ;;
        esac
      done < <(grep -E '^[[:space:]]*- \[[ x]\]' <<< "$prompt")
    elif { [ "$scenario" = "contest-verified" ] || [ "$scenario" = "contest-late" ]; } \
      && grep -q '^## Phase 1:' <<< "$prompt" && ! grep -q '^RALPH-CONTEST: TASK 1 ' <<< "$prompt"; then
      # Fase 1 sem a contestacao no prompt: cobra a letra da task.
      echo "TASK 1: INCOMPLETE — usa outro token em vez de color-accent"
      for i in $(seq 2 "$tasks"); do echo "TASK $i: DONE"; done
    elif [ "$scenario" = "contest-rejected" ] && [ "$n" -eq 1 ]; then
      echo "TASK 1: INCOMPLETE — contestacao recusada: color-accent esta definido em styles/theme.css:30"
      for i in $(seq 2 "$tasks"); do echo "TASK $i: DONE"; done
    elif { [ "$scenario" = "verify-misread" ] || [ "$scenario" = "verify-appeal-new-evidence" ] \
      || [ "$scenario" = "verify-appeal-no-verdict" ]; } \
      && grep -q '^## Phase 1:' <<< "$prompt" \
      && [ "$model" != "impl-model" ]; then
      # O verificador barato leu so o comeco do arquivo; o modelo de
      # implementacao le inteiro.
      echo "TASK 1: INCOMPLETE — o arquivo lido termina antes do metodo"
      for i in $(seq 2 "$tasks"); do echo "TASK $i: DONE"; done
    elif { [ "$scenario" = "verify-incomplete-once" ] || [ "$scenario" = "contest-other" ]; } && [ "$n" -eq 1 ]; then
      echo "TASK 1: INCOMPLETE — o arquivo nao foi criado"
      for i in $(seq 2 "$tasks"); do echo "TASK $i: DONE"; done
    elif [ "$scenario" = "ignored-output" ] && [ "$n" -le 2 ]; then
      echo "TASK 1: INCOMPLETE — falta a chave de idioma em private/config.txt"
      for i in $(seq 2 "$tasks"); do echo "TASK $i: DONE"; done
    elif [ "$scenario" = "verify-no-reads-notcode" ]; then
      for i in $(seq 1 "$tasks"); do echo "TASK $i: NOT-CODE — procedimento de quem conduz o PR"; done
    else
      for i in $(seq 1 "$tasks"); do echo "TASK $i: DONE"; done
    fi
  }

  # -o: o codex grava so a mensagem final, sem \n no fim da ultima linha.
  # MOCK_CODEX_NO_LAST simula a engine que nao gravou (codex antigo, crash).
  printf '%s' "$(emit_tasks)" > "$last_dest"

  # verify-last-only: o transcript nao traz veredito legivel; so o -o traz.
  if [ "$scenario" = "verify-last-only" ]; then
    echo "transcript sem veredito"
    exit 0
  fi

  emit_tasks
  # `codex exec` reimprime a ultima mensagem do agente depois do resumo de
  # tokens: o bloco TASK sai DUAS vezes no log. Reproduzido aqui porque foi o
  # que quebrou o gate 3 num run real.
  if [ "$name" = "codex" ]; then
    echo "tokens used"
    echo "32.203"
    emit_tasks
  fi
  exit 0
}

if [ "$verify" -eq 1 ]; then
  # claude --output-format json: uma linha, o veredito no .result e os turnos
  # (1 = nenhuma ferramenta usada). Sessao que caiu sai como saiu.
  if [ "$name" = "claude" ] && [ "$fmt" = "json" ] && [ "$scenario" != "verify-unknown-format" ]; then
    rc=0
    out=$(verify_body) || rc=$?
    if [ "$rc" -ne 0 ]; then
      printf '%s\n' "$out"
      exit "$rc"
    fi
    turns=3
    [ "$(cat "$state/verify_reads" 2> /dev/null)" = "0" ] && turns=1
    printf '{"type":"result","subtype":"success","is_error":false,"num_turns":%s,"result":"%s"}\n' "$turns" \
      "$(printf '%s' "$out" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }')"
    exit 0
  fi
  verify_body
fi

# --- sessao de implementacao -------------------------------------------------
n=$(bump impl_calls)

# reread: a sessao tenta reler o AGENTS.md. A engine passa a tool call pelo
# hook do plugin instalado (MOCK_PLUGIN, nao a copia do run); bloqueada, a
# leitura nao acontece. Sem bloqueio, o transcript do codex mostra o exec.
if [ "$scenario" = "reread" ]; then
  guard_rc=0
  if [ "$name" = "claude" ]; then
    jq -nc --arg f "$PWD/AGENTS.md" --arg cwd "$PWD" '{cwd: $cwd, tool_input: {file_path: $f}}' \
      | bash "${MOCK_PLUGIN:?}/hooks/shared/reread-guard.sh" 2>> "$state/guard_err" || guard_rc=$?
  else
    jq -nc --arg cmd 'cat AGENTS.md .ai/guidelines/app.md' '{tool_input: {command: $cmd}}' \
      | bash "${MOCK_PLUGIN:?}/hooks/shared/profile-hook.sh" pre-bash 2>> "$state/guard_err" || guard_rc=$?
  fi
  echo "$guard_rc" >> "$state/guard_rc"
  if [ "$guard_rc" -ne 2 ] && [ "$name" = "codex" ]; then
    echo "exec"
    echo "/bin/bash -lc 'cat AGENTS.md"
    echo "cat .ai/guidelines/app.md' in $PWD"
    echo " succeeded in 0ms:"
    echo "# AGENTS.md"
  fi
fi

# delete-plugin: na 1a sessao a engine se atualiza e apaga a pasta do plugin
# de onde o ralph subiu (o Codex troca a pasta da versao).
if [ "$scenario" = "delete-plugin" ] && [ "$n" -eq 1 ]; then
  rm -rf "${MOCK_DELETE_DIR:?}"
fi
# Quem roda a engine: o teste de sinal manda SIGTERM para esse processo.
echo "$PPID" > "$state/engine_ppid"

# hang-once: a 1a sessao trava (comando esperando input que nunca chega).
if [ "$scenario" = "hang-once" ] && [ "$n" -eq 1 ]; then
  sleep 37
fi

emit_claude_limit() { echo "{\"type\":\"result\",\"subtype\":\"error\",\"is_error\":true,\"result\":\"Claude AI usage limit reached|$1\"}"; }

case "$scenario" in
  limit-epoch)
    if [ "$n" -eq 1 ]; then
      emit_claude_limit "$(date +%s)"
      exit 1
    fi
    ;;
  limit-generic)
    if [ "$n" -eq 1 ]; then
      echo "Rate limit reached. Try again later."
      exit 1
    fi
    ;;
  overloaded-impl-once)
    if [ "$n" -eq 1 ]; then
      echo '{"type":"result","subtype":"success","is_error":true,"result":"API Error: 529 {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}"}'
      exit 1
    fi
    ;;
  refusal)
    # Classificador de conteudo do provedor recusa toda sessao.
    echo "ERROR: This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request."
    exit 1
    ;;
  no-action*)
    # O modelo responde ao prompt sem chamar ferramenta nenhuma e sai limpo.
    # no-action-late: so a 2a sessao (a correcao); no-action-contest: contesta;
    # no-action-read: le um arquivo por MCP e nao escreve.
    if [ "$scenario" != "no-action-late" ] || [ "$n" -gt 1 ]; then
      msg="Posso ajudar com a revisao defensiva desta fase. Nenhum arquivo foi alterado."
      [ "$scenario" = "no-action-contest" ] && msg="RALPH-CONTEST: TASK 1 — o token color-accent nao existe (styles/theme.css:26)"
      turns=1
      [ "$scenario" = "no-action-read" ] && turns=2
      if [ "$name" = "claude" ]; then
        printf '{"type":"result","subtype":"success","is_error":false,"num_turns":%s,"result":"%s"}\n' "$turns" "$msg"
      else
        # A subida de um servidor MCP nao e chamada de ferramenta.
        echo "mcp: docs ready"
        echo "hook: SessionStart Completed"
        [ "$turns" -gt 1 ] && echo "mcp: docs/read_page started"
        echo "codex"
        echo "$msg"
        [ -n "$last" ] && printf '%s\n' "$msg" > "$last"
      fi
      exit 0
    fi
    ;;
  sigint)
    # Ctrl-C durante a sessao: o shell devolve 128+SIGINT.
    echo "Interrompido."
    exit 130
    ;;
esac

# stall-after-red: escreve no 1o ciclo (teste vermelho), depois trava sem
# escrever nada. already-done: o codigo ja existe em HEAD, o engine nao escreve.
write=1
[ "$scenario" = "empty-diff" ] && write=0
[ "$scenario" = "already-done" ] && write=0
[ "$scenario" = "stall-after-red" ] && [ "$n" -gt 1 ] && write=0
[ "$scenario" = "contest-late" ] && [ "$n" -eq 2 ] && write=0
# verify-misread: a correcao confere o codigo reprovado e nao muda nada.
[ "$scenario" = "verify-misread" ] && [ "$n" -eq 2 ] && write=0
[ "$scenario" = "verify-appeal-new-evidence" ] && [ "$n" -eq 2 ] && write=0
[ "$scenario" = "verify-appeal-no-verdict" ] && [ "$n" -eq 2 ] && write=0
# contest-protected*: a suite so fica verde com src/unlocked.txt, que a fase
# proibe criar. A sessao respeita a trava (nao escreve na correcao) ate o prompt
# trazer a trava liberada pelo juiz.
unlocked=0 protected_phase=0
grep -q '^## Travas liberadas pelo juiz' <<< "$prompt" && unlocked=1
case "$scenario" in
  contest-protected|contest-protected-late|contest-protected-rejected|contest-judge-context)
    grep -q '^## Phase 1:' <<< "$prompt" && protected_phase=1
    [ "$protected_phase" -eq 1 ] && [ "$n" -gt 1 ] && [ "$unlocked" -eq 0 ] && write=0 ;;
esac

# ignored-output: a fase 1 entrega so em private/, que o .gitignore exclui.
if [ "$scenario" = "ignored-output" ] && grep -q '^## Phase 1:' <<< "$prompt"; then
  mkdir -p private
  echo "cfg $n" > private/config.txt
  write=0
fi

if [ "$write" -eq 1 ]; then
  mkdir -p src
  echo "impl $n" > "src/impl-$n.txt"
  [ "$unlocked" -eq 1 ] && echo "liberado" > src/unlocked.txt
fi

if [ "$scenario" = "false-limit-json" ] && [ "$name" = "claude" ]; then
  # O agente CITOU a frase no resultado (leu um log, resumiu um erro alheio).
  # A sessao terminou limpa: is_error=false. Nao e limite de uso. Como o log do
  # modo impl e UMA linha de JSON, nenhum `tail` isola esse texto.
  echo '{"type":"result","subtype":"success","is_error":false,"result":"Rodei a suite. O log da app tinha a linha: Claude AI usage limit reached. Corrigido."}'
  exit 0
fi

if [ "$scenario" = "false-transient" ]; then
  # A sessao terminou limpa (-o gravado, exit 0); a linha e saida de teste.
  echo "ERROR: GET /health -> 503 Service Unavailable"
fi

if [ "$scenario" = "false-429" ]; then
  # 429 no MEIO do log: e output de teste do projeto, nao limite de uso.
  echo "FAIL tests/HttpClientTest: expected 429 Too Many Requests, got 200"
  for i in $(seq 1 25); do echo "linha de ruido $i"; done
  echo "Suite corrigida. Done."
  exit 0
fi

# Mensagem final da sessao: o .result do claude, o -o do codex.
final="implementado"
case "$scenario" in
  contest-verified|contest-rejected)
    [ "$n" -eq 1 ] && final="$final
RALPH-CONTEST: TASK 1 — o token color-accent nao existe (styles/theme.css:26)" ;;
  contest-late)
    [ "$n" -eq 2 ] && final="$final
RALPH-CONTEST: TASK 1 — o token color-accent nao existe (styles/theme.css:26)" ;;
  verify-misread)
    [ "$n" -le 2 ] && final="$final
RALPH-CONTEST: TASK 1 — o arquivo lido contem o metodo (src/impl-1.txt:1)" ;;
  verify-appeal-new-evidence)
    [ "$n" -eq 2 ] && final="$final
RALPH-CONTEST: TASK 1 — o arquivo lido contem o metodo (src/impl-1.txt:1)" ;;
  verify-appeal-no-verdict)
    [ "$n" -le 2 ] && final="$final
RALPH-CONTEST: TASK 1 — o arquivo lido contem o metodo (src/impl-1.txt:1)" ;;
  contest-green|contest-test-red)
    final="$final
RALPH-CONTEST: TASK 2 — BR-13 exige o filtro que a task nao cita (feature-description.md:149)" ;;
  contest-other)
    [ "$n" -eq 1 ] && final="$final
RALPH-CONTEST: TASK 2 — BR-13 exige o filtro que a task nao cita (feature-description.md:149)" ;;
  empty-diff)
    final="Travado: ReportMailerTest so passa tocando o comando, proibido nesta fase" ;;
  contest-protected|contest-protected-rejected)
    [ "$protected_phase" -eq 1 ] && [ "$unlocked" -eq 0 ] && final="$final
RALPH-CONTEST: TASK 1 — src/protected.txt:3 tipa o argumento errado e a fase proibe tocar nele" ;;
  contest-judge-context)
    [ "$protected_phase" -eq 1 ] && [ "$unlocked" -eq 0 ] && final="$final
RALPH-CONTEST: TASK 1 — BR-13 exige evidencia sobre src/protected.txt:3" ;;
  contest-protected-late)
    [ "$protected_phase" -eq 1 ] && [ "$n" -gt 1 ] && [ "$unlocked" -eq 0 ] && final="$final
RALPH-CONTEST: TASK 1 — src/protected.txt:3 tipa o argumento errado e a fase proibe tocar nele" ;;
esac
[ -n "$last" ] && printf '%s\n' "$final" > "$last"
if [ "$name" = "claude" ]; then
  printf '{"type":"result","subtype":"success","is_error":false,"result":"%s"}\n' \
    "$(printf '%s' "$final" | awk 'NR > 1 { printf "\\n" } { printf "%s", $0 }')"
else
  echo "Done."
  echo "$final"
fi
exit 0
MOCK

  chmod +x "$bin/mock-engine"
  cp "$bin/mock-engine" "$bin/claude"
  cp "$bin/mock-engine" "$bin/codex"

  # ai-memory fake: `status` responde conforme MOCK_MEMORY_STATUS; `write-page`
  # guarda args e corpo por chamada e sai conforme MOCK_MEMORY_WRITE. Grava o
  # HEAD no momento da chamada para provar que a pagina e escrita pos-commit.
  cat > "$bin/ai-memory" <<'MEMMOCK'
#!/usr/bin/env bash
set -uo pipefail
state="${MOCK_STATE:?}"
case "${1:-}" in
  status) exit "${MOCK_MEMORY_STATUS:-0}" ;;
  write-page)
    f="$state/memory_calls"; n=0
    [ -f "$f" ] && n=$(cat "$f")
    n=$((n + 1)); echo "$n" > "$f"
    shift
    printf '%s\n' "$*" > "$state/memory_args-$n"
    cat > "$state/memory_body-$n"
    git rev-parse --short HEAD > "$state/memory_head-$n"
    exit "${MOCK_MEMORY_WRITE:-0}"
    ;;
esac
exit 0
MEMMOCK
  chmod +x "$bin/ai-memory"
}

make_testcmd() {
  cat > "$1" <<'TESTCMD'
#!/usr/bin/env bash
set -uo pipefail
state="${MOCK_STATE:?}"
scenario="${MOCK_SCENARIO:-ok}"
# sail test real (docker compose exec) anexa stdin: mesmo risco do claude -p.
[ -t 0 ] || cat > /dev/null
f="$state/test_calls"; n=0
[ -f "$f" ] && n=$(cat "$f")
n=$((n + 1)); echo "$n" > "$f"

if [ "$scenario" = "test-red-once" ] || [ "$scenario" = "stall-after-red" ] || [ "$scenario" = "no-action-late" ] || [ "$scenario" = "contest-test-red" ]; then
  if [ "$n" -eq 1 ]; then
    echo "1 failing test: ExpectedFooTest"
    exit 1
  fi
fi
case "$scenario" in
  contest-protected|contest-protected-late|contest-protected-rejected|contest-judge-context)
    if [ -d src ] && [ ! -f src/unlocked.txt ]; then
      echo "1 failing test: ProtectedTypeTest (500 em src/protected.txt:3)"
      exit 1
    fi ;;
esac
echo "all green"
exit 0
TESTCMD
  chmod +x "$1"
}

PHASES_FIXTURE='# Test Project — Project Phases

<!-- inputs: project-description.md@sha256:000000000000 -->

## Overview

Projeto de teste.

## Phase 1: Foundation

- [ ] **Task:** cria o arquivo A
  - **Acceptance criteria:**
    - o arquivo existe
- [ ] **Task:** cria o arquivo B
  - **Acceptance criteria:**
    - o arquivo existe

## Phase 2: Feature

- [ ] **Task:** cria o arquivo C
  - **Acceptance criteria:**
    - o arquivo existe

## Open Questions

- nenhuma
'

# Fixture de projeto Laravel + Sail. `sail ps` responde conforme SAIL_UP.
make_sail_fixture() {
  local repo="$1" up="$2"

  touch "$repo/artisan"
  cat > "$repo/composer.json" <<'JSON'
{
  "require-dev": { "laravel/sail": "^1.0" },
  "scripts": { "test": "phpunit" }
}
JSON

  mkdir -p "$repo/vendor/bin"
  cat > "$repo/vendor/bin/sail" <<SAILMOCK
#!/usr/bin/env bash
set -uo pipefail
if [ "\${1:-}" = "ps" ]; then
  if [ "$up" = "up" ]; then
    echo "NAME                IMAGE            STATUS"
    echo "proj-laravel.test-1 sail-8.3/app     Up 2 hours"
    exit 0
  fi
  echo "Sail is not running."
  exit 1
fi
if [ "\${1:-}" = "test" ] || { [ "\${1:-}" = "artisan" ] && [ "\${2:-}" = "test" ]; }; then
  exec "\$MOCK_TEST_CMD"
fi
exit 0
SAILMOCK
  chmod +x "$repo/vendor/bin/sail"
}

# new_case <nome> -> ecoa o diretorio do repo fixture
new_case() {
  local name="$1"
  local dir="$TMP/$name"
  # claude-home / codex-home: config de usuario da engine. Vazias, a suite nao
  # depende dos hooks instalados na maquina de quem roda os testes.
  mkdir -p "$dir/repo" "$dir/state" "$dir/bin" "$dir/claude-home" "$dir/codex-home"
  make_mocks "$dir/bin"
  make_testcmd "$dir/test.sh"

  (
    cd "$dir/repo" || exit 1
    git init -q
    git config user.email "test@ralph"
    git config user.name "Ralph Test"
    mkdir -p .spec/init
    printf '%s' "$PHASES_FIXTURE" > .spec/init/project-phases.md
    git add -A
    git commit -q -m "chore: fixture"
  )
  echo "$dir"
}

# run_ralph <dir> <scenario> [args...] -> ecoa o exit code; log em <dir>/out.log
run_ralph() {
  local dir="$1" scenario="$2"; shift 2
  local rc=0
  (
    cd "$dir/repo" || exit 1
    PATH="$dir/bin:$PATH" \
    MOCK_STATE="$dir/state" \
    MOCK_SCENARIO="$scenario" \
    MOCK_TEST_CMD="$dir/test.sh" \
    RALPH_LIMIT_WAIT_DEFAULT=1 \
    RALPH_LIMIT_BUFFER=1 \
    RALPH_TRANSIENT_BACKOFF=0 \
    RALPH_MAX_TRANSIENT_RETRIES="${CASE_TRANSIENT_RETRIES:-}" \
    RALPH_VERIFY="${CASE_VERIFY:-}" \
    RALPH_VERIFY_MODEL="${CASE_VERIFY_MODEL:-}" \
    RALPH_VERIFY_EFFORT="${CASE_VERIFY_EFFORT:-}" \
    RALPH_SMOKE="${CASE_SMOKE:-0}" \
    RALPH_SESSION_TIMEOUT="${CASE_SESSION_TIMEOUT:-}" \
    RALPH_MEMORY="${CASE_MEMORY:-0}" \
    RALPH_MEMORY_BIN="${CASE_MEMORY_BIN:-ai-memory}" \
    RALPH_MEMORY_CMD="${CASE_MEMORY_CMD:-}" \
    RALPH_ISOLATE="${CASE_ISOLATE:-}" \
    RALPH_HOOK_ISOLATION="${CASE_HOOK_ISOLATION:-1}" \
    RALPH_MEM0="" \
    RALPH_MEM0_USER="${CASE_MEM0_USER:-}" \
    MOCK_MEMORY_STATUS="${CASE_MEMORY_STATUS:-0}" \
    MOCK_MEMORY_WRITE="${CASE_MEMORY_WRITE:-0}" \
    MOCK_CODEX_NO_LAST="${CASE_CODEX_NO_LAST:-0}" \
    MOCK_HARNESS="${CASE_HARNESS:-0}" \
    MOCK_PLUGIN="$MKTUX_HARNESS_ROOT" \
    CLAUDE_CONFIG_DIR="$dir/claude-home" \
    CODEX_HOME="$dir/codex-home" \
      bash "$RALPH" "$@" > "$dir/out.log" 2>&1
  ) || rc=$?
  echo "$rc"
}

commits() { git -C "$1/repo" rev-list --count HEAD; }

# plan_with_big_phase <case-dir> <bytes>: commita o plano com um bloco de
# <bytes> na fase 1. O bloco vai por arquivo, nunca por argv (`awk -v`, `--arg`):
# no Linux um argumento acima de 128 KiB derruba o exec antes do ralph rodar.
plan_with_big_phase() {
  local d="$1" bytes="$2" line
  head -c "$bytes" < /dev/zero | tr '\0' 'x' > "$d/big-block"
  while IFS= read -r line; do
    printf '%s\n' "$line"
    case "$line" in "## Phase 1:"*) echo; cat "$d/big-block"; echo ;; esac
  done <<< "$PHASES_FIXTURE" > "$d/repo/.spec/init/project-phases.md"
  git -C "$d/repo" commit -qam "chore: fase 1 com plano grande"
}

case_enabled() { [ -z "$ONLY" ] || [ "$ONLY" = "$1" ]; }

# count_lines <arquivo> -> numero de linhas; 0 quando o arquivo nao existe
count_lines() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }

header() { CURRENT="$1"; echo -e "\n${YELLOW}== $1${NC}"; }

# ---------------------------------------------------------------------------
# 1. Fase ok de primeira -> 1 commit por fase, progresso gravado
# ---------------------------------------------------------------------------
if case_enabled ok-first; then
  header "1. fase ok de primeira"
  d=$(new_case ok-first)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_eq 3 "$(commits "$d")" "2 commits de fase (1 fixture + 2)"
  assert_contains "$d/repo/.phases/.progress" "phase-01.md" "progresso registra phase-01"
  assert_contains "$d/repo/.phases/.progress" "phase-02.md" "progresso registra phase-02"
  assert_eq "feat(phase-2): Feature" "$(git -C "$d/repo" log -1 --pretty=%s)" "mensagem de commit da ultima fase"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "1 sessao de implementacao por fase (2 fases)"
  assert_eq 2 "$(cat "$d/state/verify_calls")" "gate 3 (default always) rodou em toda fase"
  assert_eq "1 1 impl
1 1 verify
2 1 impl
2 1 verify" "$(cat "$d/state/session_env")" "sessoes recebem fase, ciclo e modo (para o tokens.jsonl)"
  assert_eq 1 "$(sort -u "$d/state/session_run_ids" | wc -l | tr -d ' ')" "todas as sessoes recebem o mesmo run id"
  assert_eq 1 "$(find "$d/repo/.harness/runs" -name '*.json' | wc -l | tr -d ' ')" "resumo local criado pela invocacao"
  assert_eq "partial" "$(jq -r '.summary.status' "$d/repo/.harness/runs/"*.json)" "engine mock sem usage fica parcial"
fi

# ---------------------------------------------------------------------------
# 2. Gate 2 vermelho 1x -> ciclo de correcao -> verde -> 1 commit so
# ---------------------------------------------------------------------------
if case_enabled test-red-once; then
  header "2. gate 2 vermelho uma vez -> ciclo de correcao"
  d=$(new_case test-red-once)
  rc=$(run_ralph "$d" test-red-once --engine claude --test-cmd "$d/test.sh" --max-cycles 2)
  assert_eq 0 "$rc" "exit 0"
  assert_eq 3 "$(commits "$d")" "1 commit por fase (ciclo intermediario nao commita)"
  assert_contains "$d/out.log" "Gate 2 vermelho" "gate 2 reportado vermelho"
  assert_contains "$d/out.log" "Ciclo de correcao 2/2" "entrou em ciclo de correcao"
  # o prompt de correcao carrega a causa REAL, nao "os testes falharam" generico
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "ExpectedFooTest" "prompt de correcao carrega a saida do teste"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "O gate 2" "correcao deixa suite completa para o gate 2"
  assert_not_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "suite completa UMA vez" "correcao sem suite completa obrigatoria"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "## Fase a completar" "prompt de correcao e auto-contido (fase inteira)"
  # logs por ciclo, nunca sobrescritos
  test -f "$d/repo/.phases/logs/phase-01.cycle-1.log" && test -f "$d/repo/.phases/logs/phase-01.cycle-2.log" \
    && ok "logs por ciclo preservados" || bad "logs por ciclo preservados"
fi

# ---------------------------------------------------------------------------
# 3. Engine nao escreve nada e a fase esta incompleta -> falha sem commit
#    (gate 1 sinaliza; quem reprova e o verificador, contra o codigo real)
# ---------------------------------------------------------------------------
if case_enabled empty-diff; then
  header "3. engine nao escreve nada + fase incompleta -> falha sem commit"
  d=$(new_case empty-diff)
  rc=$(run_ralph "$d" empty-diff --engine claude --test-cmd "$d/test.sh" --max-cycles 2)
  assert_eq 1 "$rc" "exit 1"
  assert_eq 1 "$(commits "$d")" "nenhum commit criado (sem --allow-empty)"
  assert_contains "$d/out.log" "a sessao nao escreveu nada" "gate 1 sinalizou a sessao vazia"
  assert_contains "$d/out.log" "Gate 3 vermelho" "verificador reprovou contra o codigo real"
  assert_contains "$d/out.log" "Parando na primeira fase que falhou" "politica default = parar"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "sem alterar nenhum arquivo" "causa do ciclo cita a sessao vazia"
fi

# ---------------------------------------------------------------------------
# 4. Verificador INCOMPLETE 1x -> ciclo -> DONE -> commit
# ---------------------------------------------------------------------------
if case_enabled verify-incomplete; then
  header "4. verificador INCOMPLETE uma vez -> ciclo -> DONE"
  d=$(new_case verify-incomplete)
  rc=$(run_ralph "$d" verify-incomplete-once --engine claude --test-cmd "$d/test.sh" --max-cycles 2)
  assert_eq 0 "$rc" "exit 0"
  assert_eq 3 "$(commits "$d")" "1 commit por fase"
  assert_contains "$d/out.log" "Gate 3 vermelho" "gate 3 reportado vermelho"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "TASK 1: INCOMPLETE" "prompt de correcao carrega as tasks incompletas verbatim"
  assert_eq 3 "$(cat "$d/state/verify_calls")" "codigo alterado recebe verificacao nova depois da correcao"
  assert_not_contains "$d/out.log" "recurso com o modelo de implementacao" "codigo alterado nao reutiliza a reprovacao antiga"
  test -f "$d/repo/.phases/logs/phase-01.verify-1.log" && ok "log do verificador por ciclo" || bad "log do verificador por ciclo"
fi

# ---------------------------------------------------------------------------
# 5. Limite com epoch -> espera -> re-executa a MESMA fase sem consumir ciclo
# ---------------------------------------------------------------------------
if case_enabled limit-epoch; then
  header "5. limite com epoch -> espera -> mesma fase"
  d=$(new_case limit-epoch)
  # --max-cycles 1: se a espera consumisse um ciclo, a fase falharia
  rc=$(run_ralph "$d" limit-epoch --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0 (limite nao consome ciclo)"
  assert_eq 3 "$(commits "$d")" "fases commitadas apos a espera"
  assert_contains "$d/out.log" "Limite de uso atingido" "limite detectado"
  assert_contains "$d/out.log" "Reset previsto para" "epoch de reset extraido do log"
  test -f "$d/repo/.phases/logs/phase-01.cycle-1.limit-1.log" \
    && ok "log da tentativa antes do retry preservado" \
    || bad "log da tentativa antes do retry preservado"
fi

# ---------------------------------------------------------------------------
# 6. Limite generico sem epoch -> fallback wait
# ---------------------------------------------------------------------------
if case_enabled limit-generic; then
  header "6. limite generico sem epoch -> fallback"
  d=$(new_case limit-generic)
  rc=$(run_ralph "$d" limit-generic --engine codex --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/out.log" "Sem horario de reset no output" "usou o fallback de espera"
  assert_eq 3 "$(commits "$d")" "fases commitadas apos a espera"
fi

# ---------------------------------------------------------------------------
# 7. "429 Too Many Requests" no MEIO do log -> NAO dispara espera (regressao)
# ---------------------------------------------------------------------------
if case_enabled false-429; then
  header "7. 429 no meio do log nao dispara espera"
  d=$(new_case false-429)
  start=$(date +%s)
  rc=$(run_ralph "$d" false-429 --engine codex --test-cmd "$d/test.sh" --max-cycles 1)
  elapsed=$(($(date +%s) - start))
  assert_eq 0 "$rc" "exit 0"
  assert_not_contains "$d/out.log" "Limite de uso atingido" "nao interpretou 429 de teste como limite"
  assert_contains "$d/repo/.phases/logs/phase-01.cycle-1.log" "429 Too Many Requests" "o 429 realmente estava no log"
  [ "$elapsed" -lt 5 ] && ok "sem espera (${elapsed}s)" || bad "sem espera (${elapsed}s)"
fi

# ---------------------------------------------------------------------------
# 8. Segunda execucao com mesmo input -> fases feitas puladas (resume vivo)
# ---------------------------------------------------------------------------
if case_enabled resume; then
  header "8. resume: segunda execucao pula fases feitas"
  d=$(new_case resume)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "primeira execucao verde"
  before=$(commits "$d")
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "segunda execucao verde"
  assert_eq "$before" "$(commits "$d")" "nenhum commit novo"
  assert_contains "$d/out.log" "Progresso anterior preservado" "progresso preservado (input inalterado)"
  assert_contains "$d/out.log" "(ja completada)" "fases puladas"
fi

# ---------------------------------------------------------------------------
# 9. Input mutado entre execucoes -> progresso invalidado com aviso
# ---------------------------------------------------------------------------
if case_enabled resume-invalidated; then
  header "9. input mutado -> progresso invalidado"
  d=$(new_case resume-invalidated)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "primeira execucao verde"
  before=$(commits "$d")
  (
    cd "$d/repo" || exit 1
    printf '\n## Phase 3: Extra\n\n- [ ] **Task:** cria o arquivo D\n  - **Acceptance criteria:**\n    - o arquivo existe\n' >> .spec/init/project-phases.md
    git add -A && git commit -q -m "chore: nova fase"
  )
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "segunda execucao verde"
  assert_contains "$d/out.log" "progresso zerado" "progresso invalidado com aviso"
  # As fases 1 e 2 ja tem commit feat(phase-N): os gates as revalidam contra
  # HEAD, sem sessao. So a fase nova abre sessao e commita.
  assert_contains "$d/out.log" "Fase ja commitada neste branch (feat(phase-1))" "fase commitada revalidada sem sessao"
  assert_eq 3 "$(cat "$d/state/impl_calls")" "so a fase nova abriu sessao (2 do 1o run + 1)"
  assert_eq $((before + 2)) "$(commits "$d")" "commit da mutacao + fase 3"
fi

# ---------------------------------------------------------------------------
# 10. Arvore suja no preflight -> abort antes de qualquer sessao
# ---------------------------------------------------------------------------
if case_enabled dirty-tree; then
  header "10. arvore suja -> abort no preflight"
  d=$(new_case dirty-tree)
  echo "trabalho nao commitado" > "$d/repo/rascunho.txt"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "Arvore de trabalho suja" "abortou com instrucao"
  test -f "$d/state/impl_calls" && bad "nenhuma sessao de engine iniciada" || ok "nenhuma sessao de engine iniciada"
fi

# ---------------------------------------------------------------------------
# 11. Contrato de formato do input -> abort antes de gastar token
# ---------------------------------------------------------------------------
if case_enabled bad-format; then
  header "11. heading de fase torto -> abort no preflight"
  d=$(new_case bad-format)
  (
    cd "$d/repo" || exit 1
    sed 's/^## Phase 2: Feature$/## Phase Two — Feature/' .spec/init/project-phases.md > .heading.tmp \
      && mv .heading.tmp .spec/init/project-phases.md
    git add -A && git commit -q -m "chore: heading torto"
  )
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  # "## Phase Two" nao casa com '^## Phase [0-9]+: ' -> heading malformado
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "Contrato de formato violado" "abortou por formato invalido"
  test -f "$d/state/impl_calls" && bad "nenhuma sessao de engine iniciada" || ok "nenhuma sessao de engine iniciada"
fi

# ---------------------------------------------------------------------------
# 12. Ciclo de correcao que nao escreve nada, mas o codigo do ciclo anterior
#     esta completo e verde -> a fase passa (o verificador manda, nao o diff)
# ---------------------------------------------------------------------------
if case_enabled stall-after-red; then
  header "12. ciclo sem escrita + codigo completo -> gate 3 decide, fase passa"
  d=$(new_case stall-after-red)
  rc=$(run_ralph "$d" stall-after-red --engine claude --test-cmd "$d/test.sh" --max-cycles 2)
  assert_eq 0 "$rc" "exit 0"
  # o mock so escreve na 1a sessao: fase 1 commita apos o ciclo 2; fase 2 cai
  # no caminho "ja implementada" (o verificador ve o codigo e aprova)
  assert_eq 2 "$(commits "$d")" "1 commit (fase 1); fase 2 nao tinha o que commitar"
  assert_contains "$d/out.log" "Gate 2 vermelho" "o ciclo comecou por um gate 2 vermelho"
  assert_contains "$d/out.log" "a sessao nao escreveu nada" "gate 1 sinalizou a sessao vazia do ciclo 2"
  assert_contains "$d/out.log" "feat(phase-1)" "fase 1 commitada apos o ciclo de correcao"
fi

# ---------------------------------------------------------------------------
# 17. Fase JA implementada em HEAD (run anterior commitada) -> reconhecida
#     sem commit, sem falhar. Regressao do bug real: o engine nao escreve
#     porque nao ha o que escrever, e o gate 1 reprovava isso.
# ---------------------------------------------------------------------------
if case_enabled already-done; then
  header "17. fase ja implementada em HEAD -> reconhecida sem commit"
  d=$(new_case already-done)
  # simula a run anterior: codigo implementado e commitado a mao, progress vazio
  mkdir -p "$d/repo/src"
  echo "impl previo" > "$d/repo/src/impl-1.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat: trabalho da run anterior"
  before=$(commits "$d")

  rc=$(run_ralph "$d" already-done --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0 (nao reprova fase ja implementada)"
  assert_contains "$d/out.log" "JA IMPLEMENTADA" "reconheceu a fase como feita"
  assert_eq "$before" "$(commits "$d")" "nenhum commit criado (nada a commitar)"
  assert_contains "$d/repo/.phases/.progress" "phase-01.md" "progresso registra a fase"
  assert_contains "$d/repo/.phases/.progress" "phase-02.md" "progresso registra a fase seguinte"
fi

# ---------------------------------------------------------------------------
# 18. Fase falhou -> avisa que o trabalho parcial ficou na arvore
# ---------------------------------------------------------------------------
if case_enabled dirty-after-fail; then
  header "18. fase falhou com trabalho na arvore -> instrui o dev"
  d=$(new_case dirty-after-fail)
  # verify-incomplete-once com 1 ciclo: escreve, testes verdes, verificador reprova
  rc=$(run_ralph "$d" verify-incomplete-once --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 1 "$rc" "exit 1"
  assert_eq 1 "$(commits "$d")" "nenhum commit"
  assert_contains "$d/out.log" "trabalho parcial desta fase ficou na arvore" "avisou sobre a arvore suja"
  assert_contains "$d/out.log" "git clean -fd" "deu a saida de descarte"
fi

# ---------------------------------------------------------------------------
# 19. --no-verify desliga o gate 3 mesmo no caminho suspeito (sessao sem
#     escrita). Escolha explicita do dev: o ralph confia no gate 2 sozinho.
# ---------------------------------------------------------------------------
if case_enabled no-verify; then
  header "19. --no-verify desliga o gate 3 ate no caminho suspeito"
  d=$(new_case no-verify)
  rc=$(run_ralph "$d" empty-diff --engine claude --test-cmd "$d/test.sh" --max-cycles 1 --no-verify)
  assert_eq 0 "$rc" "exit 0 (gate 2 verde decide sozinho)"
  assert_contains "$d/out.log" "Gate 3 pulado (--no-verify)" "skip explicito logado"
  assert_contains "$d/out.log" "Gate 2 verde contra o codigo em HEAD" "mensagem nao menciona gate 3 (nao rodou)"
  test -f "$d/state/verify_calls" && bad "nenhuma sessao verificadora gasta" || ok "nenhuma sessao verificadora gasta"
fi

# ---------------------------------------------------------------------------
# 20. RALPH_VERIFY=auto (opt-in): caminho feliz (sessao escreveu + suite verde)
#     pula o gate 3; a fase ainda commita.
# ---------------------------------------------------------------------------
if case_enabled verify-auto; then
  header "20. RALPH_VERIFY=auto pula o gate 3 no caminho feliz"
  d=$(new_case verify-auto)
  rc=$(CASE_VERIFY=auto run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_eq 3 "$(commits "$d")" "fases commitadas"
  assert_contains "$d/out.log" "Gate 3 pulado: a sessao escreveu codigo" "skip logado com a causa"
  test -f "$d/state/verify_calls" && bad "nenhuma sessao verificadora gasta" || ok "nenhuma sessao verificadora gasta"
fi

# ---------------------------------------------------------------------------
# 21. Verificador roda com modelo barato: haiku por default no claude,
#     RALPH_VERIFY_MODEL sobrepoe.
# ---------------------------------------------------------------------------
if case_enabled verify-model; then
  header "21. verificador usa modelo barato (haiku default, env sobrepoe)"
  d=$(new_case verify-model)
  # fase ja implementada em HEAD: sessao nao escreve -> gate 3 roda em auto
  mkdir -p "$d/repo/src"
  echo "impl previo" > "$d/repo/src/impl-1.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat: trabalho previo"
  rc=$(run_ralph "$d" already-done --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0"
  assert_eq "haiku" "$(cat "$d/state/verify_model" 2>/dev/null)" "verify chamado com --model haiku"
  assert_contains "$d/out.log" "modelo: haiku" "log do gate 3 informa o modelo"

  d2=$(new_case verify-model-override)
  mkdir -p "$d2/repo/src"
  echo "impl previo" > "$d2/repo/src/impl-1.txt"
  git -C "$d2/repo" add -A && git -C "$d2/repo" commit -q -m "feat: trabalho previo"
  rc=$(CASE_VERIFY_MODEL=sonnet run_ralph "$d2" already-done --engine claude --test-cmd "$d2/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0 (override)"
  assert_eq "sonnet" "$(cat "$d2/state/verify_model" 2>/dev/null)" "RALPH_VERIFY_MODEL sobrepoe o default"
fi

# ---------------------------------------------------------------------------
# 13. Laravel Sail com containers de pe -> gate 2 usa `vendor/bin/sail test`
#     (e NAO `composer test`, que rodaria no host sem PHP nem banco)
# ---------------------------------------------------------------------------
if case_enabled sail-up; then
  header "13. Laravel Sail up -> gate 2 roda sail test"
  d=$(new_case sail-up)
  make_sail_fixture "$d/repo" up
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: sail"
  rc=$(run_ralph "$d" ok --engine claude)   # sem --test-cmd: exercita a deteccao
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/out.log" "comando de teste (detectado): vendor/bin/sail artisan test --compact" "detectou sail test"
  assert_not_contains "$d/out.log" "composer test" "composer test nao foi escolhido"
  assert_contains "$d/out.log" "Sail: containers de pe" "checou containers no preflight"
  # base = 2 commits (fixture + chore: sail) + 2 fases
  assert_eq 4 "$(commits "$d")" "fases commitadas (gate 2 rodou de verdade)"
  assert_eq 2 "$(cat "$d/state/test_calls")" "a suite rodou 1x por fase, via sail"
  # o agente precisa saber qual runner usar, senao roda php artisan test no host
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "vendor/bin/sail artisan test --compact" "prompt informa o comando de teste"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "Nunca rode essas ferramentas no host" "prompt avisa sobre o container"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "Teste focado: 'vendor/bin/sail artisan test --compact --filter=" "prompt da o teste focado pelo sail"
fi

# ---------------------------------------------------------------------------
# 14. Sail com containers parados -> abort no preflight, zero tokens
# ---------------------------------------------------------------------------
if case_enabled sail-down; then
  header "14. Laravel Sail down -> abort no preflight"
  d=$(new_case sail-down)
  make_sail_fixture "$d/repo" down
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: sail"
  rc=$(run_ralph "$d" ok --engine claude)
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "containers nao estao de pe" "abortou com a causa"
  assert_contains "$d/out.log" "vendor/bin/sail up -d" "instruiu como subir o ambiente"
  assert_eq 2 "$(commits "$d")" "nenhum commit de fase"
  test -f "$d/state/impl_calls" && bad "nenhuma sessao de engine iniciada" || ok "nenhuma sessao de engine iniciada"
fi

# ---------------------------------------------------------------------------
# 15. --test-cmd sobrepoe a deteccao de Sail
# ---------------------------------------------------------------------------
if case_enabled sail-override; then
  header "15. --test-cmd sobrepoe a deteccao de Sail"
  d=$(new_case sail-override)
  make_sail_fixture "$d/repo" down   # containers parados, mas o cmd nao usa sail
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: sail"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 (nao checa containers para cmd sem sail)"
  assert_contains "$d/out.log" "comando de teste (--test-cmd)" "override respeitado"
  assert_eq 4 "$(commits "$d")" "fases commitadas"
fi

# ---------------------------------------------------------------------------
# 16. Laravel sem Sail -> composer test (regressao: nao vira sail test)
# ---------------------------------------------------------------------------
if case_enabled laravel-no-sail; then
  header "16. Laravel sem Sail -> composer test"
  d=$(new_case laravel-no-sail)
  touch "$d/repo/artisan"
  printf '{ "scripts": { "test": "phpunit" } }\n' > "$d/repo/composer.json"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: laravel"
  # nao roda ate o fim: so precisamos do preflight resolvendo o comando
  run_ralph "$d" empty-diff --engine claude --max-cycles 1 > /dev/null
  assert_contains "$d/out.log" "comando de teste (detectado): composer test" "sem sail -> composer test"
  assert_not_contains "$d/out.log" "Sail" "nao mencionou Sail"
fi

# ---------------------------------------------------------------------------
echo ""

# ---------------------------------------------------------------------------
# 22. Patches locais: smoke test da engine + pagina por fase no ai-memory
# ---------------------------------------------------------------------------
if case_enabled local-patches; then
  header "22. smoke test + ai-memory (patches locais)"

  CASE_SMOKE=1
  CASE_MEMORY=1
  d=$(new_case local-patches)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 com smoke e memoria ligados"
  assert_contains "$d/out.log" "Smoke test OK" "smoke test rodou no preflight"
  assert_contains "$d/out.log" "Memoria da fase gravada (ai-memory)" "ai-memory gravou a fase"
  assert_eq 3 "$(commits "$d")" "fases commitadas normalmente (1 fixture + 2 fases)"

  d=$(new_case local-patches-nosmoke)
  rc=$(run_ralph "$d" ok --engine claude --no-smoke --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 com --no-smoke"
  assert_contains "$d/out.log" "Smoke test pulado" "--no-smoke pula o smoke"
  assert_not_contains "$d/out.log" "Smoke test OK" "nenhuma sessao gasta no smoke"

  CASE_SMOKE=0
  CASE_MEMORY=0
fi

# ---------------------------------------------------------------------------
# 23. Verificador no codex: modelo e effort baratos por default (patch local)
# ---------------------------------------------------------------------------
if case_enabled verify-codex-defaults; then
  header "23. verificador no codex usa luna + effort low (patch local)"
  d=$(new_case verify-codex-defaults)
  mkdir -p "$d/repo/src"
  echo "impl previo" > "$d/repo/src/impl-1.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat: trabalho previo"
  rc=$(run_ralph "$d" already-done --engine codex --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0"
  assert_eq "gpt-6.2-sol" "$(cat "$d/state/verify_model" 2>/dev/null)" "verify no codex usa gpt-6.2-sol"
  assert_eq "low" "$(cat "$d/state/verify_effort" 2>/dev/null)" "verify no codex usa effort low"
  assert_contains "$d/out.log" "modelo: gpt-6.2-sol, effort: low" "log do gate 3 informa modelo e effort"

  d2=$(new_case verify-codex-override)
  mkdir -p "$d2/repo/src"
  echo "impl previo" > "$d2/repo/src/impl-1.txt"
  git -C "$d2/repo" add -A && git -C "$d2/repo" commit -q -m "feat: trabalho previo"
  CASE_VERIFY_MODEL=gpt-5.4-mini
  CASE_VERIFY_EFFORT=medium
  rc=$(run_ralph "$d2" already-done --engine codex --test-cmd "$d2/test.sh" --max-cycles 1)
  CASE_VERIFY_MODEL=""
  CASE_VERIFY_EFFORT=""
  assert_eq 0 "$rc" "exit 0 (override)"
  assert_eq "gpt-5.4-mini" "$(cat "$d2/state/verify_model" 2>/dev/null)" "RALPH_VERIFY_MODEL sobrepoe no codex"
  assert_eq "medium" "$(cat "$d2/state/verify_effort" 2>/dev/null)" "RALPH_VERIFY_EFFORT sobrepoe no codex"
fi

# ---------------------------------------------------------------------------
# 24. Ctrl-C na sessao aborta o run; nao vira ciclo de correcao (patch local)
# ---------------------------------------------------------------------------
if case_enabled sigint; then
  header "24. Ctrl-C aborta o run em vez de abrir ciclo de correcao"
  d=$(new_case sigint)
  rc=$(run_ralph "$d" sigint --engine claude --test-cmd "$d/test.sh")
  assert_eq 130 "$rc" "exit 130 (propaga o sinal)"
  assert_contains "$d/out.log" "Execucao interrompida (sinal 130)" "avisou a interrupcao"
  assert_not_contains "$d/out.log" "Ciclo de correcao" "nao abriu ciclo de correcao"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "so uma sessao de engine foi iniciada"
  assert_eq 1 "$(commits "$d")" "nenhum commit de fase (so o fixture)"
fi

# ---------------------------------------------------------------------------
# 25. Bloco TASK duplicado pelo codex nao reprova o gate 3 (patch local)
# ---------------------------------------------------------------------------
if case_enabled verify-duplicated; then
  header "25. codex duplica o bloco TASK -> gate 3 consolida por task"
  # Sem o -o gravado o veredito sai do log, onde o bloco aparece duas vezes.
  CASE_CODEX_NO_LAST=1
  d=$(new_case verify-duplicated)
  rc=$(run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 (nao reprova por cobertura)"
  assert_contains "$d/out.log" "2/2 tasks confirmadas no codigo" "contou 2 tasks, nao 4"
  assert_not_contains "$d/out.log" "cobertura incompleta" "sem falso negativo de cobertura"
  assert_eq 3 "$(commits "$d")" "as 2 fases commitadas"

  # INCOMPLETE em uma das emissoes ainda reprova: na duvida, incompleto.
  d2=$(new_case verify-duplicated-incomplete)
  rc=$(run_ralph "$d2" verify-incomplete-once --engine codex --test-cmd "$d2/test.sh" --max-cycles 1)
  assert_eq 1 "$rc" "exit 1 (INCOMPLETE vence DONE duplicado)"
  assert_contains "$d2/out.log" "tasks incompletas" "reportou a task incompleta"
  CASE_CODEX_NO_LAST=""
fi

# ---------------------------------------------------------------------------
# 26. Estado do run publicado em .phases/state/run.tsv (contrato do painel)
# ---------------------------------------------------------------------------
if case_enabled state-publish; then
  header "26. run verde publica o estado completo"
  d=$(new_case state-publish)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  state="$d/repo/.phases/state/run.tsv"

  assert_eq 0 "$rc" "exit 0"
  if [ -f "$state" ]; then ok "run.tsv publicado"; else bad "run.tsv publicado"; fi

  assert_contains "$state" "$(printf 'META\tstatus\tdone')" "META marca o run como concluido"
  assert_contains "$state" "$(printf 'META\ttotal\t2')" "META tem o total de fases"
  assert_contains "$state" "$(printf 'META\tengine\tclaude')" "META tem a engine"
  assert_contains "$state" "$(printf 'PHASE\t1\t1\tdone')" "fase 1 done"
  assert_contains "$state" "$(printf 'PHASE\t2\t2\tdone')" "fase 2 done"
  assert_contains "$state" "$(printf 'TASK\t1\t1\tdone')" "task 1 da fase 1 done"
  assert_contains "$state" "$(printf 'TASK\t2\t1\tdone')" "task 1 da fase 2 done"
  assert_contains "$state" "2:pass:" "gate 2 verde no estado"
  assert_contains "$state" "3:pass:" "gate 3 verde no estado"
  assert_contains "$state" "$(printf 'WAIT\t0')" "sem espera de limite pendente"

  # As 3 tasks do fixture (2 na fase 1, 1 na fase 2) viram 3 linhas TASK.
  assert_eq 3 "$(grep -c '^TASK' "$state")" "uma linha TASK por task do plano"
fi

# ---------------------------------------------------------------------------
# 27. Gate vermelho aparece no estado como fase failed + gate fail
# ---------------------------------------------------------------------------
if case_enabled state-red; then
  header "27. fase reprovada publica gate vermelho"
  d=$(new_case state-red)
  rc=$(run_ralph "$d" stall-after-red --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  state="$d/repo/.phases/state/run.tsv"

  assert_eq 1 "$rc" "exit 1"
  assert_contains "$state" "$(printf 'META\tstatus\tfailed')" "META marca o run como falho"
  assert_contains "$state" "$(printf 'PHASE\t1\t1\tfailed')" "fase 1 failed"
  assert_contains "$state" "2:fail:" "gate 2 vermelho no estado"
  assert_not_contains "$state" "$(printf 'PHASE\t1\t1\tdone')" "fase falha nao vira done"
fi

# ---------------------------------------------------------------------------
# 28. ralph-watch.sh --once renderiza o estado publicado
# ---------------------------------------------------------------------------
if case_enabled watch-once; then
  header "28. painel le o estado e desenha"
  d=$(new_case watch-once)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 (setup)"

  wrc=0
  # RALPH_WATCH_COLS fixa a largura: sem isso o painel le o tamanho real do
  # terminal de quem roda a suite e as colunas truncam os titulos assertados.
  RALPH_WATCH_COLS=120 bash "$WATCH" --once --no-color "$d/repo" > "$d/watch.log" 2>&1 || wrc=$?
  assert_eq 0 "$wrc" "painel sai 0"
  assert_contains "$d/watch.log" "Foundation" "titulo da fase 1 na tabela"
  assert_contains "$d/watch.log" "Feature" "titulo da fase 2 na tabela"
  assert_contains "$d/watch.log" "cria o arquivo A" "task listada na tabela"
  assert_contains "$d/watch.log" "Concluído" "status do run no cabecalho"
  assert_contains "$d/watch.log" "2/2" "barra de fases em 2/2"
  assert_contains "$d/watch.log" "3/3" "barra de tasks em 3/3"
  assert_contains "$d/watch.log" "PROGRESSO" "box de progresso"
  assert_contains "$d/watch.log" "TRABALHO ATUAL" "box do trabalho atual"
  assert_contains "$d/watch.log" "Fase / Task" "cabecalho da tabela"

  # Idade do log ativo. No Linux o `stat -f %m` do BSD imprimia o bloco do
  # filesystem antes de falhar: a conta da idade quebrava, o erro saia no
  # stderr (por cima do painel) e a idade vazia virava "0s". mtime de 2h atras
  # por python: `touch -d` do GNU e do BSD nao aceitam a mesma sintaxe.
  st="$d/repo/.phases/state/run.tsv"
  printf 'linha do log da engine\n' > "$d/repo/.phases/logs/probe.log"
  python3 -c 'import os, sys, time; t = time.time() - 7200; os.utime(sys.argv[1], (t, t))' \
    "$d/repo/.phases/logs/probe.log"
  { grep -v '^LOG' "$st"; printf 'LOG\timpl\t.phases/logs/probe.log\n'; } > "$st.new" && mv "$st.new" "$st"
  wrc=0
  RALPH_WATCH_COLS=120 bash "$WATCH" --once --no-color "$d/repo" > "$d/watch-age.log" 2> "$d/watch-age.err" || wrc=$?
  assert_eq 0 "$wrc" "painel com log ativo sai 0"
  assert_contains "$d/watch-age.log" "(há 2h0" "idade do log ativo no box de trabalho"
  assert_contains "$d/watch-age.log" "probe.log · há 2h0" "idade do log ativo no titulo do box LOG"
  assert_eq "" "$(cat "$d/watch-age.err")" "painel com log ativo nao escreve no stderr"

  # Sem estado nenhum o painel avisa em vez de estourar.
  rm -rf "$d/repo/.phases/state"
  wrc=0
  RALPH_WATCH_COLS=120 bash "$WATCH" --once --no-color "$d/repo" > "$d/watch-empty.log" 2>&1 || wrc=$?
  assert_eq 0 "$wrc" "painel sai 0 sem estado"
  assert_contains "$d/watch-empty.log" "sem run publicado" "avisa que nao ha run"
fi

# ---------------------------------------------------------------------------
# 29. --dashboard sem TTY nao aborta o run: cai no log linear
# ---------------------------------------------------------------------------
if case_enabled dashboard-no-tty; then
  header "29. --dashboard sem terminal degrada para log linear"
  d=$(new_case dashboard-no-tty)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh" --dashboard)
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/out.log" "dashboard exige um terminal" "avisou a degradacao"
  assert_contains "$d/out.log" "RELATORIO FINAL" "relatorio final continua na saida"
  assert_eq 3 "$(commits "$d")" "as 2 fases commitadas normalmente"
fi

# ---------------------------------------------------------------------------
# 30. Gate 3 e read-only DE VERDADE no claude
#     --dangerously-skip-permissions auto-aprova tudo, entao --allowedTools nao
#     restringe nada: o "verificador read-only" conseguia escrever. Se ele
#     consertasse a task que ia reprovar, o veredito viria DONE e o `git add -A`
#     commitaria codigo que o gate 2 — que roda ANTES do gate 3 — nunca testou.
# ---------------------------------------------------------------------------
if case_enabled verify-readonly; then
  header "30. gate 3 read-only no claude"
  d=$(new_case verify-readonly)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/state/verify_disallowed" "Write" "verificador recebe deny de Write"
  assert_contains "$d/state/verify_disallowed" "Edit" "verificador recebe deny de Edit"
  assert_contains "$d/state/verify_disallowed" "Bash" "verificador recebe deny de Bash"
  assert_not_contains "$d/state/verify_disallowed" "MultiEdit" "sem MultiEdit (o CLI rejeita: tool inexistente)"
  assert_eq 1 "$(cat "$d/state/verify_strict")" "verificador roda sem MCP (--strict-mcp-config)"
  assert_eq "Read,Glob,Grep" "$(cat "$d/state/verify_tools" 2>/dev/null)" "verificador so tem Read/Glob/Grep (--tools)"
  assert_eq 1 "$(cat "$d/state/verify_noskills" 2>/dev/null)" "verificador sem listagem de skills (--disable-slash-commands)"
fi

# ---------------------------------------------------------------------------
# 31. Memoria por fase: pagina no ai-memory, sem sessao de engine
#     `ai-memory write-page` e deterministico: nenhuma sessao a mais (impl_calls
#     nao muda), vale nas duas engines, e roda DEPOIS do commit — o SHA da
#     pagina e o da fase fechada.
# ---------------------------------------------------------------------------
if case_enabled memory-page; then
  header "31. pagina por fase no ai-memory, pos-commit, sem sessao extra"
  d=$(new_case memory-page)
  rc=$(CASE_MEMORY=1 run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_eq 2 "$(cat "$d/state/memory_calls" 2>/dev/null || echo 0)" "1 write-page por fase (2 fases)"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "memoria nao abre sessao de engine"
  assert_eq 3 "$(commits "$d")" "as 2 fases seguem commitadas"
  assert_contains "$d/state/memory_args-1" "--path ralph/init/phase-01.md" "pagina da fase 1 em ralph/<feature>/"
  assert_contains "$d/state/memory_args-2" "--path ralph/init/phase-02.md" "pagina da fase 2 em ralph/<feature>/"
  assert_contains "$d/state/memory_args-1" "--tier episodic" "tier episodic"
  assert_contains "$d/state/memory_args-1" "--tag ralph --tag init" "tags ralph + feature"
  assert_contains "$d/state/memory_args-1" "--body -" "corpo via stdin"
  assert_contains "$d/state/memory_body-1" "# init — Phase 1: Foundation" "titulo da pagina"
  assert_contains "$d/state/memory_body-1" "cria o arquivo A" "plano da fase no corpo"
  phase1=$(git -C "$d/repo" log --format=%h --grep='feat(phase-1)')
  assert_eq "$phase1" "$(cat "$d/state/memory_head-1" 2>/dev/null)" "gravada com a fase 1 ja commitada"
  assert_contains "$d/state/memory_body-1" "Commit: \`$phase1\`" "SHA da fase no corpo"
  assert_contains "$d/state/memory_body-1" "src/impl-1.txt" "arquivos da fase no corpo"

  d=$(new_case memory-page-codex)
  rc=$(CASE_MEMORY=1 run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "codex: exit 0"
  assert_eq 2 "$(cat "$d/state/memory_calls" 2>/dev/null || echo 0)" "codex tambem grava 1 pagina por fase"
fi

# ---------------------------------------------------------------------------
# 32. Contexto do prompt vem dos irmaos do input, nao de caminho fixo
#     Caminho hardcoded que nao existe faz TODA sessao — implementacao e cada
#     ciclo de correcao — queimar tool calls procurando arquivo fantasma.
# ---------------------------------------------------------------------------
if case_enabled sibling-docs; then
  header "32. docs irmaos do input entram no prompt"
  d=$(new_case sibling-docs)
  fd="$d/repo/docs/features/barcode"
  mkdir -p "$fd"
  cat > "$fd/project-phases.md" <<'PLAN'
# Barcode — Project Phases

<!-- inputs: x -->

## Phase 1: Foundation

**Read first:** `feature-description.md` next to this file, section "Overview"; rule BR-02; `docs/features/barcode/database-schema.md`, table `sales`.

- [ ] **Task:** cria o arquivo A
- [ ] `tests/scan` (new file) covers these scenarios, one test case each:
  - cashier scans → item added (US-1.1)

## Phase 2: Feature

- [ ] **Task:** cria o arquivo C
PLAN
  cat > "$fd/user-stories.md" <<'DOC'
# User Stories

### 1. Barcode

**US-1.1** — As a cashier, I want to scan.

- Given a product
- Then it is added

**US-1.2** — As a manager, I want reports.

- Given sales
DOC
  cat > "$fd/feature-description.md" <<'DOC'
# Feature Description

## Overview

Visao geral da feature.

## Business Rules

1. **BR-01 — Scan unico:** um scan por item.
2. **BR-02 — Sem duplicado:** nada duplicado.

## UI

Tela de caixa.
DOC
  printf '# schema\n\n## New Tables\n\n```dbml\nTable sales {\n  id int [pk]\n}\n\nTable refunds {\n  id int [pk]\n}\n```\n' > "$fd/database-schema.md"
  echo "# brief" > "$fd/feature-brief.md"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: feature docs"

  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh" docs/features/barcode/project-phases.md)
  assert_eq 0 "$rc" "exit 0"
  prompt="$d/repo/.phases/prompts/phase-01.cycle-1.txt"
  assert_contains "$prompt" "docs/features/barcode/user-stories.md" "user-stories irmao listado"
  assert_contains "$prompt" "docs/features/barcode/database-schema.md" "database-schema irmao listado"
  assert_not_contains "$prompt" "docs/features/barcode/project-phases.md" "o proprio plano nao se auto-lista"
  assert_not_contains "$prompt" ".spec/init/project-description.md" "sem caminho fantasma do layout antigo"

  # Contexto sob demanda: so o que a fase cita, recortado; o resto so por caminho.
  # Mandar ler os docs fazia 25 de 26 sessoes lerem todos, inteiros (~19k tokens).
  assert_contains "$prompt" "## Contexto desta fase" "recorte do que a fase cita"
  assert_contains "$prompt" "Visao geral da feature." "secao citada no Read first"
  assert_contains "$prompt" "**BR-02 — Sem duplicado:**" "regra citada"
  assert_not_contains "$prompt" "BR-01 — Scan unico" "regra nao citada fica fora"
  assert_contains "$prompt" "**US-1.1** — As a cashier" "story citada no cenario de teste"
  assert_not_contains "$prompt" "US-1.2** — As a manager" "story nao citada fica fora"
  assert_not_contains "$prompt" "Tela de caixa." "secao nao citada fica fora"
  assert_contains "$prompt" "Table sales {" "tabela citada: bloco DBML (documento citado com caminho casa pelo nome)"
  assert_not_contains "$prompt" "Table refunds {" "tabela nao citada fica fora"
  assert_contains "$prompt" "Nao leia inteiros" "docs completos so para consulta pontual"
  assert_contains "$prompt" "O gate 2 executa" "implementacao delega suite completa ao gate 2"
  assert_not_contains "$prompt" "rode a suite completa UMA vez" "implementacao sem suite completa obrigatoria"
  assert_not_contains "$prompt" "docs/features/barcode/feature-brief.md" "brief fora da lista de consulta"
  p2="$d/repo/.phases/prompts/phase-02.cycle-1.txt"
  assert_not_contains "$p2" "## Contexto desta fase" "fase sem citacao: sem recorte"
  assert_contains "$p2" "## Documentos do plano" "fase sem citacao: caminhos para consulta"
fi

# ---------------------------------------------------------------------------
# 33. Re-rodar preserva os logs da execucao anterior
#     A mensagem de falha manda conferir .phases/logs/, e o caminho para
#     conferir passa por re-rodar o ralph: apagar tudo perdia o log no ato
#     de ir busca-lo.
# ---------------------------------------------------------------------------
if case_enabled logs-survive-rerun; then
  header "33. logs sobrevivem ao re-run"
  d=$(new_case logs-survive-rerun)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 (1a execucao)"
  ls "$d/repo/.phases/logs/phase-01.cycle-1.log" > /dev/null 2>&1 \
    && ok "log da fase 1 existe apos a 1a execucao" \
    || bad "log da fase 1 existe apos a 1a execucao"

  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 (re-run)"
  ls "$d/repo/.phases/logs/phase-01.cycle-1.log" > /dev/null 2>&1 \
    && ok "log da 1a execucao sobreviveu ao re-run" \
    || bad "log da 1a execucao sobreviveu ao re-run"
fi

# ---------------------------------------------------------------------------
# 34. "usage limit reached" citado numa sessao que terminou limpa nao dorme
#     No claude o log do modo impl e UMA linha de JSON: `tail -n 20` devolve o
#     arquivo inteiro, entao a frase citada pelo proprio agente cairia no grep
#     de limite e o ralph dormiria e re-rodaria a MESMA fase, ate 20x.
# ---------------------------------------------------------------------------
if case_enabled false-limit-json; then
  header "34. limite citado com is_error=false nao dispara espera"
  d=$(new_case false-limit-json)
  rc=$(run_ralph "$d" false-limit-json --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_not_contains "$d/out.log" "Limite de uso atingido" "nao tratou o texto citado como limite"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "1 sessao por fase, sem re-execucao por espera"
  assert_eq 3 "$(commits "$d")" "as 2 fases commitadas"
fi

# ---------------------------------------------------------------------------
# 35. geometria do quadro vivo do painel
#
# O --once (caso 28) nao serve para isto: ele nao rola, nao preenche a altura e
# nao emite \033[K nenhum. E o quadro vivo que tem geometria.
#
# O que esta sendo travado aqui ja quebrou de tres jeitos diferentes, e nenhum
# deles aparece lendo o texto da saida — so o DESENHO:
#   1. \033[K depois do conteudo comia o ultimo glifo da linha (a borda direita
#      inteira do painel sumia), porque com o autowrap desligado o cursor
#      ESTACIONA na ultima coluna e o EL apaga da posicao dele INCLUSIVE.
#   2. a sobra do corpo da tabela vinha como linha em branco, partindo a caixa
#      ao meio numa tela alta.
#   3. numa tela estreita a soma das colunas passava de COLS e o terminal
#      cortava a borda direita.
#
# Precisa de pty: sem TTY no stdout o painel cai em --once. O `script` do BSD
# exige tty no stdin (nao serve em pipe nem CI), entao o pty vem do python3.
# ---------------------------------------------------------------------------
if case_enabled watch-frame; then
  header "35. painel desenha o quadro na geometria da tela"
  d=$(new_case watch-frame)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 (setup)"

  if ! command -v python3 > /dev/null 2>&1; then
    echo "  (pulado: sem python3 para abrir um pty)"
  else
    # NAO pode se chamar pty.py: sombrearia o modulo pty da stdlib.
    cat > "$d/frame-probe.py" <<'PTY_EOF'
import fcntl, os, pty, re, select, signal, struct, sys, termios, time

rows, cols, out_path, script, repo = (
    int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5])

pid, fd = pty.fork()
if pid == 0:
    env = dict(os.environ, RALPH_WATCH_LINES=str(rows), RALPH_WATCH_COLS=str(cols))
    os.execvpe("bash", ["bash", script, repo], env)

fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
buf, deadline = b"", time.time() + 3
while time.time() < deadline:
    r, _, _ = select.select([fd], [], [], 0.2)
    if not r:
        continue
    try:
        chunk = os.read(fd, 65536)
    except OSError:
        break
    if not chunk:
        break
    buf += chunk
try:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
except OSError:
    pass

# O pty devolve CRLF. Sem normalizar, "\033[K\n" nunca casa e a contagem que
# distingue o EL depois do conteudo do EL antes dele da sempre zero.
data = buf.decode("utf-8", "replace").replace("\r\n", "\n")
# O quadro inteiro sai num printf so, comecando em \033[H.
frames = data.split("\033[H")
frame = frames[-1].split("\033[J")[0] if len(frames) > 1 else ""
# O pty devolve CRLF: sem tirar o \r toda linha mede uma coluna a mais e
# nenhuma delas "termina" na borda.
lines = frame.split("\n")
plain = [re.sub(r"\033\[[0-9;?]*[A-Za-z]", "", ln).replace("\r", "") for ln in lines]

# Borda direita: a ultima coluna de toda linha de caixa tem que sobreviver ao
# desenho. Linha de caixa e a que comeca com um glifo de moldura.
box = [ln for ln in plain if ln[:1] in "┌├└│"]
no_right_edge = [ln for ln in box if ln[-1:] not in "┐┤┘│█"]

with open(out_path, "w") as fh:
    fh.write("frame_lines=%d\n" % len(lines))
    fh.write("max_width=%d\n" % max([len(ln) for ln in plain] or [0]))
    # A invariante do EL: toda linha do quadro COMECA limpando a si mesma. Com o
    # \033[K no fim em vez do inicio, o cursor parado na ultima coluna faz o EL
    # apagar o glifo que acabou de ser escrito — a borda direita inteira. Contar
    # "\033[K\n" nao serve: uma linha em branco com o EL no inicio produz
    # exatamente a mesma sequencia.
    fh.write("linhas_com_el_no_inicio=%d\n" % len([ln for ln in lines if ln.startswith("\033[K")]))
    fh.write("linhas_sem_el_no_inicio=%d\n" % len([ln for ln in lines if not ln.startswith("\033[K")]))
    fh.write("box_lines=%d\n" % len(box))
    fh.write("sem_borda_direita=%d\n" % len(no_right_edge))
PTY_EOF

    # Duas geometrias: 90 colunas com a tabela folgada, e 78 — abaixo das 84 em
    # que COL_NAME bate no piso e a soma das colunas passava de COLS.
    probe_frame() { # <linhas> <colunas>
      local r="$1" c="$2" tag="${1}x${2}"
      frame_lines=0; max_width=0; box_lines=0; sem_borda_direita=1
      linhas_com_el_no_inicio=0; linhas_sem_el_no_inicio=1
      python3 "$d/frame-probe.py" "$r" "$c" "$d/frame-$tag.txt" "$WATCH" "$d/repo" \
        > "$d/probe-$tag.log" 2>&1 || true
      if [ ! -s "$d/frame-$tag.txt" ]; then
        bad "$tag: painel desenhou um quadro no pty (ver $d/probe-$tag.log)"
        return 0
      fi
      # shellcheck disable=SC1090
      . "$d/frame-$tag.txt"
      assert_eq "$r" "$frame_lines"       "$tag: o quadro ocupa as $r linhas da tela"
      assert_eq "$c" "$max_width"         "$tag: nenhuma linha passa das $c colunas"
      assert_eq 0   "$linhas_sem_el_no_inicio" "$tag: toda linha comeca limpando a si mesma"
      assert_eq 0   "$sem_borda_direita"  "$tag: toda linha de caixa fecha na borda direita"
      if [ "$linhas_com_el_no_inicio" -eq "$r" ]; then
        ok "$tag: as $r linhas do quadro levam o \\033[K no inicio"
      else
        bad "$tag: as $r linhas do quadro levam o \\033[K no inicio (veio $linhas_com_el_no_inicio)"
      fi
      if [ "$box_lines" -ge 10 ]; then
        ok "$tag: o quadro tem caixas desenhadas ($box_lines linhas)"
      else
        bad "$tag: o quadro tem caixas desenhadas (veio $box_lines)"
      fi
    }
    probe_frame 30 90
    probe_frame 30 78
  fi
fi

# ---------------------------------------------------------------------------
# 36. Memoria falha aberta: sem binario, servidor fora ou escrita recusada, o
#     run segue verde e as fases sao commitadas. Memoria e registro, nao gate.
# ---------------------------------------------------------------------------
if case_enabled memory-fail-open; then
  header "36. ai-memory ausente ou fora do ar nao derruba o run"
  d=$(new_case memory-missing)
  rc=$(CASE_MEMORY=1 CASE_MEMORY_BIN=/nao/existe/ai-memory \
       run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "sem binario: exit 0"
  assert_contains "$d/out.log" "ai-memory nao encontrado" "sem binario: memoria desligada no preflight"
  assert_eq 3 "$(commits "$d")" "sem binario: fases commitadas"

  d=$(new_case memory-down)
  rc=$(CASE_MEMORY=1 CASE_MEMORY_STATUS=1 run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "servidor fora: exit 0"
  assert_contains "$d/out.log" "Servidor do ai-memory fora do ar" "servidor fora: aviso no preflight"
  assert_eq 0 "$(cat "$d/state/memory_calls" 2>/dev/null || echo 0)" "servidor fora: nenhuma escrita tentada"

  d=$(new_case memory-write-fails)
  rc=$(CASE_MEMORY=1 CASE_MEMORY_WRITE=1 run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "escrita recusada: exit 0"
  assert_contains "$d/out.log" "Falha ao gravar a memoria da fase (ai-memory" "escrita recusada: aviso por fase"
  assert_eq 3 "$(commits "$d")" "escrita recusada: fases commitadas"

  d=$(new_case memory-legacy-env)
  rc=$(CASE_MEM0_USER=alguem run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "variavel antiga: exit 0"
  assert_contains "$d/out.log" "RALPH_MEM0/RALPH_MEM0_USER foram removidas" "variavel antiga do mem0 avisa"
fi

# ---------------------------------------------------------------------------
# 37. Isolamento dos hooks do ai-memory no claude
#     O SessionStart do ai-memory consome handoffs (GET destrutivo) e injeta
#     contexto. Toda sessao do ralph — smoke, impl, gate 3 — roda sem a config
#     de usuario e recebe de volta essa mesma config MENOS os hooks do ai-memory:
#     model, plugins e os demais hooks do usuario continuam.
# ---------------------------------------------------------------------------
if case_enabled hook-isolation-claude; then
  header "37. claude: sessoes do ralph sem os hooks do ai-memory"
  d=$(new_case hook-isolation-claude)
  cat > "$d/claude-home/settings.json" <<'JSON'
{
  "model": "opus",
  "hooks": {
    "PreToolUse": [
      { "matcher": "Bash", "hooks": [ { "type": "command", "command": "rtk hook claude" } ] },
      { "matcher": "", "hooks": [ { "type": "command", "command": "/bin/ai-memory hook --event pre-tool-use --agent claude-code" } ] }
    ],
    "SessionStart": [
      { "matcher": "", "hooks": [ { "type": "command", "command": "/bin/ai-memory hook --event session-start --agent claude-code" } ] }
    ]
  },
  "enabledPlugins": { "mktux@mktux-harness": true }
}
JSON
  rc=$(CASE_SMOKE=1 run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/out.log" "Hooks isolados das sessoes do ralph [ai-memory]" "preflight anuncia o isolamento"
  sessions=$(( $(cat "$d/state/impl_calls") + $(cat "$d/state/verify_calls" 2>/dev/null || echo 0) ))
  assert_eq "$sessions" "$(count_lines "$d/state/setting_sources")" "toda sessao (smoke, impl, gate 3) isolada"
  assert_eq "project,local" "$(sort -u "$d/state/setting_sources" 2>/dev/null)" "sem a camada user de settings"
  assert_not_contains "$d/state/settings_json" "ai-memory" "config devolvida sem os hooks do ai-memory"
  assert_not_contains "$d/state/settings_json" "SessionStart" "evento que so tinha ai-memory some"
  assert_contains "$d/state/settings_json" "rtk hook claude" "demais hooks do usuario continuam"
  assert_contains "$d/state/settings_json" '"model":"opus"' "model do usuario continua"
  assert_contains "$d/state/settings_json" "mktux@mktux-harness" "plugins do usuario continuam"
  settings_path=$(cat "$d/state/settings_path" 2>/dev/null)
  assert_eq "-rw-------" "$(cat "$d/state/settings_perm" 2>/dev/null)" "settings vai por arquivo 0600, nao por argv"
  case "$settings_path" in
    "$d/repo"/*) bad "settings fora do repo (veio $settings_path)" ;;
    *) ok "settings fora do repo" ;;
  esac
  if [ -n "$settings_path" ] && [ ! -e "$settings_path" ]; then
    ok "settings temporario apagado no fim do run"
  else
    bad "settings temporario apagado no fim do run (sobrou $settings_path)"
  fi

  d=$(new_case hook-isolation-claude-off)
  cp "$TMP/hook-isolation-claude/claude-home/settings.json" "$d/claude-home/"
  rc=$(CASE_HOOK_ISOLATION=0 run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "RALPH_HOOK_ISOLATION=0: exit 0"
  assert_eq 0 "$(count_lines "$d/state/setting_sources")" "RALPH_HOOK_ISOLATION=0 desliga"

  d=$(new_case hook-isolation-claude-none)
  echo '{ "model": "opus", "statusLine": { "command": "echo ai-memory" } }' > "$d/claude-home/settings.json"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "sem hooks do ai-memory: exit 0"
  assert_eq 0 "$(count_lines "$d/state/setting_sources")" "nome fora dos hooks nao isola nada"

  # ai-memory 3.0+ como plugin de marketplace: mesmos hooks, vindos do plugin.
  d=$(new_case hook-isolation-claude-plugin)
  cat > "$d/claude-home/settings.json" <<'JSON'
{
  "model": "opus",
  "enabledPlugins": { "ai-memory@ai-memory": true, "mktux@mktux-harness": true }
}
JSON
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "plugin do ai-memory: exit 0"
  assert_contains "$d/out.log" "Hooks isolados das sessoes do ralph [ai-memory]" "plugin sem hooks no settings tambem isola"
  sessions=$(( $(cat "$d/state/impl_calls") + $(cat "$d/state/verify_calls" 2>/dev/null || echo 0) ))
  assert_eq "$sessions" "$(count_lines "$d/state/setting_sources")" "toda sessao roda sem o plugin"
  assert_contains "$d/state/settings_json" '"ai-memory@ai-memory":false' "plugin do ai-memory desligado na sessao"
  assert_contains "$d/state/settings_json" '"mktux@mktux-harness":true' "demais plugins continuam ligados"

  d=$(new_case hook-isolation-claude-plugin-off)
  echo '{ "enabledPlugins": { "ai-memory@ai-memory": false } }' > "$d/claude-home/settings.json"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "plugin desligado: exit 0"
  assert_eq 0 "$(count_lines "$d/state/setting_sources")" "plugin ja desligado nao isola nada"
fi

# ---------------------------------------------------------------------------
# 38. Isolamento dos hooks do ai-memory no codex
#     Desliga por hooks.state so os handlers do ai-memory, com a chave que o
#     codex usa: <hooks.json>:<evento snake_case>:<grupo>:<handler>. Os outros
#     handlers do mesmo grupo continuam.
# ---------------------------------------------------------------------------
if case_enabled hook-isolation-codex; then
  header "38. codex: sessoes do ralph sem os hooks do ai-memory"
  d=$(new_case hook-isolation-codex)
  cat > "$d/codex-home/hooks.json" <<'JSON'
{
  "hooks": {
    "SessionStart": [
      { "matcher": "", "hooks": [ { "type": "command", "command": "/bin/ai-memory hook --event session-start --agent codex" } ] }
    ],
    "PreToolUse": [
      { "matcher": "", "hooks": [
        { "type": "command", "command": "echo meu-hook" },
        { "type": "command", "command": "/bin/ai-memory hook --event pre-tool-use --agent codex" }
      ] }
    ],
    "UserPromptSubmit": [
      { "matcher": "", "hooks": [ { "type": "command", "command": "/bin/ai-memory hook --event user-prompt-submit --agent codex" } ] }
    ]
  }
}
JSON
  rc=$(run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  hooks_json="$d/codex-home/hooks.json"
  assert_eq 0 "$rc" "exit 0"
  sessions=$(( $(cat "$d/state/impl_calls") + $(cat "$d/state/verify_calls" 2>/dev/null || echo 0) ))
  assert_eq "$sessions" "$(count_lines "$d/state/hook_overrides")" "toda sessao (impl, gate 3) isolada"
  expected="hooks.state={\"$hooks_json:session_start:0:0\"={enabled=false},\"$hooks_json:pre_tool_use:0:1\"={enabled=false},\"$hooks_json:user_prompt_submit:0:0\"={enabled=false}}"
  assert_eq "$expected" "$(sort -u "$d/state/hook_overrides" 2>/dev/null)" "desliga so os handlers do ai-memory, chave no formato do codex"

  assert_eq 0 "$(count_lines "$d/state/plugin_overrides")" "sem plugin no config.toml: plugins intocado"

  d=$(new_case hook-isolation-codex-off)
  cp "$TMP/hook-isolation-codex/codex-home/hooks.json" "$d/codex-home/"
  rc=$(CASE_HOOK_ISOLATION=0 run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "RALPH_HOOK_ISOLATION=0: exit 0"
  assert_eq 0 "$(count_lines "$d/state/hook_overrides")" "RALPH_HOOK_ISOLATION=0 desliga"

  # ai-memory 3.0+ como plugin de marketplace: o codex grava a tabela do plugin
  # no config.toml. Desliga o plugin inteiro, por merge em plugins.
  d=$(new_case hook-isolation-codex-plugin)
  cat > "$d/codex-home/config.toml" <<'TOML'
model = "gpt-5"

[plugins."ai-memory@ai-memory"]
enabled = true

[plugins."mktux@mktux-harness"]
enabled = true
TOML
  rc=$(run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "plugin do ai-memory: exit 0"
  assert_contains "$d/out.log" "Hooks isolados das sessoes do ralph [ai-memory]" "plugin sem hooks.json tambem isola"
  sessions=$(( $(cat "$d/state/impl_calls") + $(cat "$d/state/verify_calls" 2>/dev/null || echo 0) ))
  assert_eq "$sessions" "$(count_lines "$d/state/plugin_overrides")" "toda sessao (impl, gate 3) roda sem o plugin"
  assert_eq 'plugins={"ai-memory@ai-memory"={enabled=false}}' "$(sort -u "$d/state/plugin_overrides" 2>/dev/null)" "desliga so o plugin do ai-memory"
  assert_eq 0 "$(count_lines "$d/state/hook_overrides")" "sem hooks.json: hooks.state intocado"
fi

# ---------------------------------------------------------------------------
# 39. Perfil de stack: so o diretorio atual; perfil resolve antes do manifest
# ---------------------------------------------------------------------------
if case_enabled profile-detect; then
  header "39. perfil de stack no diretorio atual; perfil resolve antes do manifest"
  d=$(new_case profile-laravel)
  touch "$d/repo/artisan"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: laravel"
  # nao roda ate o fim: so precisamos do preflight resolvendo o comando
  run_ralph "$d" empty-diff --engine claude --max-cycles 1 > /dev/null
  assert_contains "$d/out.log" "Perfil de stack: laravel" "artisan -> perfil laravel"
  assert_contains "$d/out.log" "comando de teste (detectado): php artisan test" "laravel sem Sail nem composer test -> php artisan test"

  d=$(new_case profile-node)
  printf '{ "scripts": { "test": "exit 0" } }\n' > "$d/repo/package.json"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: node"
  run_ralph "$d" empty-diff --engine claude --max-cycles 1 > /dev/null
  assert_contains "$d/out.log" "Perfil de stack: node" "package.json -> perfil node"
  assert_contains "$d/out.log" "comando de teste (detectado): npm test" "perfil node -> scripts.test"

  # O ralph nao sobe diretorios: os caminhos do perfil (vendor/bin/sail) sao
  # relativos a raiz, e Laravel numa subpasta nao e o projeto que ele commita.
  d=$(new_case profile-subdir)
  mkdir -p "$d/repo/backend" && touch "$d/repo/backend/artisan"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: monorepo"
  run_ralph "$d" empty-diff --engine claude --max-cycles 1 > /dev/null
  assert_not_contains "$d/out.log" "Perfil de stack" "artisan so em subpasta -> sem perfil na raiz"
fi

# ---------------------------------------------------------------------------
# 40. Comando do gate 2 exportado para as sessoes: o test-runner roda o mesmo
# ---------------------------------------------------------------------------
if case_enabled session-test-cmd; then
  header "40. RALPH_TEST_CMD chega a toda sessao (impl e gate 3)"
  for engine in claude codex; do
    d=$(new_case "session-test-cmd-$engine")
    rc=$(run_ralph "$d" ok --engine "$engine" --test-cmd "$d/test.sh")
    assert_eq 0 "$rc" "$engine: exit 0"
    assert_eq "$d/test.sh" "$(sort -u "$d/state/session_test_cmd" 2>/dev/null)" "$engine: toda sessao recebeu o comando do gate 2"
  done
fi

# ---------------------------------------------------------------------------
# 41. Copia avulsa do ralph.sh (RALPH_BIN) acha a lib por MKTUX_HARNESS_ROOT
# ---------------------------------------------------------------------------
if case_enabled ralph-copy; then
  header "41. copia avulsa do ralph.sh acha a lib de perfis por MKTUX_HARNESS_ROOT"
  d=$(new_case ralph-copy)
  mkdir -p "$d/copy" && cp "$RALPH" "$d/copy/ralph.sh"
  rc=$(MKTUX_HARNESS_ROOT="" RALPH="$d/copy/ralph.sh" run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "sem MKTUX_HARNESS_ROOT: exit 1"
  assert_contains "$d/out.log" "Aponte MKTUX_HARNESS_ROOT" "diz como apontar para o plugin"
  test -f "$d/state/impl_calls" && bad "nenhuma sessao iniciada sem a lib" || ok "nenhuma sessao iniciada sem a lib"
  rc=$(RALPH="$d/copy/ralph.sh" run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "com MKTUX_HARNESS_ROOT: exit 0"
fi

# ---------------------------------------------------------------------------
# 42. Prompt de implementacao: teste focado durante, suite completa uma vez,
#     e nenhum convite a consultar memoria (sessao fria).
#     "Rode a suite SEMPRE com <cmd>" fez um run real rodar 20 suites completas
#     numa sessao, sem nenhuma execucao filtrada.
# ---------------------------------------------------------------------------
if case_enabled impl-prompt; then
  header "42. prompt: teste focado, suite pelo gate 2, sem memoria"
  d=$(new_case impl-prompt)
  rc=$(run_ralph "$d" test-red-once --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  for p in "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "$d/repo/.phases/prompts/phase-01.cycle-2.txt"; do
    kind=$(basename "$p" .txt)
    assert_contains "$p" "rode os testes afetados" "$kind: teste focado durante o trabalho"
    assert_contains "$p" "O gate 2 roda o comando completo" "$kind: suite completa no gate 2"
    assert_not_contains "$p" "rode o comando acima UMA vez" "$kind: sem suite completa obrigatoria"
    assert_not_contains "$p" "Rode a suite SEMPRE" "$kind: sem a ordem de suite a cada item"
    assert_not_contains "$p" "use-a para entender o historico" "$kind: sem convite a memoria"
    assert_contains "$p" "nao consulte memoria de sessoes anteriores" "$kind: sessao fria declarada"
  done

  # Cada perfil diz como rodar o teste focado no runner dele.
  d=$(new_case impl-prompt-node)
  printf '{ "scripts": { "test": "exit 0" } }\n' > "$d/repo/package.json"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: node"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "node: exit 0"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "Teste focado: 'npm test -- " "node: teste focado pelo script de teste"

  d=$(new_case impl-prompt-python)
  printf '[project]\nname = "x"\n\n[tool.pytest.ini_options]\n' > "$d/repo/pyproject.toml"
  touch "$d/repo/uv.lock"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: python"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "python: exit 0"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "Teste focado: 'uv run pytest " "python: teste focado pelo runner do projeto"
fi

# ---------------------------------------------------------------------------
# 43. Prompt do verificador: tasks numeradas pelo ralph e ponto de partida.
#     Contando sozinho o verificador emitiu TASK 9 numa fase de 8; sem ponto
#     de partida explorou o repo inteiro (1,3M tokens por sessao).
# ---------------------------------------------------------------------------
if case_enabled verify-prompt; then
  header "43. verificador recebe tasks numeradas e arquivos alterados"
  d=$(new_case verify-prompt)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  vp="$d/repo/.phases/prompts/phase-01.verify-1.txt"
  assert_contains "$vp" "1. **Task:** cria o arquivo A" "task 1 numerada pelo ralph"
  assert_contains "$vp" "2. **Task:** cria o arquivo B" "task 2 numerada pelo ralph"
  assert_contains "$vp" "de 1 a 2" "faixa de indices explicita"
  assert_contains "$vp" "src/impl-1.txt" "arquivo alterado na fase listado"
  assert_not_contains "$vp" ".phases/" "estado do run fora da lista"
  assert_contains "$vp" "NAO rode build, testes, typecheck nem lint" "proibe rodar build e teste"
  assert_contains "$vp" "node_modules" "proibe ler dependencias de terceiros"
  # Lockfile proibido sem excecao: task sobre o lockfile virava INCOMPLETE
  # "nao foi lido" com o codigo certo (num run real).
  assert_contains "$vp" "Lockfile so quando uma task ou contestacao o citar" "lockfile: liberado quando a task o cita"
  assert_contains "$vp" "e nunca inteiro: busque" "lockfile: busca pelo nome, sem ler inteiro"
  # Task de teste: lista de cenarios fechada. Sem isso o verificador inventa a
  # lista a cada ciclo e o alvo da correcao muda sem o plano mudar.
  assert_contains "$vp" "Nao exija cenario, classe ou camada" "task de teste: so os cenarios listados"
  assert_contains "$vp" "o PoC e a referencia do achado, nao um" "cenario com PoC: o PoC e referencia, nao roteiro"
  assert_contains "$vp" "INCOMPLETE cita o cenario que falta" "task de teste: INCOMPLETE aponta o bullet"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "menos um caso de teste por cenario listado" "impl: pelo menos um caso de teste por cenario"

  d=$(new_case verify-prompt-head)
  mkdir -p "$d/repo/src"
  echo "impl previo" > "$d/repo/src/impl-1.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat: trabalho previo"
  rc=$(run_ralph "$d" already-done --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "ja implementada: exit 0"
  assert_contains "$d/repo/.phases/prompts/phase-01.verify-1.txt" "Nenhum arquivo alterado nesta fase" "sem diff: aponta para HEAD"

  # O awk do macOS conta bytes: a task cortada no meio de um acento deixava o
  # prompt com UTF-8 invalido, o codex recusava o stdin inteiro e uma fase de
  # um run real parou "sem veredito" com a suite verde.
  d=$(new_case verify-prompt-utf8)
  prefix='**Task:** cria o arquivo A '
  # A implementacao corta em 120 depois de tirar os "**"; o verificador, em 300 sem tirar.
  mid="$prefix$(printf '%*s' $((123 - ${#prefix})) '' | tr ' ' 'a')é"
  long="$mid$(printf '%*s' $((299 - $(printf '%s' "$mid" | wc -c))) '' | tr ' ' 'b')é fim"
  awk -v long="$long" '{ if ($0 == "- [ ] **Task:** cria o arquivo A") print "- [ ] " long; else print }' \
    <<< "$PHASES_FIXTURE" > "$d/repo/.spec/init/project-phases.md"
  git -C "$d/repo" commit -qam "chore: task com acento no limite do corte"
  rc=$(run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "acento no limite do corte: exit 0"
  for p in phase-01.verify-1.txt phase-01.cycle-1.txt; do
    utf8=0
    iconv -f UTF-8 -t UTF-8 "$d/repo/.phases/prompts/$p" > /dev/null 2>&1 || utf8=1
    assert_eq 0 "$utf8" "$p: UTF-8 valido com a task cortada"
  done
  assert_contains "$d/repo/.phases/prompts/phase-01.verify-1.txt" "1. **Task:** cria o arquivo A" "task longa continua numerada"
fi

# ---------------------------------------------------------------------------
# 44. Codex: veredito pela mensagem final (-o), nunca por uma de run anterior
# ---------------------------------------------------------------------------
if case_enabled verify-last-message; then
  header "44. codex: gate 3 le a mensagem final gravada com -o"
  d=$(new_case verify-last-message)
  rc=$(run_ralph "$d" verify-last-only --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 (veredito so no -o)"
  assert_contains "$d/state/verify_last_path" ".phases/logs/phase-02.verify-1.last.txt" "-o ao lado do log do verificador"
  assert_eq 3 "$(commits "$d")" "as 2 fases commitadas"

  # Arquivo de um run anterior com tudo DONE; a engine deste run nao grava o
  # -o e reprova no log. Ler o arquivo velho aprovaria a fase.
  d=$(new_case verify-last-stale)
  mkdir -p "$d/repo/.phases/logs"
  printf 'TASK 1: DONE\nTASK 2: DONE\n' > "$d/repo/.phases/logs/phase-01.verify-1.last.txt"
  CASE_CODEX_NO_LAST=1
  rc=$(run_ralph "$d" verify-incomplete-once --engine codex --test-cmd "$d/test.sh" --max-cycles 1)
  CASE_CODEX_NO_LAST=""
  assert_eq 1 "$rc" "exit 1 (arquivo velho descartado, veredito do log)"
  assert_contains "$d/out.log" "TASK 1: INCOMPLETE" "reprovou pelo veredito deste run"
fi

# ---------------------------------------------------------------------------
# 45. Codex: memoria nativa desligada em toda sessao do ralph
#     Com features.memories ligado na config do usuario, fases e verificador
#     liam o historico das fases anteriores num MEMORY.md de 60 KB.
# ---------------------------------------------------------------------------
if case_enabled codex-memories; then
  header "45. codex: features.memories=false em toda sessao"
  d=$(new_case codex-memories)
  rc=$(CASE_SMOKE=1 run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  sessions=$(( $(cat "$d/state/impl_calls") + $(cat "$d/state/verify_calls" 2>/dev/null || echo 0) ))
  # O smoke roda com --sandbox read-only: o mock o conta em verify_calls.
  assert_eq "$sessions" "$(count_lines "$d/state/codex_memories")" "smoke, impl e gate 3 com a memoria desligada"
  assert_eq "features.memories=false" "$(sort -u "$d/state/codex_memories" 2>/dev/null)" "flag no formato do -c"

  d=$(new_case codex-memories-claude)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "claude: exit 0"
  assert_eq 0 "$(count_lines "$d/state/codex_memories")" "claude nao recebe flag do codex"
fi

# ---------------------------------------------------------------------------
# 46. .harness/ (telemetria dos hooks) fora do git e fora dos gates
#     Visivel, ela muda a cada tool call: toda sessao "escreve", o ciclo
#     travado nunca e detectado e a telemetria entra no commit da fase.
# ---------------------------------------------------------------------------
if case_enabled harness-exclude; then
  header "46. .harness/ excluido: nao conta como escrita nem entra no commit"
  d=$(new_case harness-exclude)
  rc=$(CASE_HARNESS=1 run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/repo/.git/info/exclude" "/.harness/" ".harness/ no info/exclude"
  assert_contains "$d/repo/.git/info/exclude" "/.phases/" ".phases/ no info/exclude"
  assert_not_contains <(git -C "$d/repo" log --name-only --format=) ".harness" "nenhum commit leva telemetria"

  # Fase ja em HEAD, sessao so gera telemetria: e "nao escreveu", sem commit.
  d=$(new_case harness-already-done)
  mkdir -p "$d/repo/src"
  echo "impl previo" > "$d/repo/src/impl-1.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat: trabalho previo"
  before=$(commits "$d")
  rc=$(CASE_HARNESS=1 run_ralph "$d" already-done --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "ja implementada: exit 0"
  assert_contains "$d/out.log" "a sessao nao escreveu nada" "telemetria nao conta como escrita (gate 1)"
  assert_contains "$d/out.log" "JA IMPLEMENTADA" "reconheceu a fase feita"
  assert_eq "$before" "$(commits "$d")" "nenhum commit so de telemetria"

  # Ja versionada: o exclude nao vale, aborta antes de gastar sessao.
  d=$(new_case harness-tracked)
  mkdir -p "$d/repo/.harness" && echo '{}' > "$d/repo/.harness/events.jsonl"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: telemetria versionada"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "versionada: exit 1"
  assert_contains "$d/out.log" "git rm -r --cached .harness" "diz como tirar do git"
  test -f "$d/state/impl_calls" && bad "nenhuma sessao iniciada" || ok "nenhuma sessao iniciada"
fi

# ---------------------------------------------------------------------------
# 47. Task (manual): fora do gate 3 por construcao. Mantem a posicao (o <n> do
#     veredito e do painel nao muda), veredito para ela e descartado, e ela sai
#     no relatorio final como pendencia de quem conduz o PR.
# ---------------------------------------------------------------------------
MANUAL_FIXTURE='# Test Project — Project Phases

<!-- inputs: project-description.md@sha256:000000000000 -->

## Phase 1: Foundation

- [ ] **Task:** cria o arquivo A
- [ ] (manual) rode o formatador do projeto
- [ ] **Task:** cria o arquivo B

## Phase 2: Close out

- [ ] **(manual)** confira a tela num aparelho real
'

if case_enabled manual-task; then
  header "47. task (manual) fica fora do gate 3 e vira pendencia no relatorio"
  d=$(new_case manual-task)
  printf '%s' "$MANUAL_FIXTURE" > "$d/repo/.spec/init/project-phases.md"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: fixture manual"
  rc=$(run_ralph "$d" verify-manual-incomplete --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "INCOMPLETE numa task (manual) nao reprova: exit 0"
  assert_contains "$d/repo/.phases/logs/phase-01.verify-1.log" "TASK 2: INCOMPLETE" "o verificador julgou a (manual) e o ralph descartou"
  vp="$d/repo/.phases/prompts/phase-01.verify-1.txt"
  assert_contains "$vp" "Julgue EXATAMENTE estes 2 numeros: 1, 3." "verificador recebe so as posicoes julgadas"
  assert_contains "$vp" "3. **Task:** cria o arquivo B" "posicao mantida depois da lacuna"
  assert_not_contains "$vp" "2. (manual)" "(manual) fora da lista numerada"
  assert_contains "$d/out.log" "(+1 manual, fora do gate)" "gate 3 conta a manual a parte"
  assert_contains "$d/out.log" "toda task da fase (1) e (manual)" "fase so de (manual): gate 3 pulado"
  assert_contains "$d/out.log" "Pendencias manuais (2)" "relatorio final lista as pendencias"
  assert_contains "$d/out.log" "Phase 1: rode o formatador do projeto" "pendencia com fase e texto, sem o prefixo"
  assert_contains "$d/out.log" "Phase 2: confira a tela num aparelho real" "pendencia da fase so de (manual)"
  state="$d/repo/.phases/state/run.tsv"
  assert_contains "$state" "$(printf 'TASK\t1\t2\tmanual')" "painel: (manual) continua manual apos o commit"
  assert_contains "$state" "$(printf 'TASK\t1\t3\tdone')" "painel: task julgada vira done"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" 'Item "(manual)" e procedimento' "impl: sabe o que fazer com (manual)"
fi

# ---------------------------------------------------------------------------
# 48. **Check-only phase**: gates 2 e 3 contra HEAD, sem sessao. Verde fecha a
#     fase sem sessao; vermelho abre o ciclo 1 ja como correcao, com a causa.
# ---------------------------------------------------------------------------
CHECK_FIXTURE='# Test Project — Project Phases

<!-- inputs: project-description.md@sha256:000000000000 -->

## Phase 1: Foundation

- [ ] **Task:** cria o arquivo A

## Phase 2: Prove nothing else moved

**Check-only phase**

- [ ] **Task:** nenhum arquivo fora de src/ mudou
- [ ] (manual) rode o formatador do projeto
'

if case_enabled check-only; then
  header "48. fase **Check-only**: verde sem sessao; vermelho abre correcao"
  d=$(new_case check-only)
  printf '%s' "$CHECK_FIXTURE" > "$d/repo/.spec/init/project-phases.md"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: fixture check-only"
  before=$(commits "$d")
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "fase check-only verde nao abre sessao"
  assert_eq 2 "$(cat "$d/state/verify_calls")" "gate 3 rodou nas duas fases"
  assert_contains "$d/out.log" "VERIFICADA sem sessao" "fase fechada pelos gates contra HEAD"
  assert_eq $((before + 1)) "$(commits "$d")" "so a fase 1 commita"
  assert_contains "$d/repo/.phases/.progress" "phase-02.md" "progresso registra a fase check-only"
  test -f "$d/repo/.phases/logs/phase-02.verify-0.log" && ok "verificacao previa loga como ciclo 0" || bad "verificacao previa loga como ciclo 0"
  assert_contains "$d/state/session_env" "2 0 verify" "verificacao previa exporta ciclo 0, sem herdar o da fase anterior"
  assert_contains "$d/out.log" "Pendencias manuais (1)" "(manual) da fase check-only segue no relatorio"

  d=$(new_case check-only-red)
  printf '%s' "$CHECK_FIXTURE" | sed '/^## Phase 1:/,/^## Phase 2:/{/^## Phase 2:/!d;}' \
    | sed 's/^## Phase 2:/## Phase 1:/' > "$d/repo/.spec/init/project-phases.md"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: fixture check-only red"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 depois da correcao"
  assert_contains "$d/out.log" "Fase so de verificacao reprovou contra HEAD" "reprovacao previa reportada"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "uma sessao, ja como correcao"
  fp="$d/repo/.phases/prompts/phase-01.cycle-1.txt"
  assert_contains "$fp" "Motivo da falha (gate 3" "ciclo 1 usa o prompt de correcao"
  assert_contains "$fp" "TASK 1: INCOMPLETE" "com o veredito da verificacao previa"
  assert_contains "$d/out.log" "COMPLETA" "fase corrigida e commitada"
fi

# ---------------------------------------------------------------------------
# 49. Sessao travada: o watchdog encerra no RALPH_SESSION_TIMEOUT, o gate 0
#     reprova com a causa e o ciclo de correcao segue. Num run real
#     a sessao esperou 2h por um prompt de confirmacao.
# ---------------------------------------------------------------------------
if case_enabled session-timeout; then
  header "49. sessao travada -> encerrada no timeout, ciclo de correcao"
  d=$(new_case session-timeout)
  started=$(date +%s)
  rc=$(CASE_SESSION_TIMEOUT=2 run_ralph "$d" hang-once --engine claude --test-cmd "$d/test.sh" --max-cycles 2)
  assert_eq 0 "$rc" "exit 0 depois do ciclo de correcao"
  [ $(($(date +%s) - started)) -lt 30 ] && ok "encerrou antes do sleep da sessao (37s)" || bad "encerrou antes do sleep da sessao (37s)"
  assert_contains "$d/out.log" "Gate 0 vermelho" "gate 0 reprovou a sessao encerrada"
  fp="$d/repo/.phases/prompts/phase-01.cycle-2.txt"
  assert_contains "$fp" "passou de RALPH_SESSION_TIMEOUT (2s)" "causa do ciclo diz que foi o timeout"
  assert_contains "$fp" "stdin fechado" "causa diz como nao travar de novo"
  assert_contains "$d/repo/.phases/logs/phase-01.cycle-1.log" "[ralph] sessao encerrada" "log da sessao marca o encerramento"
  pgrep -f 'sleep 37' > /dev/null && bad "arvore da sessao encerrada (sem sleep orfao)" || ok "arvore da sessao encerrada (sem sleep orfao)"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "com stdin fechado" "prompt manda rodar comandos sem stdin"
  assert_not_contains "$d/out.log" "Terminated" "sem aviso de job control do bash na tela"

  d=$(new_case session-timeout-bad)
  rc=$(CASE_SESSION_TIMEOUT=1h run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "valor invalido: exit 1"
  assert_contains "$d/out.log" "Valor invalido para RALPH_SESSION_TIMEOUT" "diz o que esta errado"
fi

# ---------------------------------------------------------------------------
# 50. Sinal durante a sessao: a engine roda em background (watchdog), e comando
#     assincrono nao recebe o sinal do terminal. O ralph encerra a arvore e
#     aborta, em vez de morrer e deixar a engine escrevendo na arvore.
# ---------------------------------------------------------------------------
if case_enabled session-signal; then
  header "50. SIGTERM durante a sessao -> engine encerrada, run abortado"
  d=$(new_case session-signal)
  ( CASE_SESSION_TIMEOUT=0 run_ralph "$d" hang-once --engine claude --test-cmd "$d/test.sh" > "$d/rc.txt" ) &
  bg=$!
  for _ in $(seq 1 50); do [ -s "$d/state/engine_ppid" ] && break; sleep 0.2; done
  kill -TERM "$(cat "$d/state/engine_ppid")"
  wait "$bg"
  assert_eq 143 "$(cat "$d/rc.txt")" "exit 143"
  assert_contains "$d/out.log" "Execucao interrompida (sinal 143)" "tratado como interrupcao, nao como falha da fase"
  pgrep -f 'sleep 37' > /dev/null && bad "engine encerrada junto" || ok "engine encerrada junto"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "nenhum ciclo de correcao aberto"
fi

# ---------------------------------------------------------------------------
# 51. RALPH-CONTEST: a sessao contesta a task e o verificador confere a
#     evidencia. Nada para o run — o ralph roda a noite sem contato humano. Num
#     run real o verificador, sem a contestacao, cobrou um
#     token de CSS que nao existia e o ciclo de correcao obedeceu.
# ---------------------------------------------------------------------------
if case_enabled contest; then
  header "51. contestacao vai para o verificador, que confere a evidencia"
  for engine in claude codex; do
    d=$(new_case "contest-$engine")
    rc=$(run_ralph "$d" contest-verified --engine "$engine" --test-cmd "$d/test.sh" --max-cycles 3)
    assert_eq 0 "$rc" "$engine: exit 0, sem parar o run"
    assert_eq 2 "$(cat "$d/state/impl_calls")" "$engine: uma sessao por fase, sem ciclo de correcao"
    vp="$d/repo/.phases/prompts/phase-01.verify-1.txt"
    assert_contains "$vp" "## Contestacoes da sessao de implementacao" "$engine: verificador recebe a contestacao"
    assert_contains "$vp" "RALPH-CONTEST: TASK 1 — o token color-accent nao existe (styles/theme.css:26)" "$engine: com a evidencia"
    assert_contains "$d/out.log" "Contestacoes aceitas pelo verificador (1)" "$engine: aceita vai para o relatorio"
    assert_contains "$d/out.log" "Phase 1: TASK 1 — o token color-accent nao existe" "$engine: com a fase e o texto"
    assert_eq 3 "$(commits "$d")" "$engine: as 2 fases commitadas"
  done
  assert_contains "$d/state/impl_last_path" ".cycle-1.last.txt" "codex: sessao de implementacao grava a mensagem final com -o"
  assert_not_contains "$d/repo/.phases/prompts/phase-02.verify-1.txt" "Contestacoes da sessao" "contestacao nao vaza para a fase seguinte"

  cp="$d/repo/.phases/prompts/phase-01.cycle-1.txt"
  assert_contains "$cp" "RALPH-CONTEST: TASK <n>" "prompt de implementacao ensina a contestar"
  assert_contains "$cp" "2. Task: cria o arquivo B" "prompt numera as tasks como o verificador"
  assert_contains "$cp" "Suite vermelha nunca e aceita" "prompt: contestar nao libera suite vermelha"
  assert_not_contains "$cp" "para a fase" "prompt nao promete parada"

  # Verificador recusa a evidencia: ciclo de correcao normal, com a recusa e a
  # contestacao anterior no prompt.
  d=$(new_case contest-rejected)
  rc=$(run_ralph "$d" contest-rejected --engine claude --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 0 "$rc" "recusada: exit 0 depois da correcao"
  assert_eq 3 "$(cat "$d/state/impl_calls")" "recusada: ciclo de correcao aberto"
  fp="$d/repo/.phases/prompts/phase-01.cycle-2.txt"
  assert_contains "$fp" "contestacao recusada: color-accent esta definido" "correcao recebe a recusa"
  assert_contains "$fp" "## Contestacoes de sessoes anteriores desta fase" "correcao sabe o que foi contestado"
  assert_contains "$fp" "conteste em vez de obedecer" "correcao lembra que o verificador le so a fase"

  # Gate 2 vermelho com contestacao: ciclo normal, nunca parada.
  d=$(new_case contest-test-red)
  rc=$(run_ralph "$d" contest-test-red --engine claude --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 0 "$rc" "gate 2 + contestacao: exit 0 depois da correcao"
  assert_eq 3 "$(cat "$d/state/impl_calls")" "gate 2 + contestacao: ciclo de correcao"

  # Correcao que nao escreve nada mas traz evidencia nova: recurso com a
  # contestacao atualizada, sem reabrir antes o verificador barato.
  d=$(new_case contest-late)
  rc=$(run_ralph "$d" contest-late --engine claude --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 0 "$rc" "contestacao tardia: exit 0"
  assert_eq 3 "$(cat "$d/state/verify_calls")" "contestacao nova usa recurso e preserva verificacao da fase seguinte"
  assert_contains "$d/out.log" "contestacoes novas/evidencia atualizada" "contestacao nova aciona recurso direto"
  assert_contains "$d/repo/.phases/prompts/phase-01.verify-2.txt" "RALPH-CONTEST: TASK 1" "recurso recebe contestacao atualizada"
  assert_not_contains "$d/out.log" "parando em vez de repetir" "nao tratou como ciclo travado"
fi

# ---------------------------------------------------------------------------
# 52. Fase que falha mostra a ultima mensagem da sessao: num run real
#     ela dizia por que travou, e so o log guardava.
# ---------------------------------------------------------------------------
if case_enabled last-message; then
  header "52. fase que falha mostra a ultima mensagem da sessao"
  for engine in claude codex; do
    d=$(new_case "last-message-$engine")
    rc=$(run_ralph "$d" empty-diff --engine "$engine" --test-cmd "$d/test.sh" --max-cycles 2)
    assert_eq 1 "$rc" "$engine: exit 1"
    assert_contains "$d/out.log" "Ultima mensagem da sessao (fim):" "$engine: bloco da mensagem final"
    assert_contains "$d/out.log" "ReportMailerTest so passa tocando o comando" "$engine: com o texto da sessao"
  done
fi

# ---------------------------------------------------------------------------
# 53. Fase ja commitada no branch (feat(phase-N): <titulo>) -> gates contra HEAD
#     sem sessao. Num run real o trabalho foi commitado a mao
#     depois de travar, e a retomada abriu uma sessao inteira que nao escreveu
#     nada.
# ---------------------------------------------------------------------------
if case_enabled committed-phase; then
  header "53. fase commitada a mao -> revalidada contra HEAD, sem sessao"
  d=$(new_case committed-phase)
  mkdir -p "$d/repo/src" && echo "feito a mao" > "$d/repo/src/impl-manual.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat(phase-1): Foundation"
  before=$(commits "$d")
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/out.log" "Fase ja commitada neste branch (feat(phase-1))" "reconheceu o commit da fase"
  assert_contains "$d/out.log" "Phase 1: Foundation — VERIFICADA sem sessao" "fechada pelos gates contra HEAD"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "so a fase 2 abriu sessao"
  assert_eq $((before + 1)) "$(commits "$d")" "so a fase 2 commita"

  # Commit com a mensagem da fase, mas sem o codigo: a mensagem escolhe o
  # caminho, quem aprova sao os gates.
  d=$(new_case committed-phase-red)
  echo "anotacao" > "$d/repo/notes.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat(phase-1): Foundation"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "commit sem o codigo: exit 0 depois da correcao"
  assert_contains "$d/out.log" "Fase ja commitada neste branch reprovou contra HEAD" "reprovacao contra HEAD reportada"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "Motivo da falha (gate 3" "ciclo 1 ja como correcao"

  # wip(phase-N) e trabalho incompleto: segue o fluxo normal.
  d=$(new_case committed-phase-wip)
  mkdir -p "$d/repo/src" && echo "parcial" > "$d/repo/src/impl-wip.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "wip(phase-1): incomplete — see .phases/logs/"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "wip: exit 0"
  assert_not_contains "$d/out.log" "Fase ja commitada" "wip nao conta como fase commitada"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "wip: as duas fases abrem sessao"
fi

# ---------------------------------------------------------------------------
# 54. Logs de uma execucao anterior da fase vao para logs/archive/<run>/ antes
#     dela reabrir. Os nomes se repetem entre runs e features: o ciclo 3 de uma
#     feature antiga aparecia ao lado do ciclo 1 de hoje.
# ---------------------------------------------------------------------------
if case_enabled log-archive; then
  header "54. logs antigos da fase arquivados quando ela reabre"
  d=$(new_case log-archive)
  mkdir -p "$d/repo/.phases/logs"
  echo "run velho" > "$d/repo/.phases/logs/phase-01.cycle-3.log"
  echo "outra fase" > "$d/repo/.phases/logs/phase-09.cycle-1.log"
  for i in $(seq 1 11); do mkdir -p "$d/repo/.phases/logs/archive/20000101-0000$(printf '%02d' "$i")"; done
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  test -f "$d/repo/.phases/logs/phase-01.cycle-3.log" && bad "log velho saiu de logs/" || ok "log velho saiu de logs/"
  assert_eq 1 "$(ls "$d/repo/.phases/logs/archive"/*/phase-01.cycle-3.log 2>/dev/null | wc -l | tr -d ' ')" "log velho arquivado"
  test -f "$d/repo/.phases/logs/phase-01.cycle-1.log" && ok "log deste run no lugar de sempre" || bad "log deste run no lugar de sempre"
  # phase-09 nao existe neste plano de 2 fases: sobra de uma feature anterior.
  test -f "$d/repo/.phases/logs/phase-09.cycle-1.log" && bad "log de fase fora do plano saiu de logs/" || ok "log de fase fora do plano saiu de logs/"
  assert_eq 1 "$(ls "$d/repo/.phases/logs/archive"/*/phase-09.cycle-1.log 2>/dev/null | wc -l | tr -d ' ')" "log de fase fora do plano arquivado"
  assert_contains "$d/out.log" "Logs de fases fora deste plano (1 arquivo(s))" "avisa dos logs fora do plano"
  assert_eq 10 "$(ls -1d "$d/repo/.phases/logs/archive"/*/ | wc -l | tr -d ' ')" "archive guarda os 10 mais recentes"
  test -d "$d/repo/.phases/logs/archive/20000101-000001" && bad "o mais antigo saiu" || ok "o mais antigo saiu"
  assert_contains "$d/out.log" "Logs anteriores de phase-01 arquivados" "avisa onde foram parar"

  # Fase do plano que nao reabre (--from 2) fica onde esta.
  d=$(new_case log-archive-from)
  mkdir -p "$d/repo/.phases/logs"
  echo "fase pulada" > "$d/repo/.phases/logs/phase-01.cycle-1.log"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh" --from 2)
  assert_eq 0 "$rc" "--from 2: exit 0"
  test -f "$d/repo/.phases/logs/phase-01.cycle-1.log" && ok "fase do plano que nao reabriu fica onde esta" || bad "fase do plano que nao reabriu fica onde esta"
  assert_not_contains "$d/out.log" "Logs de fases fora deste plano" "fase do plano nao conta como fora dele"
fi

# ---------------------------------------------------------------------------
# 55. Contestacao com o gate 2 vermelho vai para um juiz. O gate 3 so roda com a
#     suite verde: em duas fases de um run real a contestacao estava certa,
#     o ciclo de correcao respeitou a trava, nao escreveu nada e o run parou.
# ---------------------------------------------------------------------------
if case_enabled contest-judge; then
  header "55. contestacao com a suite vermelha vai para o juiz"
  for engine in claude codex; do
    d=$(new_case "contest-judge-$engine")
    rc=$(run_ralph "$d" contest-protected --engine "$engine" --test-cmd "$d/test.sh" --max-cycles 3)
    assert_eq 0 "$rc" "$engine: exit 0, sem parar o run"
    assert_eq 1 "$(cat "$d/state/judge_calls")" "$engine: um juiz"
    assert_eq 1 "$(cat "$d/state/judge_readonly")" "$engine: juiz read-only"
    assert_eq 3 "$(cat "$d/state/impl_calls")" "$engine: 2 ciclos na fase 1 + fase 2"
    jp="$d/repo/.phases/prompts/phase-01.judge-1.txt"
    assert_contains "$jp" "RALPH-CONTEST: TASK 1 — src/protected.txt:3" "$engine: juiz recebe a contestacao"
    assert_contains "$jp" "ProtectedTypeTest" "$engine: e o fim da saida da suite"
    assert_contains "$jp" "Lockfile so quando a contestacao ou a saida da suite o citar" "$engine: juiz busca no lockfile citado"
    fp="$d/repo/.phases/prompts/phase-01.cycle-2.txt"
    assert_contains "$fp" "## Travas liberadas pelo juiz" "$engine: correcao recebe a trava liberada"
    assert_contains "$fp" "TASK 1: liberado pelo juiz — src/protected.txt: aceitar o tipo" "$engine: com a mudanca autorizada"
    assert_contains "$d/repo/.phases/prompts/phase-01.verify-2.txt" "## Travas liberadas pelo juiz" "$engine: gate 3 sabe da trava liberada"
    assert_not_contains "$d/repo/.phases/prompts/phase-02.cycle-1.txt" "Travas liberadas" "trava nao vaza para a fase seguinte"
    assert_contains "$d/out.log" "Travas liberadas pelo juiz (1)" "$engine: relatorio lista a trava"
    assert_contains "$d/out.log" "Phase 1: TASK 1: liberado pelo juiz" "$engine: com a fase"
    assert_eq 3 "$(commits "$d")" "$engine: as 2 fases commitadas"
  done
  test -s "$d/state/judge_model" && ok "juiz recebe modelo explicito" || bad "juiz recebe modelo explicito"
  assert_eq "$(cat "$d/state/verify_model")" "$(cat "$d/state/judge_model")" "juiz usa o modelo do verificador"

  # O juiz recebe apenas o plano ativo e recortes selecionados pelo Read first,
  # pelos IDs da fase e pela contestacao, mesmo quando ha varias features.
  d=$(new_case contest-judge-context)
  mkdir -p "$d/repo/docs/features/target" "$d/repo/docs/features/unrelated"
  cat > "$d/repo/docs/features/target/project-phases.md" <<'PLAN'
# Target feature — Project Phases

## Phase 1: Preserve the protected contract

**Read first:** `feature-description.md` next to this file, section "Digest Rules"; `user-stories.md`, story US-2.1.

**Do not touch in this phase:** `src/protected.txt`.

**Tasks:**
- [ ] `src/protected.txt` accepts the framework-provided value.

## Phase 2: Finish the target feature

- [ ] Target follow-up state exists.
PLAN
  cat > "$d/repo/docs/features/target/feature-description.md" <<'DOC'
# Target description

## Digest Rules

TARGET_SECTION_CONTEXT: the target digest must preserve this contract.

## Business Rules

1. **BR-13 — Target value type:** TARGET_BR_CONTEXT requires InboundValue for the active feature.
2. **BR-14 — Unrelated rule:** OTHER_BR_CONTEXT belongs to another behavior.
DOC
  cat > "$d/repo/docs/features/target/user-stories.md" <<'DOC'
# Target stories

**US-2.1** — TARGET_US_CONTEXT remains true for the target digest.

**US-2.2** — OTHER_US_CONTEXT describes a different target story.
DOC
  cat > "$d/repo/docs/features/target/design-notes.md" <<'DOC'
# Uncited target notes

UNCITED_DOC_CONTEXT must not be attached wholesale to the judge prompt.
DOC
  cat > "$d/repo/docs/features/unrelated/project-phases.md" <<'PLAN'
# Unrelated feature — Project Phases

OTHER_FEATURE_PLAN_CONTEXT requires InboundValue under BR-13 for another feature.
PLAN
  cat > "$d/repo/docs/features/unrelated/feature-description.md" <<'DOC'
# Unrelated feature

1. **BR-13 — Other contract:** OTHER_FEATURE_DOC_CONTEXT forbids InboundValue for another feature.

**US-2.1** — This other feature also uses InboundValue.
DOC
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: multi-feature judge context fixture"
  plan="$d/repo/docs/features/target/project-phases.md"
  active_plan="$(cd "$(dirname "$plan")" && pwd -P)/$(basename "$plan")"
  rc=$(run_ralph "$d" contest-judge-context --engine claude --test-cmd "$d/test.sh" \
    --max-cycles 3 docs/features/target/project-phases.md)
  assert_eq 0 "$rc" "contexto do juiz: fase corrigida conclui"
  jp="$d/repo/.phases/prompts/phase-01.judge-1.txt"
  assert_contains "$jp" "Plano de fases ativo: \`$active_plan\`" "juiz recebe caminho exato do plano ativo"
  assert_contains "$jp" "Documentos da feature ativa: \`$(dirname "$active_plan")\`" "juiz recebe o diretorio documental permitido"
  assert_contains "$jp" "TARGET_SECTION_CONTEXT" "juiz recebe secao citada pela fase"
  assert_contains "$jp" "TARGET_US_CONTEXT" "juiz recebe story citada pela fase"
  assert_contains "$jp" "TARGET_BR_CONTEXT" "juiz recebe regra citada pela contestacao"
  assert_not_contains "$jp" "OTHER_BR_CONTEXT" "regra nao citada fica fora do recorte"
  assert_not_contains "$jp" "OTHER_US_CONTEXT" "story nao citada fica fora do recorte"
  assert_not_contains "$jp" "UNCITED_DOC_CONTEXT" "documento irmao nao citado nao e anexado"
  assert_not_contains "$jp" "OTHER_FEATURE_PLAN_CONTEXT" "plano de outra feature nao e anexado"
  assert_not_contains "$jp" "OTHER_FEATURE_DOC_CONTEXT" "documentos de outra feature nao sao anexados"
  assert_contains "$jp" "Nao use Glob para listar planos de fases" "juiz recebe limite contra busca global"
  assert_contains "$jp" "Nao execute buscas recursivas na raiz do repositorio" "juiz nao pode buscar simbolos na raiz"
  assert_contains "$jp" "restrinja Read/Glob/Grep e comandos equivalentes ao diretorio da feature ativa" "escopo documental vale para ambas as engines"
  assert_contains "$jp" "mesmo que contenham os mesmos simbolos ou IDs BR/US" "colisoes de simbolos nao autorizam consultar outra feature"
  assert_contains "$jp" "Siga imports e dependencias do projeto quando precisar confirmar a evidencia" "juiz pode consultar dependencia relevante"
  assert_eq 1 "$(cat "$d/state/judge_readonly")" "recorte preserva o juiz somente leitura"
  assert_eq 4 "$(commits "$d")" "fixture com contexto termina com as duas fases commitadas"

  # Juiz recusa: a correcao recebe a recusa; a mesma contestacao nao volta ao
  # juiz, e a correcao que nao escreve nada continua sendo fase travada.
  d=$(new_case contest-judge-rejected)
  rc=$(run_ralph "$d" contest-protected-rejected --engine claude --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 1 "$rc" "recusada: fase travada encerra o run"
  assert_eq 1 "$(cat "$d/state/judge_calls")" "recusada: mesma contestacao nao volta ao juiz"
  fp="$d/repo/.phases/prompts/phase-01.cycle-2.txt"
  assert_contains "$fp" "## Contestacoes recusadas pelo juiz" "recusada: correcao recebe a recusa"
  assert_contains "$fp" "TASK 1: contestacao recusada pelo juiz — a suite fica verde" "recusada: com o motivo"
  assert_not_contains "$fp" "## Travas liberadas pelo juiz" "recusada: nada liberado"
  assert_contains "$d/out.log" "Julgamento das contestacoes (juiz, suite vermelha):" "recusada: julgamento no relatorio de falha"
  assert_contains "$d/out.log" "parando em vez de repetir" "recusada: correcao sem escrita e travada"

  # Contestacao na correcao que nao escreveu nada: a trava liberada muda o
  # prompt seguinte, entao nao e fase travada.
  d=$(new_case contest-judge-late)
  rc=$(run_ralph "$d" contest-protected-late --engine claude --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 0 "$rc" "tardia: liberada, exit 0"
  assert_eq 4 "$(cat "$d/state/impl_calls")" "tardia: 3 ciclos na fase 1 + fase 2"
  assert_not_contains "$d/out.log" "parando em vez de repetir" "tardia: nao tratou como ciclo travado"

  # Ultimo ciclo: nao ha correcao que use o veredito.
  d=$(new_case contest-judge-last)
  rc=$(run_ralph "$d" contest-protected --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 1 "$rc" "ultimo ciclo: fase falha"
  test -f "$d/state/judge_calls" && bad "ultimo ciclo nao chama o juiz" || ok "ultimo ciclo nao chama o juiz"

  # --no-verify desliga o juiz junto com o gate 3.
  d=$(new_case contest-judge-off)
  rc=$(run_ralph "$d" contest-protected --engine claude --test-cmd "$d/test.sh" --max-cycles 3 --no-verify)
  test -f "$d/state/judge_calls" && bad "--no-verify nao chama o juiz" || ok "--no-verify nao chama o juiz"

  # Suite vermelha sem contestacao: ciclo de correcao normal, sem juiz.
  d=$(new_case contest-judge-none)
  rc=$(run_ralph "$d" test-red-once --engine claude --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 0 "$rc" "sem contestacao: exit 0"
  test -f "$d/state/judge_calls" && bad "sem contestacao nao chama o juiz" || ok "sem contestacao nao chama o juiz"
fi

# ---------------------------------------------------------------------------
# 56. Verificador cai com "model at capacity" -> a MESMA sessao de novo, sem
#     ciclo de correcao. Num run real a falta de
#     veredito virou INCOMPLETE, a correcao nao tinha o que corrigir, o memo
#     guardou a reprovacao e a fase travou com o codigo certo.
# ---------------------------------------------------------------------------
if case_enabled transient-verify; then
  header "56. erro passageiro no verificador -> mesma sessao de novo, sem correcao"
  d=$(new_case transient-verify)
  rc=$(run_ralph "$d" capacity-verify-once --engine codex --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0 (erro passageiro nao consome ciclo)"
  assert_eq 3 "$(commits "$d")" "as duas fases commitadas"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "nenhuma sessao de correcao"
  assert_eq 3 "$(cat "$d/state/verify_calls")" "verificador re-executado uma vez"
  assert_contains "$d/out.log" "Erro passageiro do provedor (verify): ERROR: Selected model is at capacity" "erro do provedor reportado"
  assert_contains "$d/out.log" "nao consome ciclo de correcao" "re-execucao fora dos ciclos"
  assert_not_contains "$d/out.log" "Gate 3 vermelho" "sem reprovacao do gate 3"
  test -f "$d/repo/.phases/logs/phase-01.verify-1.transient-1.log" \
    && ok "log da tentativa que caiu preservado" || bad "log da tentativa que caiu preservado"

  # claude: "API Error: 529 ... overloaded" no modo texto do verificador.
  d=$(new_case transient-verify-claude)
  rc=$(run_ralph "$d" capacity-verify-once --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "claude: exit 0"
  assert_contains "$d/out.log" "Erro passageiro do provedor (verify): API Error: 529" "claude: overloaded detectado"
fi

# ---------------------------------------------------------------------------
# 57. Modelo barato sem capacidade de novo -> o verificador passa para o modelo
#     de implementacao, que acabou de responder. A fase seguinte volta ao barato.
# ---------------------------------------------------------------------------
if case_enabled transient-verify-fallback; then
  header "57. verificador sem capacidade 2x -> modelo de implementacao"
  d=$(new_case transient-verify-fallback)
  rc=$(CASE_VERIFY_MODEL=cheap-model run_ralph "$d" capacity-verify-twice --engine codex --model impl-model --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0"
  assert_eq "cheap-model
cheap-model
impl-model
cheap-model" "$(cat "$d/state/verify_models")" "2a re-execucao com o modelo de implementacao; fase 2 volta ao barato"
  assert_contains "$d/out.log" "Sessao verify passa para o modelo de implementacao (impl-model)" "troca de modelo reportada"
fi

# ---------------------------------------------------------------------------
# 58. Provedor fora do ar alem das re-execucoes -> fase encerrada como falha de
#     infra, sem sessao de correcao e sem culpar as tasks.
# ---------------------------------------------------------------------------
if case_enabled transient-exhausted; then
  header "58. provedor fora do ar -> falha de infra, sem correcao"
  d=$(new_case transient-exhausted)
  rc=$(CASE_TRANSIENT_RETRIES=2 run_ralph "$d" capacity-verify-always --engine codex --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 1 "$rc" "exit 1"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "nenhuma sessao de correcao"
  assert_eq 3 "$(cat "$d/state/verify_calls")" "1 sessao + 2 re-execucoes, sem nova tentativa por falta de veredito"
  assert_contains "$d/out.log" "Erro do provedor persistiu apos 2 re-execucoes (verify)" "desistencia reportada"
  assert_contains "$d/out.log" "Ultima causa (gate 3 — verificador sem veredito)" "causa: verificador sem veredito"
  assert_contains "$d/out.log" "falha de infra (provedor, rede, cota), nao das tasks" "relatorio aponta a infra"
  assert_not_contains "$d/out.log" "Revise as tasks" "nao culpa as tasks"
  assert_not_contains "$d/out.log" "Ciclo de correcao" "sem ciclo de correcao"
  assert_contains "$d/out.log" "commite como 'feat(phase-1): Foundation'" "orienta a retomada com o codigo na arvore"
fi

# ---------------------------------------------------------------------------
# 59. Verificador terminou limpo sem o formato pedido -> nova sessao com o
#     modelo de implementacao; sem veredito de novo -> falha sem correcao.
# ---------------------------------------------------------------------------
if case_enabled no-verdict; then
  header "59. verificador sem veredito -> nova sessao; persistente -> falha sem correcao"
  d=$(new_case no-verdict)
  rc=$(CASE_VERIFY_MODEL=cheap-model run_ralph "$d" no-verdict-once --engine codex --model impl-model --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0"
  assert_eq "cheap-model
impl-model" "$(head -n 2 "$d/state/verify_models")" "nova sessao com o modelo de implementacao"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "nenhuma sessao de correcao"
  assert_contains "$d/out.log" "o verificador terminou sem veredito; nova sessao verificadora" "nova tentativa reportada"
  test -f "$d/repo/.phases/logs/phase-01.verify-1.no-verdict.log" \
    && ok "log sem veredito preservado" || bad "log sem veredito preservado"

  d=$(new_case no-verdict-always)
  rc=$(run_ralph "$d" no-verdict-always --engine claude --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 1 "$rc" "persistente: exit 1"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "persistente: nenhuma sessao de correcao"
  assert_eq 2 "$(cat "$d/state/verify_calls")" "persistente: duas sessoes verificadoras"
  assert_contains "$d/out.log" "o codigo nao foi julgado" "persistente: causa certa"
  assert_not_contains "$d/out.log" "Revise as tasks" "persistente: nao culpa as tasks"

  # Fase commitada revalidada contra HEAD: sem veredito, nenhuma sessao abre.
  d=$(new_case no-verdict-precheck)
  mkdir -p "$d/repo/src" && echo "feito a mao" > "$d/repo/src/impl-manual.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat(phase-1): Foundation"
  rc=$(run_ralph "$d" no-verdict-always --engine claude --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "precheck: exit 1"
  test -f "$d/state/impl_calls" && bad "precheck: nenhuma sessao de implementacao" || ok "precheck: nenhuma sessao de implementacao"
  assert_contains "$d/out.log" "Phase 1: Foundation — FALHOU sem sessao" "precheck: falha sem sessao"
fi

# ---------------------------------------------------------------------------
# 60. Implementacao cai com "overloaded" -> mesma sessao de novo, sem ciclo.
# ---------------------------------------------------------------------------
if case_enabled transient-impl; then
  header "60. erro passageiro na implementacao -> mesma sessao de novo"
  d=$(new_case transient-impl)
  rc=$(run_ralph "$d" overloaded-impl-once --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0 (nao consome ciclo)"
  assert_eq 3 "$(commits "$d")" "as duas fases commitadas"
  assert_eq 3 "$(cat "$d/state/impl_calls")" "fase 1 re-executada uma vez"
  assert_contains "$d/out.log" "Erro passageiro do provedor (impl)" "erro do provedor reportado"
  test -f "$d/repo/.phases/logs/phase-01.cycle-1.transient-1.log" \
    && ok "log da tentativa que caiu preservado" || bad "log da tentativa que caiu preservado"
fi

# ---------------------------------------------------------------------------
# 60b. Provedor recusa a sessao pela politica de conteudo -> falha ja, sem ciclo.
#      Num run real o classificador do provedor recusou a mesma fase nos tres
#      ciclos: o mesmo prompt e recusado de novo.
# ---------------------------------------------------------------------------
if case_enabled provider-refusal; then
  header "60b. recusa do provedor na implementacao -> sem ciclo de correcao"
  d=$(new_case provider-refusal)
  rc=$(run_ralph "$d" refusal --engine codex --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "exit 1"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "uma sessao so (nenhum ciclo de correcao)"
  assert_contains "$d/out.log" "o provedor (codex) recusou a sessao" "recusa reportada"
  assert_contains "$d/out.log" "--engine claude --from 1 --to 1" "manda rodar a fase com a outra engine"
  assert_eq 1 "$(commits "$d")" "nada commitado"
fi

# ---------------------------------------------------------------------------
# 60c. Sessao que terminou limpa sem chamar nenhuma ferramenta -> a fase para
#      na hora e a causa manda trocar o modelo. Num run real um modelo fez isso
#      em 11 de 17 sessoes; cada uma abria ciclo de correcao e gate 3 a toa.
# ---------------------------------------------------------------------------
if case_enabled no-action; then
  header "60c. sessao sem nenhuma ferramenta -> para na primeira"
  for engine in codex claude; do
    other=claude; [ "$engine" = "claude" ] && other=codex
    d=$(new_case no-action-$engine)
    echo '{"models":[{"slug":"impl-model","visibility":"list"},{"slug":"outro-model","visibility":"list"},{"slug":"oculto","visibility":"hide"}]}' \
      > "$d/codex-home/models_cache.json"
    rc=$(run_ralph "$d" no-action --engine $engine --model impl-model --test-cmd "$d/test.sh")
    assert_eq 1 "$rc" "$engine: exit 1"
    assert_eq 1 "$(cat "$d/state/impl_calls")" "$engine: uma sessao so (nenhum ciclo de correcao)"
    assert_eq 0 "$(count_lines "$d/state/verify_models")" "$engine: gate 3 nao roda"
    test -f "$d/state/test_calls" && bad "$engine: gate 2 nao roda" || ok "$engine: gate 2 nao roda"
    assert_contains "$d/out.log" "gate 1 — sessao sem nenhuma acao" "$engine: causa reportada"
    assert_contains "$d/out.log" "O problema e o modelo, nao o plano" "$engine: nao culpa o plano"
    assert_contains "$d/out.log" "--model <id> --from 1 --to 1" "$engine: manda trocar o modelo"
    assert_contains "$d/out.log" "--engine $other --from 1 --to 1" "$engine: ou a engine"
    assert_contains "$d/out.log" "Posso ajudar com a revisao defensiva" "$engine: mostra o que a sessao respondeu"
    assert_eq 1 "$(commits "$d")" "$engine: nada commitado"

    # Na correcao tambem: o ciclo 1 trabalhou, o 2 so respondeu.
    d=$(new_case no-action-late-$engine)
    rc=$(run_ralph "$d" no-action-late --engine $engine --test-cmd "$d/test.sh")
    assert_eq 1 "$rc" "$engine: correcao sem acao: exit 1"
    assert_eq 2 "$(cat "$d/state/impl_calls")" "$engine: correcao sem acao: para no ciclo 2"
    assert_contains "$d/out.log" "gate 1 — sessao sem nenhuma acao" "$engine: correcao sem acao: causa"

    # Quem leu algo, ou contestou, trabalhou: os gates seguintes decidem.
    for sc in no-action-read no-action-contest; do
      d=$(new_case $sc-$engine)
      rc=$(run_ralph "$d" $sc --engine $engine --test-cmd "$d/test.sh" --max-cycles 1)
      assert_not_contains "$d/out.log" "sessao sem nenhuma acao" "$engine: $sc nao e sessao sem acao"
      assert_eq 1 "$(cat "$d/state/test_calls" 2> /dev/null)" "$engine: $sc segue para o gate 2"
    done
  done
  d=$(new_case no-action-models)
  echo '{"models":[{"slug":"impl-model","visibility":"list"},{"slug":"outro-model","visibility":"list"},{"slug":"oculto","visibility":"hide"}]}' \
    > "$d/codex-home/models_cache.json"
  rc=$(run_ralph "$d" no-action --engine codex --model impl-model --test-cmd "$d/test.sh")
  assert_contains "$d/out.log" "(esta conta tem: outro-model)" "codex: lista os outros modelos, sem o atual nem os ocultos"
fi

# ---------------------------------------------------------------------------
# 61. "ERROR: ... 503" numa sessao que terminou limpa -> nao re-executa.
# ---------------------------------------------------------------------------
if case_enabled false-transient; then
  header "61. linha de erro numa sessao que terminou limpa nao re-executa"
  d=$(new_case false-transient)
  rc=$(run_ralph "$d" false-transient --engine codex --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "uma sessao por fase"
  assert_not_contains "$d/out.log" "Erro passageiro" "nao confundiu saida de teste com erro do provedor"
fi

# ---------------------------------------------------------------------------
# 62. Verificador barato reprova o que nao leu, a correcao confere e nao muda
#     nada, repetindo a mesma contestacao -> recurso com modelo/effort de impl.
#     Num run real o memo guardava a reprovacao e a fase
#     travava com o codigo certo.
# ---------------------------------------------------------------------------
if case_enabled verify-appeal; then
  header "62. correcao sem mudanca no codigo reprovado -> recurso aprova"
  d=$(new_case verify-appeal)
  rc=$(CASE_VERIFY_MODEL=cheap-model CASE_VERIFY_EFFORT=low run_ralph "$d" verify-misread --engine codex --model impl-model --effort high --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 0 "$rc" "exit 0"
  assert_eq 3 "$(commits "$d")" "as duas fases commitadas"
  assert_eq 3 "$(cat "$d/state/impl_calls")" "fase 1: implementacao + 1 correcao; fase 2: 1"
  assert_eq "cheap-model
impl-model
cheap-model" "$(cat "$d/state/verify_models")" "recurso com o modelo de implementacao; fase 2 volta ao barato"
  assert_eq "low
high
low" "$(cat "$d/state/verify_efforts")" "recurso com o effort de implementacao"
  assert_contains "$d/out.log" "a correcao nao mudou o codigo reprovado; recurso" "recurso anunciado"
  assert_contains "$d/out.log" "contestacoes identicas" "codigo e contestacao iguais preservam o recurso"
  assert_contains "$d/out.log" "Gate 3 — recurso aprovou" "recurso aprovou"
  assert_not_contains "$d/out.log" "parando em vez de repetir" "nao tratou como fase travada"
  test -f "$d/repo/.phases/logs/phase-01.verify-2.log" \
    && ok "log do recurso no ciclo da correcao" || bad "log do recurso no ciclo da correcao"
  vp="$d/repo/.phases/prompts/phase-01.verify-1.txt"
  assert_contains "$vp" "Leia cada arquivo ate o fim" "verificador le o arquivo inteiro"
  assert_contains "$vp" "Trecho que voce nao leu nao e falta" "trecho nao lido nao e INCOMPLETE"
  assert_contains "$vp" "RALPH-CONTEST: TASK 1 — o arquivo lido contem o metodo" "contestacao inicial e registrada"
  assert_contains "$d/repo/.phases/prompts/phase-01.verify-2.txt" "RALPH-CONTEST: TASK 1 — o arquivo lido contem o metodo" "recurso recebe a mesma contestacao"
fi

# ---------------------------------------------------------------------------
# 63. Recurso tambem reprova -> trava de verdade, com o recurso na causa. Um
#     recurso por fase: a correcao seguinte que nao muda nada nao abre outro.
# ---------------------------------------------------------------------------
if case_enabled verify-appeal-upheld; then
  header "63. recurso tambem reprova -> fase travada, um recurso por fase"
  d=$(new_case verify-appeal-upheld)
  echo "fora da fase" > "$d/repo/notes.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat(phase-1): Foundation"
  rc=$(run_ralph "$d" empty-diff --engine claude --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 1 "$rc" "exit 1"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "duas correcoes sem escrita"
  assert_eq 2 "$(cat "$d/state/verify_calls")" "verify-0 + um recurso, nenhum outro"
  assert_eq 1 "$(grep -c 'a correcao nao mudou o codigo reprovado' "$d/out.log")" "um recurso por fase"
  assert_contains "$d/out.log" "Gate 3 — recurso tambem reprovou" "recurso reprovou"
  assert_contains "$d/out.log" "O recurso com o modelo de implementacao julgou o mesmo codigo e tambem reprovou" "causa cita o recurso"
  assert_contains "$d/out.log" "parando em vez de repetir" "fase travada"
fi

# ---------------------------------------------------------------------------
# 64. Codigo igual + contestacao nova: recurso direto com evidencia atualizada.
# ---------------------------------------------------------------------------
if case_enabled verify-appeal-new-evidence; then
  header "64. codigo igual + contestacao nova -> recurso sem re-julgamento barato"
  d=$(new_case verify-appeal-new-evidence)
  rc=$(CASE_VERIFY_MODEL=cheap-model run_ralph "$d" verify-appeal-new-evidence --engine codex \
    --model impl-model --effort high --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 0 "$rc" "exit 0"
  assert_eq "cheap-model
impl-model
cheap-model" "$(cat "$d/state/verify_models")" "contestacao nova vai direto ao modelo de implementacao"
  assert_eq 3 "$(cat "$d/state/impl_calls")" "uma correcao sem escrita e implementacao da fase seguinte"
  assert_contains "$d/out.log" "contestacoes novas" "log explica o recurso por evidencia nova"
  assert_contains "$d/out.log" "Gate 3 — recurso aprovou" "recurso aceita com a contestacao atualizada"
  vp="$d/repo/.phases/prompts/phase-01.verify-2.txt"
  assert_contains "$vp" "RALPH-CONTEST: TASK 1 — o arquivo lido contem o metodo" "recurso recebe a contestacao nova"
  assert_not_contains "$d/out.log" "parando em vez de repetir" "fase nao trava antes do recurso"
fi

# ---------------------------------------------------------------------------
# 65. Recurso sem veredito conserva a reprovacao original e nao aprova.
# ---------------------------------------------------------------------------
if case_enabled verify-appeal-no-verdict; then
  header "65. recurso sem veredito conserva a causa anterior"
  d=$(new_case verify-appeal-no-verdict)
  rc=$(CASE_VERIFY_MODEL=cheap-model run_ralph "$d" verify-appeal-no-verdict --engine codex \
    --model impl-model --effort high --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 1 "$rc" "recurso sem resposta mantém a fase reprovada"
  assert_eq 2 "$(cat "$d/state/verify_calls")" "um verificador e um recurso"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "nenhuma correcao extra apos recurso sem veredito"
  assert_contains "$d/out.log" "Gate 3 — recurso sem veredito; mantida a reprovacao anterior" "recurso nao aprova sem julgar"
  assert_contains "$d/out.log" "o arquivo lido termina antes do metodo" "causa original preservada"
  assert_not_contains "$d/out.log" "Gate 3 — recurso aprovou" "sem veredito nao vira aprovacao"
fi

# ---------------------------------------------------------------------------
# 66. Veredito sem nenhuma leitura nao julgou o codigo. Num run real,
#     numa fase revalidada contra HEAD, o verificador rodou zero comandos
#     e devolveu 11/11 DONE em 8s. Vira "sem veredito": nova sessao com o
#     modelo de implementacao; persistente, a fase encerra sem ciclo de
#     correcao. NOT-CODE e log sem o sinal passam.
# ---------------------------------------------------------------------------
if case_enabled verify-no-reads; then
  header "66. veredito sem leitura de arquivo nao conta"
  for engine in codex claude; do
    d=$(new_case verify-no-reads-$engine)
    rc=$(CASE_VERIFY_MODEL=cheap-model run_ralph "$d" verify-no-reads-once --engine $engine \
      --model impl-model --test-cmd "$d/test.sh")
    assert_eq 0 "$rc" "$engine: exit 0 com a releitura"
    assert_contains "$d/out.log" "Gate 3 — veredito emitido sem nenhuma leitura de arquivo; descartado" "$engine: veredito sem leitura descartado"
    assert_eq 3 "$(cat "$d/state/verify_calls")" "$engine: fase 1 julgada duas vezes, fase 2 uma"
    assert_eq "cheap-model impl-model cheap-model" "$(paste -sd' ' "$d/state/verify_models")" "$engine: releitura com o modelo de implementacao"
    assert_eq 2 "$(cat "$d/state/impl_calls")" "$engine: sem ciclo de correcao"
    assert_eq 3 "$(commits "$d")" "$engine: as 2 fases commitadas"
    test -s "$d/repo/.phases/logs/phase-01.verify-1.last.txt" \
      && ok "$engine: veredito gravado ao lado do log" || bad "$engine: veredito gravado ao lado do log"

    d=$(new_case verify-no-reads-always-$engine)
    rc=$(run_ralph "$d" verify-no-reads-always --engine $engine --test-cmd "$d/test.sh" --max-cycles 3)
    assert_eq 1 "$rc" "$engine: sem leitura persistente encerra a fase"
    assert_eq 2 "$(cat "$d/state/verify_calls")" "$engine: verificador e uma releitura, sem recurso"
    assert_eq 1 "$(cat "$d/state/impl_calls")" "$engine: sem ciclo de correcao"
    assert_contains "$d/out.log" "Gate 3 sem veredito" "$engine: causa e o verificador, nao as tasks"
    assert_contains "$d/out.log" "O verificador emitiu veredito sem ler nenhum arquivo" "$engine: relatorio diz por que"

    d=$(new_case verify-unknown-format-$engine)
    rc=$(run_ralph "$d" verify-unknown-format --engine $engine --test-cmd "$d/test.sh")
    assert_eq 0 "$rc" "$engine: log sem o sinal de leitura nao recusa veredito"
    assert_eq 2 "$(cat "$d/state/verify_calls")" "$engine: uma verificacao por fase"
  done

  # O caso real: fase ja commitada, revalidada contra HEAD sem sessao.
  d=$(new_case verify-no-reads-head)
  mkdir -p "$d/repo/src"
  echo "impl previo" > "$d/repo/src/impl-1.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat(phase-1): Foundation"
  rc=$(run_ralph "$d" verify-no-reads-once --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "HEAD: exit 0"
  assert_contains "$d/out.log" "veredito emitido sem nenhuma leitura de arquivo" "HEAD: veredito sem leitura descartado"
  assert_contains "$d/out.log" "Phase 1: Foundation — VERIFICADA sem sessao" "HEAD: releitura fecha a fase sem sessao"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "HEAD: so a fase 2 abre sessao"

  d=$(new_case verify-no-reads-notcode)
  rc=$(run_ralph "$d" verify-no-reads-notcode --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "NOT-CODE sem leitura: exit 0"
  assert_not_contains "$d/out.log" "sem nenhuma leitura" "NOT-CODE nao depende de leitura"
  assert_eq 2 "$(cat "$d/state/verify_calls")" "NOT-CODE: uma verificacao por fase"
fi

# ---------------------------------------------------------------------------
# 67. Entrega em caminho que o .gitignore exclui. Num run real
#     a entrega de uma fase ficava num diretorio ignorado, privado por regra da feature: o ralph
#     disse "a sessao nao escreveu nada" duas vezes, e a trava de ciclo sem
#     mudanca pararia a fase se o gate 3 reprovasse. A assinatura conta o que
#     as tasks julgadas citam; .harness/, task (manual) e diretorio grande
#     ficam de fora.
# ---------------------------------------------------------------------------
IGNORED_FIXTURE='# Test Project — Project Phases

## Phase 1: Private config

- [ ] **Task:** `private/config.txt` guarda a configuracao local, sem tocar em `.harness/` nem em `deps/`
- [ ] **Task:** `.gitignore` lista `private/` e `cache/`
- [ ] (manual) confira `private/manual.txt` a mao

## Phase 2: Feature

- [ ] **Task:** cria o arquivo C
'

if case_enabled ignored-output; then
  header "67. fase que entrega so em caminho ignorado pelo git"
  d=$(new_case ignored-output)
  printf '%s' "$IGNORED_FIXTURE" > "$d/repo/.spec/init/project-phases.md"
  printf 'private/\ndeps/\ncache/\n.harness/\n' > "$d/repo/.gitignore"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: fixture ignored"
  mkdir -p "$d/repo/private" "$d/repo/deps" "$d/repo/cache"
  echo "manual" > "$d/repo/private/manual.txt"
  echo "build" > "$d/repo/cache/out.bin"
  for i in $(seq 1 501); do : > "$d/repo/deps/f$i"; done
  before=$(commits "$d")
  rc=$(CASE_HARNESS=1 run_ralph "$d" ignored-output --engine codex --test-cmd "$d/test.sh" --max-cycles 3)
  assert_eq 0 "$rc" "exit 0"
  assert_not_contains "$d/out.log" "a sessao nao escreveu nada" "escrita em caminho ignorado conta como escrita"
  assert_not_contains "$d/out.log" "nao alterou nenhum arquivo — parando" "correcao em caminho ignorado nao trava a fase"
  assert_eq 4 "$(cat "$d/state/impl_calls")" "fase 1 com duas correcoes, fase 2 direta"
  assert_eq 4 "$(cat "$d/state/verify_calls")" "cada correcao re-julgada: o memo ve o arquivo novo"
  assert_not_contains "$d/out.log" "recurso" "codigo mudou: verificacao nova, nao recurso"
  assert_contains "$d/out.log" "Phase 1: Private config — COMPLETA" "fase 1 relatada como completa"
  assert_contains "$d/out.log" "so em caminhos que o .gitignore exclui" "relatorio diz por que nao ha commit"
  assert_eq $((before + 1)) "$(commits "$d")" "so a fase 2 commita"
  vp="$d/repo/.phases/prompts/phase-01.verify-1.txt"
  assert_contains "$vp" "Caminhos que as tasks citam e o .gitignore exclui" "verificador sabe da entrega fora do diff"
  assert_contains "$vp" "  private/config.txt" "com o caminho citado"
  assert_not_contains "$vp" "  private/manual.txt" "task (manual) nao entra"
  assert_not_contains "$vp" "  deps" "diretorio grande nao entra"
  assert_not_contains "$vp" "  .harness" "telemetria do run nao entra"
  assert_not_contains "$vp" "  cache" "task sobre o .gitignore cita padrao, nao entrega"
fi

# ---------------------------------------------------------------------------
# 68. RALPH_ISOLATE: o isolamento vale para qualquer plugin, nao so o ai-memory.
#     Outro plugin de memoria (ou qualquer um que injete contexto no
#     SessionStart) sai das sessoes pela mesma lista. A lista substitui o
#     default, e o nome casa por prefixo literal "<nome>@" no plugin.
# ---------------------------------------------------------------------------
if case_enabled hook-isolation-list; then
  header "68. RALPH_ISOLATE isola outros plugins nas duas engines"
  d=$(new_case isolate-list-claude)
  cat > "$d/claude-home/settings.json" <<'JSON'
{
  "model": "opus",
  "hooks": {
    "PreToolUse": [
      { "matcher": "Bash", "hooks": [ { "type": "command", "command": "rtk hook claude" } ] }
    ],
    "SessionStart": [
      { "matcher": "", "hooks": [
        { "type": "command", "command": "/bin/ai-memory hook --event session-start --agent claude-code" },
        { "type": "command", "command": "/opt/outra-memoria/bin/hook session-start" }
      ] }
    ]
  },
  "enabledPlugins": {
    "outra-memoria@mkt": true,
    "outra-memoria-extra@mkt": true,
    "mktux@mktux-harness": true
  }
}
JSON
  rc=$(CASE_ISOLATE="ai-memory, outra-memoria" run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "claude, lista com virgula: exit 0"
  assert_contains "$d/out.log" "Hooks isolados das sessoes do ralph [ai-memory outra-memoria]" "preflight anuncia os nomes normalizados"
  sessions=$(( $(cat "$d/state/impl_calls") + $(cat "$d/state/verify_calls" 2>/dev/null || echo 0) ))
  assert_eq "$sessions" "$(count_lines "$d/state/setting_sources")" "toda sessao isolada"
  assert_not_contains "$d/state/settings_json" "/bin/ai-memory" "hook do ai-memory fora"
  assert_not_contains "$d/state/settings_json" "/opt/outra-memoria" "hook do outro plugin fora"
  assert_not_contains "$d/state/settings_json" "SessionStart" "evento que so tinha hooks isolados some"
  assert_contains "$d/state/settings_json" "rtk hook claude" "hooks fora da lista continuam"
  assert_contains "$d/state/settings_json" '"outra-memoria@mkt":false' "plugin da lista desligado"
  assert_contains "$d/state/settings_json" '"outra-memoria-extra@mkt":true' "nome casa com <nome>@, nao com prefixo solto"
  assert_contains "$d/state/settings_json" '"mktux@mktux-harness":true' "demais plugins continuam ligados"

  # A lista substitui o default: sem ai-memory nela, o ai-memory fica.
  d=$(new_case isolate-list-replaces)
  cp "$TMP/isolate-list-claude/claude-home/settings.json" "$d/claude-home/"
  rc=$(CASE_ISOLATE="nao-instalado" run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "lista sem ai-memory: exit 0"
  assert_eq 0 "$(count_lines "$d/state/setting_sources")" "lista substitui o default: nada a isolar"

  d=$(new_case isolate-list-codex)
  cat > "$d/codex-home/hooks.json" <<'JSON'
{
  "hooks": {
    "SessionStart": [
      { "matcher": "", "hooks": [
        { "type": "command", "command": "echo meu-hook" },
        { "type": "command", "command": "/opt/outra-memoria/bin/hook session-start" }
      ] }
    ]
  }
}
JSON
  cat > "$d/codex-home/config.toml" <<'TOML'
[plugins."ai-memory@ai-memory"]
enabled = true

[plugins."outra-memoria@mkt"]
enabled = true

[plugins."outra-memoria-extra@mkt"]
enabled = true

[plugins."mktux@mktux-harness"]
enabled = true
TOML
  rc=$(CASE_ISOLATE="ai-memory outra-memoria" run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  hooks_json="$d/codex-home/hooks.json"
  assert_eq 0 "$rc" "codex: exit 0"
  assert_eq "hooks.state={\"$hooks_json:session_start:0:1\"={enabled=false}}" \
    "$(sort -u "$d/state/hook_overrides" 2>/dev/null)" "codex: so o handler do outro plugin"
  assert_eq 'plugins={"ai-memory@ai-memory"={enabled=false},"outra-memoria@mkt"={enabled=false}}' \
    "$(sort -u "$d/state/plugin_overrides" 2>/dev/null)" "codex: os dois plugins da lista, nao o -extra"

  d=$(new_case isolate-list-empty)
  cp "$TMP/isolate-list-codex/codex-home/hooks.json" "$TMP/isolate-list-codex/codex-home/config.toml" "$d/codex-home/"
  rc=$(CASE_ISOLATE=" , " run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "lista so com separadores: exit 0"
  assert_eq 0 "$(count_lines "$d/state/hook_overrides")" "lista vazia: hooks intocados"
  assert_eq 0 "$(count_lines "$d/state/plugin_overrides")" "lista vazia: plugins intocados"
fi

# ---------------------------------------------------------------------------
# 69. RALPH_MEMORY_CMD: pagina por fase para outro destino que nao o ai-memory.
#     O comando recebe o caminho da pagina em $1 e o corpo na stdin, depois do
#     commit. Com ele definido, o ai-memory nao e chamado nem conferido. Falha
#     do comando e aviso, nao gate.
# ---------------------------------------------------------------------------
if case_enabled memory-cmd; then
  header "69. RALPH_MEMORY_CMD grava a pagina por fase no lugar do ai-memory"
  d=$(new_case memory-cmd)
  # shellcheck disable=SC2016 # $1 e $MOCK_STATE expandem no bash -c do ralph
  sink='mkdir -p "$MOCK_STATE/sink/$(dirname "$1")" && cat > "$MOCK_STATE/sink/$1" && git rev-parse --short HEAD > "$MOCK_STATE/sink/$1.head"'
  rc=$(CASE_MEMORY=1 CASE_MEMORY_STATUS=1 CASE_MEMORY_CMD="$sink" \
       run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/out.log" "Memoria por fase: RALPH_MEMORY_CMD" "preflight anuncia o comando"
  assert_not_contains "$d/out.log" "fora do ar" "servidor do ai-memory nao e conferido"
  assert_eq 0 "$(cat "$d/state/memory_calls" 2>/dev/null || echo 0)" "ai-memory nao e chamado"
  assert_contains "$d/out.log" "Memoria da fase gravada (RALPH_MEMORY_CMD): ralph/init/phase-01.md" "fase 1 gravada"
  assert_contains "$d/state/sink/ralph/init/phase-01.md" "# init — Phase 1: Foundation" "caminho em \$1, corpo na stdin"
  assert_contains "$d/state/sink/ralph/init/phase-02.md" "cria o arquivo C" "uma pagina por fase"
  phase1=$(git -C "$d/repo" log --format=%h --grep='feat(phase-1)')
  assert_eq "$phase1" "$(cat "$d/state/sink/ralph/init/phase-01.md.head" 2>/dev/null)" "roda com a fase ja commitada"

  d=$(new_case memory-cmd-fails)
  rc=$(CASE_MEMORY=1 CASE_MEMORY_CMD='echo sink-quebrou >&2; exit 3' \
       run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "comando falhando: exit 0"
  assert_contains "$d/out.log" "Falha ao gravar a memoria da fase (RALPH_MEMORY_CMD" "falha vira aviso por fase"
  assert_contains "$d/repo/.phases/logs/phase-01.memory.log" "sink-quebrou" "saida do comando no log da fase"
  assert_eq 3 "$(commits "$d")" "fases commitadas mesmo com a falha"

  # Comando que ignora a stdin nao vira falha. Corpo maior que o buffer do
  # pipe: por pipe, o escritor tomaria SIGPIPE e o pipefail reprovaria a
  # gravacao que deu certo.
  d=$(new_case memory-cmd-no-stdin)
  plan_with_big_phase "$d" 200000
  rc=$(CASE_MEMORY=1 CASE_MEMORY_CMD='true' run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "comando sem ler stdin: exit 0"
  assert_contains "$d/out.log" "Memoria da fase gravada (RALPH_MEMORY_CMD): ralph/init/phase-01.md" "corpo grande ignorado nao e falha"
fi

# ---------------------------------------------------------------------------
# 70. Prompt acima de 128 KiB nas duas engines
# ---------------------------------------------------------------------------
# O Linux limita CADA argumento do exec a 128 KiB (MAX_ARG_STRLEN). Com o prompt
# do claude no argv (-p "$(cat ...)"), uma fase grande ou uma causa de gate 2
# longa saia com "Argument list too long" (exit 126) e a fase caia no gate 0
# como falha de infra. O macOS aceita ate ~1 MiB e nao reproduz o erro; o
# registro do mock (claude_argv_prompt) pega a regressao nos dois sistemas.
if case_enabled big-prompt; then
  header "70. prompt acima de 128 KiB vai pela stdin"
  for eng in claude codex; do
    d=$(new_case "big-prompt-$eng")
    plan_with_big_phase "$d" 200000
    rc=$(run_ralph "$d" ok --engine "$eng" --test-cmd "$d/test.sh")
    assert_eq 0 "$rc" "$eng: fase com plano de 200 KB: exit 0"
    assert_eq 4 "$(commits "$d")" "$eng: as duas fases commitadas (fixture + plano + 2 fases)"
    p1=$(ls "$d/repo/.phases/prompts/"phase-01.cycle-1.txt 2> /dev/null || true)
    [ -n "$p1" ] && [ "$(wc -c < "$p1")" -gt 131072 ] \
      && ok "$eng: prompt de implementacao passou de 128 KiB" \
      || bad "$eng: prompt de implementacao passou de 128 KiB"
    assert_not_contains "$d/out.log" "Argument list too long" "$eng: nenhum exec recusado (en)"
    assert_not_contains "$d/out.log" "Lista de argumentos muito longa" "$eng: nenhum exec recusado (pt_BR)"
  done
  test -f "$TMP/big-prompt-claude/state/claude_argv_prompt" \
    && bad "claude: prompt pelo argv ($(tr '\n' ' ' < "$TMP/big-prompt-claude/state/claude_argv_prompt")bytes)" \
    || ok "claude: prompt pela stdin, nunca pelo argv"
fi

# ---------------------------------------------------------------------------
# 71. Smoke test do codex sugere o ID do modelo. Num run real o --model GPT-6.2-Sol
#     (nome de exibicao) caiu em "not supported when using Codex with a ChatGPT
#     account", a mesma mensagem de um modelo que a versao do codex nao recebe.
#     O models_cache.json do CODEX_HOME separa os dois casos.
# ---------------------------------------------------------------------------
if case_enabled smoke-model-hint; then
  header "71. smoke do codex sugere o ID do modelo"
  CASE_SMOKE=1

  write_models_cache() {
    cat > "$1/codex-home/models_cache.json" <<'JSON'
{"client_version":"0.172.0","models":[
  {"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list"},
  {"slug":"gpt-6-sol","display_name":"GPT-6-Sol","visibility":"list"},
  {"slug":"gpt-6-luna","display_name":"GPT-6-Luna","visibility":"list"},
  {"slug":"gpt-reserve","display_name":"GPT-Reserve","visibility":"hide"}]}
JSON
  }

  i=0
  for asked in GPT-6.2-Sol gpt-sol-6.2 "GPT 6.2 Sol"; do
    i=$((i + 1))
    d=$(new_case "smoke-hint-name-$i")
    write_models_cache "$d"
    rc=$(run_ralph "$d" codex-model-unknown --engine codex --model "$asked" --test-cmd "$d/test.sh")
    assert_eq 1 "$rc" "'$asked': smoke reprova"
    assert_contains "$d/out.log" "o ID do modelo e 'gpt-6.2-sol'" "'$asked': sugere gpt-6.2-sol"
    assert_contains "$d/out.log" "--model gpt-6.2-sol" "'$asked': mostra a flag certa"
    assert_not_contains "$d/out.log" "'gpt-6-sol'" "'$asked': nao confunde com gpt-6-sol"
  done

  d=$(new_case smoke-hint-absent)
  write_models_cache "$d"
  rc=$(run_ralph "$d" codex-model-unknown --engine codex --model gpt-7-nova --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "modelo fora da lista: smoke reprova"
  assert_contains "$d/out.log" "'gpt-7-nova' nao esta entre os modelos que esta conta recebe no codex 0.172.0: gpt-6.2-sol, gpt-6-sol, gpt-6-luna." "lista os IDs visiveis"
  assert_not_contains "$d/out.log" "gpt-reserve" "modelo oculto fica fora da lista"
  assert_contains "$d/out.log" "atualizando o codex (instalado: 0.172.0)" "aponta a atualizacao do codex"

  # ID exato na lista e mesmo assim recusado: lista buscada por outro codex.
  d=$(new_case smoke-hint-listed)
  write_models_cache "$d"
  sed -i.bak 's/"client_version":"0.172.0"/"client_version":"0.165.0"/' "$d/codex-home/models_cache.json"
  rc=$(MOCK_CODEX_VERSION=0.172.0 run_ralph "$d" codex-model-unknown --engine codex --model gpt-6.2-sol --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "ID listado e recusado: smoke reprova"
  assert_contains "$d/out.log" "'gpt-6.2-sol' esta na lista de modelos do codex, mas foi recusado" "ID listado: aponta o acesso da conta"
  assert_contains "$d/out.log" "buscada pelo codex 0.165.0; o instalado e o 0.172.0" "ID listado: mostra as versoes divergentes"

  d=$(new_case smoke-hint-nocache)
  rc=$(run_ralph "$d" codex-model-unknown --engine codex --model GPT-6.2-Sol --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "sem cache: smoke reprova"
  assert_contains "$d/out.log" "nao o nome de exibicao" "sem cache: dica generica"

  d=$(new_case smoke-hint-ok)
  write_models_cache "$d"
  rc=$(run_ralph "$d" ok --engine codex --model gpt-6.2-sol --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "modelo certo: run segue"
  assert_contains "$d/out.log" "Smoke test OK" "modelo certo: smoke passa"
  assert_not_contains "$d/out.log" "Dica:" "modelo certo: nenhuma dica"

  CASE_SMOKE=0
fi

# ---------------------------------------------------------------------------
# 72. Releitura de instrucoes: o prompt diz o que JA esta no contexto, o
#     reread-guard bloqueia a leitura e o relatorio conta. Num run real, "LEIA
#     AGENTS.md" fez 19 de 26 sessoes relerem o arquivo que o Codex injeta.
# ---------------------------------------------------------------------------
# Fixture: AGENTS.md com as diretrizes do time copiadas dentro (como o Laravel
# Boost faz), um doc so citado e, opcionalmente, o CLAUDE.md que importa o AGENTS.md.
make_instruction_docs() {
  local repo="$1" claude="${2:-0}"
  mkdir -p "$repo/.ai/guidelines" "$repo/docs"
  cat > "$repo/.ai/guidelines/app.md" <<'MD'
# Diretrizes do app
- Valide toda entrada na borda, antes da regra de negocio.
- Toda query de listagem pagina com cursor, nunca com offset.
- Nomes de rota em kebab-case, agrupados por modulo.
MD
  cat > "$repo/docs/arquitetura.md" <<'MD'
# Arquitetura
Este doc so e citado pelo AGENTS.md; o conteudo nao esta la.
Camadas: entrada fina, regra num modulo proprio, persistencia sem regra.
MD
  {
    echo "# AGENTS.md"
    echo
    echo "Regras do time moram em .ai/guidelines/app.md — leia antes de editar."
    echo "Arquitetura: docs/arquitetura.md."
    echo
    echo "=== diretrizes espelhadas ==="
    cat "$repo/.ai/guidelines/app.md"
  } > "$repo/AGENTS.md"
  [ "$claude" = "1" ] && printf '# CLAUDE.md\n\n@AGENTS.md\n' > "$repo/CLAUDE.md"
  git -C "$repo" add -A && git -C "$repo" commit -q -m "docs: instrucoes"
}

if case_enabled reread-guard; then
  header "72. releitura de instrucoes ja carregadas: prompt, trava e contagem"

  d=$(new_case reread-codex)
  make_instruction_docs "$d/repo"
  rc=$(run_ralph "$d" reread --engine codex --test-cmd "$d/test.sh")
  p="$d/repo/.phases/prompts/phase-01.cycle-1.txt"
  assert_eq 0 "$rc" "codex: run segue"
  assert_not_contains "$p" "LEIA:" "prompt nao manda mais ler AGENTS.md"
  assert_contains "$p" "JA ESTAO no seu contexto" "prompt diz que as instrucoes ja estao no contexto"
  assert_contains "$p" "  - AGENTS.md" "prompt lista o AGENTS.md"
  assert_contains "$p" "  - .ai/guidelines/app.md (o conteudo esta copiado dentro de AGENTS.md)" "prompt lista a diretriz espelhada"
  assert_not_contains "$p" "docs/arquitetura.md (o conteudo" "doc so citado nao entra na lista"
  assert_contains "$p" "o ralph bloqueia a leitura" "prompt avisa do bloqueio"
  assert_contains "$d/state/session_loaded_docs" ".ai/guidelines/app.md" "RALPH_LOADED_DOCS chega na sessao"
  assert_eq 2 "$(sort -u "$d/state/guard_rc")" "a leitura foi bloqueada em toda sessao de implementacao"
  assert_contains "$d/state/guard_err" "BLOQUEADO pelo reread-guard do ralph: AGENTS.md" "o agente recebe o motivo"
  assert_contains "$d/out.log" "reread-guard: 1 releitura(s) de instrucoes bloqueada(s) nesta sessao (impl)" "log por sessao"
  assert_contains "$d/out.log" "Releitura de instrucoes que ja estavam no contexto: 2 bloqueada(s) pelo reread-guard, 0 passaram." "relatorio soma as releituras"
  assert_contains "$d/out.log" "    2x AGENTS.md" "relatorio agrupa por arquivo"
  assert_contains "$d/out.log" "Instrucoes ja no contexto das sessoes (codex): AGENTS.md, .ai/guidelines/app.md (espelhado em AGENTS.md)" "preflight mostra o que esta carregado"

  # Sem a trava (ou com o hook quebrado), o transcript do codex mostra a leitura.
  d=$(new_case reread-codex-off)
  make_instruction_docs "$d/repo"
  rc=$(RALPH_REREAD_GUARD=0 run_ralph "$d" reread --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "trava desligada: run segue"
  assert_eq "<unset>" "$(cat "$d/state/session_loaded_docs")" "trava desligada: nada exportado"
  assert_eq 0 "$(sort -u "$d/state/guard_rc")" "trava desligada: leitura passa"
  assert_contains "$d/out.log" "1 releitura(s) de instrucoes que ja estavam no contexto passaram nesta sessao (impl)" "transcript: releitura que passou e contada"
  assert_contains "$d/out.log" "0 bloqueada(s) pelo reread-guard, 2 passaram." "relatorio mostra as que passaram"
  assert_not_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "o ralph bloqueia a leitura" "trava desligada: prompt nao promete bloqueio"

  # Claude: carrega o CLAUDE.md e o que ele importa com @.
  d=$(new_case reread-claude)
  make_instruction_docs "$d/repo" 1
  rc=$(run_ralph "$d" reread --engine claude --test-cmd "$d/test.sh")
  p="$d/repo/.phases/prompts/phase-01.cycle-1.txt"
  assert_eq 0 "$rc" "claude: run segue"
  assert_contains "$p" "  - CLAUDE.md" "claude: lista o CLAUDE.md"
  assert_contains "$p" "  - AGENTS.md" "claude: lista o AGENTS.md importado com @"
  assert_contains "$p" ".ai/guidelines/app.md (o conteudo esta copiado dentro de CLAUDE.md, AGENTS.md)" "claude: diretriz espelhada no import"
  assert_eq 2 "$(sort -u "$d/state/guard_rc")" "claude: Read do AGENTS.md bloqueado"

  # Claude sem CLAUDE.md: o AGENTS.md nao e carregado, o prompt manda ler uma vez.
  d=$(new_case reread-claude-unloaded)
  make_instruction_docs "$d/repo"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  p="$d/repo/.phases/prompts/phase-01.cycle-1.txt"
  assert_eq 0 "$rc" "claude sem CLAUDE.md: run segue"
  assert_contains "$p" "Leia uma vez, no inicio, AGENTS.md" "claude sem CLAUDE.md: manda ler o AGENTS.md uma vez"
  assert_not_contains "$p" "JA ESTAO no seu contexto" "claude sem CLAUDE.md: nao diz que esta carregado"
  assert_eq "<unset>" "$(cat "$d/state/session_loaded_docs")" "claude sem CLAUDE.md: trava inativa"
fi

# ---------------------------------------------------------------------------
# 73. Hook que a engine nao rodou: o codex so imprime "hook: X Failed". Num run
#     real os hooks do mktux falharam em toda sessao depois do update do plugin.
# ---------------------------------------------------------------------------
if case_enabled hook-failures; then
  header "73. hooks que falharam na sessao e no smoke viram aviso"
  CASE_SMOKE=1
  d=$(new_case hook-failed)
  rc=$(run_ralph "$d" hook-failed --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "hook falhando nao derruba o run"
  assert_contains "$d/out.log" "Smoke test: 2 hook(s) falharam na sessao de teste" "smoke avisa antes da fase 1"
  assert_contains "$d/out.log" "revise e aprove os hooks" "aviso diz o que fazer"
  assert_contains "$d/out.log" "2 hook(s) falharam nesta sessao (impl)" "sessao de implementacao avisa"
  assert_contains "$d/out.log" "2 hook(s) falharam nesta sessao (verify)" "sessao de verificacao avisa"
  assert_contains "$d/out.log" "Hooks que o codex nao executou: 8, em 4 sessao(oes) deste run." "relatorio soma"

  d=$(new_case hook-ok)
  rc=$(run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "hooks ok: run segue"
  assert_not_contains "$d/out.log" "hook(s) falharam" "hooks ok: nenhum aviso"
  CASE_SMOKE=0
fi

# ---------------------------------------------------------------------------
# 74. Gate 2 sobre o mesmo codigo da ultima suite verde: reaproveita. Num run
#     real a suite levou 96 dos 167 minutos, e rodou de novo sobre codigo identico.
# ---------------------------------------------------------------------------
if case_enabled gate2-reuse; then
  header "74. gate 2 reaproveita a suite verde quando o codigo nao mudou"
  d=$(new_case gate2-reuse)
  mkdir -p "$d/repo/src"
  echo "impl previo" > "$d/repo/src/impl-1.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat: trabalho da run anterior"
  rc=$(run_ralph "$d" already-done --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0"
  assert_eq 1 "$(cat "$d/state/test_calls")" "a suite rodou 1x para as 2 fases sobre o mesmo codigo"
  assert_contains "$d/out.log" "Gate 2 — suite verde reaproveitada" "log diz que reaproveitou"
  assert_contains "$d/out.log" "Gate 2 reaproveitado 1 vez(es)" "relatorio conta"
  assert_contains "$d/repo/.phases/logs/phase-02.test-1.log" "Gate 2 reaproveitado" "log de teste da fase explica"

  d=$(new_case gate2-reuse-off)
  mkdir -p "$d/repo/src"
  echo "impl previo" > "$d/repo/src/impl-1.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat: trabalho da run anterior"
  rc=$(RALPH_GATE2_REUSE=0 run_ralph "$d" already-done --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "RALPH_GATE2_REUSE=0: exit 0"
  assert_eq 2 "$(cat "$d/state/test_calls")" "RALPH_GATE2_REUSE=0: a suite roda toda vez"

  # Codigo mudou (cada fase escreve): nada reaproveitado.
  d=$(new_case gate2-changed)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "codigo mudando: exit 0"
  assert_eq 2 "$(cat "$d/state/test_calls")" "codigo mudando: a suite roda em cada fase"
  assert_not_contains "$d/out.log" "reaproveitada" "codigo mudando: nada reaproveitado"

  # Arquivo nao rastreado novo tambem muda a assinatura.
  d=$(new_case gate2-untracked)
  sig_of() { (cd "$1" && bash -c '. "$0"; content_signature' "$2"); }
  extract=$d/sig.sh
  {
    echo 'STATE_DIR=.phases/state'
    sed -n '/^cited_ignored_signature() {/,/^}/p;/^content_signature() {/,/^}/p' "$RALPH"
    echo 'cited_ignored_paths() { :; }'
  } > "$extract"
  s1=$(sig_of "$d/repo" "$extract")
  echo novo > "$d/repo/novo.txt"
  s2=$(sig_of "$d/repo" "$extract")
  rm "$d/repo/novo.txt"
  s3=$(sig_of "$d/repo" "$extract")
  assert_eq 1 "$([ -n "$s1" ] && [ "$s1" != "$s2" ] && echo 1)" "arquivo novo muda a assinatura"
  assert_eq "$s1" "$s3" "mesmo conteudo, mesma assinatura"
  assert_eq "" "$(git -C "$d/repo" status --porcelain)" "a assinatura nao mexe no index real"
fi

# ---------------------------------------------------------------------------
# 75. AGENTS.md maior que o project_doc_max_bytes do codex: as sessoes recebem
#     o limite com folga em vez de um AGENTS.md cortado no fim.
# ---------------------------------------------------------------------------
if case_enabled agents-md-size; then
  header "75. AGENTS.md acima do limite do codex"
  d=$(new_case agents-big)
  { echo "# AGENTS.md"; for i in $(seq 1 900); do echo "regra $i: linha de convencao com texto suficiente"; done; } > "$d/repo/AGENTS.md"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "docs: agents grande"
  size=$(wc -c < "$d/repo/AGENTS.md" | tr -d ' ')
  rc=$(run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/out.log" "passa do limite do Codex (32 KiB" "avisa do corte"
  need=$(( (size / 4096 + 2) * 4096 ))
  assert_eq "project_doc_max_bytes=$need" "$(sort -u "$d/state/project_doc_overrides")" "toda sessao recebe o limite com folga"

  d=$(new_case agents-big-configured)
  cp "$TMP/agents-big/repo/AGENTS.md" "$d/repo/AGENTS.md"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "docs: agents grande"
  echo 'project_doc_max_bytes = 65536' > "$d/codex-home/config.toml"
  rc=$(run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "limite configurado: exit 0"
  assert_not_contains "$d/out.log" "passa do limite" "limite do config.toml cobre: sem aviso"
  assert_eq 0 "$([ -f "$d/state/project_doc_overrides" ] && echo 1 || echo 0)" "limite do config.toml cobre: sem override"
fi

# ---------------------------------------------------------------------------
# 76. O run roda de uma copia do plugin. Num run real o Codex atualizou o plugin no
#     meio do run e apagou a pasta da versao de onde o ralph tinha subido.
# ---------------------------------------------------------------------------
if case_enabled plugin-snapshot; then
  header "76. o run sobrevive ao plugin apagado no meio"
  d=$(new_case snapshot-ok)
  rc=$(run_ralph "$d" ok --engine codex --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_eq "1" "$(cut -d' ' -f1 "$d/state/session_snapshot" | sort -u)" "toda sessao roda com a copia de pe"
  snap=$(cut -d' ' -f2 "$d/state/session_snapshot" | sort -u)
  assert_eq 1 "$(case "$snap" in */ralph-plugin.*) echo 1 ;; esac)" "MKTUX_HARNESS_ROOT aponta para a copia"
  assert_eq 0 "$([ -e "$snap" ] && echo 1 || echo 0)" "a copia sai no fim do run"
  rev=$(git -C "$SCRIPTS" rev-parse HEAD 2> /dev/null || true)
  if [ -n "$rev" ]; then
    assert_eq "$rev" "$(jq -r '.harness_revision' "$d"/repo/.harness/runs/*.json)" "telemetria guarda a revisao da instalacao, nao da copia"
  fi
  assert_eq "finished" "$(jq -r '.status' "$d"/repo/.harness/runs/*.json)" "telemetria fecha o run (telemetry.py da copia ainda existe no EXIT)"

  # A pasta de onde o ralph subiu some na 1a sessao (o Codex trocou a versao).
  run_deleted() { # run_deleted <dir> [VAR=valor...]
    local dd="$1"; shift
    cp -R "$MKTUX_HARNESS_ROOT" "$dd/plugin"
    (
      RALPH="$dd/plugin/scripts/ralph.sh"
      export MOCK_DELETE_DIR="$dd/plugin" MKTUX_HARNESS_ROOT="$dd/plugin" "$@"
      run_ralph "$dd" delete-plugin --engine codex --test-cmd "$dd/test.sh"
    )
  }
  d=$(new_case snapshot-deleted)
  rc=$(run_deleted "$d")
  assert_eq 0 "$rc" "plugin apagado no meio: exit 0"
  assert_eq 0 "$([ -e "$d/plugin" ] && echo 1 || echo 0)" "o mock apagou mesmo a pasta do plugin"
  assert_eq "finished" "$(jq -r '.status' "$d"/repo/.harness/runs/*.json)" "plugin apagado: telemetria fecha o run"
  assert_eq 4 "$(jq '.attempts | length' "$d"/repo/.harness/runs/*.json)" "plugin apagado: as 4 sessoes do run sao registradas"

  # Sem a copia (RALPH_SNAPSHOT=0), o mesmo cenario perde a telemetria do resto
  # do run: e o que aconteceu num run real.
  d=$(new_case snapshot-off-deleted)
  rc=$(run_deleted "$d" RALPH_SNAPSHOT=0)
  assert_eq "running" "$(jq -r '.status' "$d"/repo/.harness/runs/*.json)" "RALPH_SNAPSHOT=0: run nunca fecha (prova do problema)"
fi

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [ "$FAIL" -eq 0 ]; then
  echo -e "${GREEN}TODOS VERDES: $PASS asserts${NC}"
else
  echo -e "${RED}FALHAS: $FAIL${NC} / verdes: $PASS"
fi
exit $((FAIL > 0 ? 1 : 0))
