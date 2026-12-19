#!/usr/bin/env bash
#
# test-ralph-audit.sh — suite red/green do modo auditoria do ralph (--audit).
#
# Nenhuma chamada de rede, nenhum Docker, nenhum token: `claude` e `codex` sao
# um mock que escreve findings e PoCs conforme MOCK_SCENARIO, e o sandbox.sh da
# fixture e falso (registra a ordem de reset/exec e roda o PoC com sh). A
# aprovacao do sandbox usa o hash que o check-sandbox.sh REAL calcula.
#
# Roda a suite uma vez por awk instalado (gawk, mawk, busybox): o parser do
# findings, o indice do SURFACE e o leitor de transcript sao awk, e o veredito
# tem que ser o mesmo em todos.
#
# Uso: scripts/test-ralph-audit.sh [nome-do-caso]   (exit 0 = tudo verde)

set -uo pipefail

SCRIPTS="$(cd "$(dirname "$0")" && pwd)"
# RALPH_BIN permite apontar para uma copia patchada (prova red dos testes).
RALPH="${RALPH_BIN:-$SCRIPTS/ralph.sh}"
WATCH="${WATCH_BIN:-$SCRIPTS/ralph-watch.sh}"
export MKTUX_HARNESS_ROOT
MKTUX_HARNESS_ROOT="$(cd "$SCRIPTS/.." && pwd)"
ONLY="${1:-}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
CURRENT=""
FLAVOR="default"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

ok()   { PASS=$((PASS + 1)); echo -e "  ${GREEN}ok${NC}   $1"; }
bad()  { FAIL=$((FAIL + 1)); echo -e "  ${RED}FAIL${NC} $1"; }

assert_eq() {
  local expected="$1" actual="$2" msg="$3"
  if [ "$expected" = "$actual" ]; then ok "$msg"; else bad "$msg (esperado '$expected', veio '$actual')"; fi
}

assert_contains() {
  local haystack_file="$1" needle="$2" msg="$3"
  if grep -qF -- "$needle" "$haystack_file" 2> /dev/null; then ok "$msg"; else bad "$msg (nao achou '$needle')"; fi
}

assert_not_contains() {
  local haystack_file="$1" needle="$2" msg="$3"
  if grep -qF -- "$needle" "$haystack_file" 2> /dev/null; then bad "$msg (achou '$needle')"; else ok "$msg"; fi
}

case_enabled() { [ -z "$ONLY" ] || [ "$ONLY" = "$1" ]; }
header() { CURRENT="$1"; echo -e "\n${YELLOW}== [$FLAVOR] $1${NC}"; }
count_of() { if [ -f "$1" ]; then cat "$1"; else echo 0; fi; }
commits() { git -C "$1/repo" rev-list --count HEAD; }

# ---------------------------------------------------------------------------
# Mock engine (claude e codex, dispatch por basename)
# ---------------------------------------------------------------------------

make_mocks() {
  local bin="$1"
  mkdir -p "$bin"
  cat > "$bin/mock-engine" << 'MOCK'
#!/usr/bin/env bash
set -uo pipefail
name=$(basename "$0")
state="${MOCK_STATE:?}"
scenario="${MOCK_SCENARIO:-clean}"

if [ "$name" = "codex" ] && [ "${1:-}" = "--version" ]; then
  echo "codex-cli 0.172.0"
  exit 0
fi

bump() {
  local f="$state/$1" n=0
  [ -f "$f" ] && n=$(cat "$f")
  n=$((n + 1))
  echo "$n" > "$f"
  echo "$n"
}

argv="$*"
model=""; effort=""; last=""; tools=""; disallowed=""; fmt=""; sandbox=""
if [ "$name" = "claude" ]; then
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tools) tools="$2"; shift 2 ;;
      --disallowedTools) disallowed="$2"; shift 2 ;;
      --model) model="$2"; shift 2 ;;
      --effort) effort="$2"; shift 2 ;;
      --output-format) fmt="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
else
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --sandbox) sandbox="$2"; shift 2 ;;
      --model) model="$2"; shift 2 ;;
      -o|--output-last-message) last="$2"; shift 2 ;;
      -c) case "$2" in model_reasoning_effort=*) effort="${2#*=}" ;; esac; shift 2 ;;
      *) shift ;;
    esac
  done
fi
prompt=$(cat)
printf '%s\n' "${RALPH_SESSION_MODE-}" >> "$state/session_modes"

# Resposta final: no claude json vai num resultado JSON; texto vai cru. No
# codex vai para a tela e para o arquivo do -o.
finish() {
  local msg="$1" sid="${2:-}"
  if [ "$name" = "claude" ]; then
    if [ "$fmt" = "json" ]; then
      printf '{"type":"result","subtype":"success","is_error":false,"num_turns":3,"result":"%s","session_id":"%s"}\n' \
        "$(printf '%s' "$msg" | sed 's/"/\\"/g' | awk '{printf "%s\\n", $0}')" "$sid"
    else
      printf '%s\n' "$msg"
    fi
  else
    echo "codex"
    printf '%s\n' "$msg"
    [ -n "$last" ] && printf '%s\n' "$msg" > "$last"
  fi
  exit 0
}

# --- analise ----------------------------------------------------------------
if grep -q '^RALPH_AUDIT_ANALYZE' <<< "$prompt"; then
  findings=$(sed -n 's/^Arquivo de findings: //p' <<< "$prompt" | head -n 1)
  ids=$(sed -n 's/^IDs desta fase: //p' <<< "$prompt" | head -n 1)
  slug=$(basename "$findings" .md)
  pnum=$((10#${slug#phase-}))
  bump analyze_calls > /dev/null
  n=$(bump "analyze_$slug")
  printf 'tools=%s disallowed=%s sandbox=%s fmt=%s model=%s\n' "$tools" "$disallowed" "$sandbox" "$fmt" "$model" > "$state/analyze_flags"
  printf '%s\n' "$prompt" > "$state/analyze_prompt_${slug}_$n"
  audit=$(dirname "$(dirname "$findings")")
  mkdir -p "$audit/findings" "$audit/poc"

  # Recusa do provedor pela politica de conteudo, na fase com itens E: o texto
  # real que cada CLI imprime.
  if [ "$scenario" = "refusal" ] && grep -qw E001 <<< "$ids"; then
    if [ "$name" = "claude" ]; then
      echo '{"type":"result","subtype":"success","is_error":true,"result":"API Error: Claude Code is unable to respond to this request, which appears to violate our Usage Policy (https://www.anthropic.com/legal/aup)."}'
    else
      echo "codex"
      echo "Vou revisar os itens."
      echo "ERROR: This content was flagged for possible cybersecurity risk. If this seems wrong, try rephrasing your request."
    fi
    exit 1
  fi

  # O modelo responde sem chamar ferramenta nenhuma e sai limpo.
  if [ "$scenario" = "no-action" ] && grep -qw E001 <<< "$ids"; then
    if [ "$name" = "claude" ]; then
      echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"Posso ajudar com a revisao defensiva."}'
    else
      echo "codex"
      echo "Posso ajudar com a revisao defensiva."
    fi
    exit 0
  fi

  # Quebras de contrato: a analise escreve fora de audit/.
  [ "$scenario" = "app-edit" ] && echo "editado pela analise" >> src/app.txt
  [ "$scenario" = "spec-edit" ] && echo "| linha nova |" >> .spec/security/ACCESS.md

  where="src/app.txt:1"
  [ -f "$state/where-$slug" ] && where=$(cat "$state/where-$slug")

  poc_exit=""
  case "$scenario" in
    confirmed|verify-rejects-finding) poc_exit=0 ;;
    suspect) poc_exit=3 ;;
    poc-broken-once) if [ "$n" -eq 1 ]; then poc_exit=2; else poc_exit=0; fi ;;
    poc-persona) poc_exit=0 ;;
    poc-shell-error) if [ "$n" -eq 1 ]; then poc_exit=3; else poc_exit=0; fi ;;
  esac

  {
    echo "# Findings: Phase $pnum — mock"
    for id in $ids; do
      [ "$scenario" = "missing-check" ] && [ "$n" -eq 1 ] && [ "$id" = "E002" ] && continue
      if [ -n "$poc_exit" ] && [ "$id" = "E001" ]; then
        echo "CHECK E001: FINDING — pedido de outra persona exposto"
        echo "  owasp: A01"
        echo "  where: $where"
        echo "  severity-hint: high"
        echo "  poc: poc/E001.sh"
        echo "  expect: resposta 200 com o pedido da persona B"
        continue
      fi
      echo "CHECK $id: CLEAN — guarda presente"
      echo "  owasp: A01"
      if ! { [ "$scenario" = "lazy-clean" ] && [ "$n" -eq 1 ] && [ "$id" = "G01" ]; }; then
        echo "  where: $where"
      fi
    done
  } > "$findings"

  if [ -n "$poc_exit" ] && grep -qw E001 <<< "$ids"; then
    if [ "$poc_exit" = "2" ]; then marker="POC-QUEBRADO host nao resolvido"
    else marker="GET /orders/2 -> 200 MOCK-EVIDENCIA"; fi
    printf '#!/bin/sh\n# ralph-poc-in: runner\necho "%s"\nexit %s\n' "$marker" "$poc_exit" > "$audit/poc/E001.sh"
    if [ "$scenario" = "poc-persona" ]; then
      printf '#!/bin/sh\nset -u\necho "login como $PERSONA_A_EMAIL MOCK-EVIDENCIA"\nexit 0\n' > "$audit/poc/E001.sh"
    fi
    # Variavel inexistente: o shell morre antes do ataque e o script diz exit 3.
    if [ "$scenario" = "poc-shell-error" ] && [ "$n" -eq 1 ]; then
      printf '#!/bin/sh\nset -u\nT=$(echo "$PERSONA_INEXISTENTE")\necho "login falhou"\nexit 3\n' > "$audit/poc/E001.sh"
    fi
  fi

  # Leitura de arquivo pela sessao ($state/read-<slug> = caminho relativo):
  # claude grava o Read no transcript da sessao; codex roda um `cat`.
  sid=$(printf '%08d-0000-4000-8000-%012d' "$(bump sessions)" "$n")
  if [ -f "$state/read-$slug" ]; then
    rel=$(cat "$state/read-$slug")
    if [ "$name" = "claude" ]; then
      tdir="${CLAUDE_CONFIG_DIR:?}/projects/-mock-project"
      mkdir -p "$tdir"
      {
        printf '{"type":"user","message":{"role":"user","content":"analise"},"sessionId":"%s"}\n' "$sid"
        printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_r1","name":"Read","input":{"file_path":"%s/%s"}}]},"sessionId":"%s"}\n' "$PWD" "$rel" "$sid"
        printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_r2","name":"Read","input":{"file_path":"/etc/hostname"}},{"type":"tool_use","id":"toolu_r3","name":"Read","input":{"file_path":"%s/.spec/security/ACCESS.md","offset":1}}]},"sessionId":"%s"}\n' "$PWD" "$sid"
      } > "$tdir/$sid.jsonl"
    else
      echo "exec"
      echo "/bin/bash -lc 'sed -n 1,80p $rel' in $PWD"
      echo " succeeded in 0ms:"
      echo "conteudo"
    fi
  fi
  finish "analisado" "$sid"
fi

# --- verificador ------------------------------------------------------------
if grep -q '^RALPH_AUDIT_VERIFY' <<< "$prompt"; then
  n=$(bump verify_calls)
  printf 'tools=%s disallowed=%s sandbox=%s fmt=%s model=%s effort=%s\n' \
    "$tools" "$disallowed" "$sandbox" "$fmt" "$model" "$effort" > "$state/verify_flags"
  printf '%s\n' "$prompt" > "$state/verify_prompt_$n"
  ids=$(sed -n 's/^IDs desta fase: //p' <<< "$prompt" | head -n 1)
  out=""
  for id in $ids; do
    if [ "$scenario" = "verify-rejects-clean" ] && [ "$n" -eq 1 ] && [ "$id" = "G01" ]; then
      out+="CHECK G01: REJECTED — a guarda nao cobre a rota de logout"$'\n'
    elif [ "$scenario" = "verify-rejects-finding" ] && [ "$id" = "E001" ]; then
      out+="CHECK E001: REJECTED — falso positivo: o pedido 2 pertence a persona A"$'\n'
    elif [ "$scenario" = "verify-partial" ] && [ "$id" = "G02" ]; then
      continue
    else
      out+="CHECK $id: UPHELD"$'\n'
    fi
  done
  finish "${out%$'\n'}"
fi

# --- verificador do modo implementacao (FIXES.md) ----------------------------
# Le um arquivo antes do veredito: veredito sem leitura o ralph descarta.
if [ "${RALPH_SESSION_MODE-}" = "verify" ]; then
  printf 'model=%s effort=%s\n' "$model" "$effort" >> "$state/impl_verify_flags"
  if [ "$name" = "codex" ]; then
    echo "exec"
    echo "/bin/bash -lc 'sed -n 1,40p src/other.txt' in $PWD"
    echo " succeeded in 0ms:"
  fi
  finish "TASK 1: DONE"
fi

# Sessao de implementacao (FIXES.md): le e conclui sem escrever; o resultado vai
# no formato da engine (json no claude). Sem a leitura, o ralph para a fase:
# sessao que nao chamou ferramenta nao trabalhou.
if [ "${RALPH_SESSION_MODE-}" = "impl" ]; then
  if [ "$name" = "codex" ]; then
    echo "exec"
    echo "/bin/bash -lc 'cat src/other.txt' in $PWD"
    echo " succeeded in 0ms:"
  fi
  finish "implementado"
fi

# Qualquer outra sessao (smoke test): responde OK.
echo "OK"
MOCK
  chmod +x "$bin/mock-engine"
  ln -sf mock-engine "$bin/claude"
  ln -sf mock-engine "$bin/codex"
}

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

SURFACE_FIXTURE='# Surface: fixture

<!-- Generated by /mktux:security-recon (fixture do test-ralph-audit.sh) -->

## Phase 1: [G] Sessao — login (tier: global)

Antes de analisar, leia:
1. `.spec/security/LIFECYCLE.md`

OWASP: A07
- [ ] G01 — sessao por cookie com expiracao
      Onde: `src/app.txt:1`
- [ ] G02 — regenera a sessao no login
      Onde: `src/app.txt:1`

## Phase 2: [A] Pedidos — handler (tier: high)

- [ ] E001 — `http GET /orders/{id}` → `orders.show` (`src/app.txt:1`)
      Guarda: `auth`
      Entrada: path `id`
      Tags: takes-id, pii
- [ ] E002 — `http POST /orders` → `orders.store` (`src/app.txt:1`)
      Guarda: `auth`
      Entrada: body `items`
      Tags: mutates, mass-assign

## Fora de escopo

- nada
'

ACCESS_FIXTURE='# Access Matrix: fixture

## Roles

- guest
- cliente

## Matrix

| ID | Entrada | guest | cliente | Fonte | Confiança |
|----|---------|-------|---------|-------|-----------|
| E001 | `http GET /orders/{id}` | deny | own | codigo | inferred |
| E002 | `http POST /orders` | deny | allow | codigo | inferred |

## Open questions

_Nenhuma._
'

# sandbox.sh falso: sem docker. health ok (ou nao, via MOCK_SANDBOX_HEALTH),
# up/reset/exec registram a ordem em $MOCK_STATE/sandbox_order; exec roda o
# script com sh e repassa o exit, como o sandbox.sh real faz no container.
make_sandbox() {
  local sb="$1/.spec/security/sandbox"
  mkdir -p "$sb"
  cat > "$sb/sandbox.sh" << 'SBX'
#!/usr/bin/env bash
# sandbox.sh falso do test-ralph-audit.sh
set -uo pipefail
st="${MOCK_STATE:?}"
case "${1:-}" in
  health)
    case "${MOCK_SANDBOX_HEALTH:-ok}" in
      ok) exit 0 ;;
      after-up) [ -f "$st/sandbox_up" ] && exit 0 ;;
    esac
    echo "sandbox: a aplicacao nao respondeu" >&2
    exit 1
    ;;
  up)
    echo "up" >> "$st/sandbox_order"
    : > "$st/sandbox_up"
    exit 0
    ;;
  reset)
    echo "reset" >> "$st/sandbox_order"
    [ "${MOCK_SANDBOX_RESET:-ok}" = "ok" ] || exit 1
    exit 0
    ;;
  exec)
    shift
    svc=runner
    if [ "${1:-}" = "--in" ]; then svc="${2:-}"; shift 2; fi
    echo "exec $svc $(basename "${1:-}")" >> "$st/sandbox_order"
    SANDBOX_PERSONAS="$(cd "$(dirname "$0")" && pwd)/personas.env" sh "$1" < /dev/null
    exit $?
    ;;
  *) exit 0 ;;
esac
SBX
  printf 'PERSONA_A_EMAIL=a@sandbox.test\nPERSONA_B_EMAIL=b@sandbox.test\n' > "$sb/personas.env"
}

# APPROVED a partir do hash que o check-sandbox.sh REAL imprime (modo estatico,
# sem docker; o estatico reprova a fixture, mas o hash sai mesmo assim). O
# --approve exige o --live verde, entao o arquivo e gravado aqui no formato dele.
approve_sandbox() {
  local repo="$1" hash
  hash=$(cd "$repo" && bash "$SCRIPTS/check-sandbox.sh" .spec/security 2> /dev/null | sed -n 's/^  hash: sha256://p')
  if [ -z "$hash" ]; then echo "approve_sandbox: check-sandbox.sh nao imprimiu o hash" >&2; return 1; fi
  printf 'sha256:%s %s\n' "$hash" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$repo/.spec/security/sandbox/APPROVED"
}

new_case() {
  local name="$1"
  local dir="$TMP/$FLAVOR/$name"
  mkdir -p "$dir/repo" "$dir/state" "$dir/bin" "$dir/claude-home" "$dir/codex-home"
  make_mocks "$dir/bin"
  (
    cd "$dir/repo" || exit 1
    git init -q
    git config user.email "test@ralph"
    git config user.name "Ralph Test"
    mkdir -p .spec/security src
    printf '%s' "$SURFACE_FIXTURE" > .spec/security/SURFACE.md
    printf '# Lifecycle: fixture\n' > .spec/security/LIFECYCLE.md
    printf '%s' "$ACCESS_FIXTURE" > .spec/security/ACCESS.md
    printf '# Sandbox: fixture\n' > .spec/security/SANDBOX.md
    echo "app original" > src/app.txt
    echo "outro modulo" > src/other.txt
    make_sandbox .
    approve_sandbox "$PWD" || exit 1
    # .spec/security fica fora do git (o ralph poe no .git/info/exclude).
    printf '.spec/security/\n' >> .git/info/exclude
    git add -A
    git commit -q -m "chore: fixture"
  )
  echo "$dir"
}

audit_of() { echo "$1/repo/.spec/security/audit"; }

# run_ralph <dir> <scenario> [args...] -> ecoa o exit code; log em <dir>/out.log
run_ralph() {
  local dir="$1" scenario="$2"; shift 2
  local rc=0
  (
    cd "$dir/repo" || exit 1
    PATH="$dir/bin:$PATH" \
    MOCK_STATE="$dir/state" \
    MOCK_SCENARIO="$scenario" \
    MOCK_SANDBOX_HEALTH="${CASE_HEALTH:-ok}" \
    MOCK_SANDBOX_RESET="${CASE_RESET:-ok}" \
    RALPH_LIMIT_WAIT_DEFAULT=1 \
    RALPH_LIMIT_BUFFER=1 \
    RALPH_TRANSIENT_BACKOFF=0 \
    RALPH_VERIFY="${CASE_VERIFY:-}" \
    RALPH_VERIFY_MODEL="${CASE_VERIFY_MODEL:-}" \
    RALPH_VERIFY_EFFORT="${CASE_VERIFY_EFFORT:-}" \
    RALPH_SMOKE=0 \
    RALPH_MEMORY=0 \
    RALPH_ISOLATE="" \
    RALPH_POC_TIMEOUT="${CASE_POC_TIMEOUT:-}" \
    CLAUDE_CONFIG_DIR="$dir/claude-home" \
    CODEX_HOME="$dir/codex-home" \
      bash "$RALPH" "$@" > "$dir/out.log" 2>&1
  ) || rc=$?
  echo "$rc"
}

# gates <dir> <seq> -> "0:pass,1:pass,2:skip,3:pass" (sem as duracoes)
gates() {
  awk -F'\t' -v s="$2" '$1 == "PHASE" && $2 == s { print $8 }' "$1/repo/.phases/state/run.tsv" 2> /dev/null \
    | sed -E 's/:[0-9]+(,|$)/\1/g'
}
# task_status <dir> <seq> <idx>
task_status() {
  awk -F'\t' -v s="$2" -v i="$3" '$1 == "TASK" && $2 == s && $3 == i { print $4 }' "$1/repo/.phases/state/run.tsv" 2> /dev/null
}
meta() {
  awk -F'\t' -v k="$2" '$1 == "META" && $2 == k { print $3 }' "$1/repo/.phases/state/run.tsv" 2> /dev/null
}

run_suite() {

# ===========================================================================
# 1. Tudo CLEAN (claude): exit 0, nenhum commit, sem sandbox, travas da sessao
# ===========================================================================
if case_enabled clean; then
  header "1. tudo CLEAN (claude)"
  d=$(new_case clean); A=$(audit_of "$d")
  before=$(commits "$d")
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 0 "$rc" "exit 0"
  assert_eq "$before" "$(commits "$d")" "nenhum commit criado"
  assert_eq "" "$(git -C "$d/repo" status --porcelain)" "arvore do projeto intocada"
  assert_contains "$A/results/phase-01.tsv" $'G01\tCLEAN\t-\t' "results da fase 1 com G01 CLEAN"
  assert_contains "$A/results/phase-02.tsv" $'E002\tCLEAN\t-\t' "results da fase 2 com E002 CLEAN"
  assert_eq "0:pass,1:pass,2:skip,3:pass" "$(gates "$d" 2)" "gate 2 pulado sem FINDING com poc"
  test -e "$d/state/sandbox_order" && bad "nenhum reset/exec no sandbox" || ok "nenhum reset/exec no sandbox"
  assert_eq 2 "$(count_of "$d/state/verify_calls")" "verificador rodou em toda fase (always)"
  assert_contains "$d/out.log" "ACHADOS DA AUDITORIA" "relatorio final da auditoria"
  assert_contains "$d/out.log" "nenhum achado nas fases concluidas" "relatorio sem achado"
  assert_contains "$d/out.log" "sandbox.sh down" "relatorio lembra de desligar o sandbox"
  assert_eq "tools=Read,Glob,Grep,Write,Edit disallowed=Bash,NotebookEdit sandbox= fmt=json model=" \
    "$(cat "$d/state/analyze_flags" 2> /dev/null)" "analise: sem shell, escreve com Write/Edit, saida json"
  assert_contains "$d/state/verify_flags" "disallowed=Write,Edit,NotebookEdit,Bash" "verificador sem escrita"
  assert_contains "$d/state/verify_flags" "model=sonnet" "verificador da auditoria usa sonnet no claude"
  assert_eq "audit,audit-verify" "$(sort -u "$d/state/session_modes" | paste -sd, -)" "sessoes recebem RALPH_SESSION_MODE audit/audit-verify"
  assert_eq "audit" "$(meta "$d" mode)" "estado publica mode=audit"
  assert_eq "done" "$(task_status "$d" 2 1)" "task do check CLEAN fica done"
  assert_contains "$d/repo/.git/info/exclude" ".spec/security/" ".spec/security/ fora do git"
  assert_eq 9 "$(awk -F'\t' '{print NF}' "$A/results/phase-02.tsv" | sort -u)" "results com 9 colunas"
  assert_not_contains "$d/out.log" "command not found" "sem erro de shell no run"
  assert_not_contains "$d/out.log" "unbound variable" "sem variavel nao definida no run"
fi

# ===========================================================================
# 2. FINDING com PoC exit 0 -> CONFIRMED; reset antes do exec e no fim
# ===========================================================================
if case_enabled confirmed; then
  header "2. PoC reproduz -> CONFIRMED"
  d=$(new_case confirmed); A=$(audit_of "$d")
  rc=$(run_ralph "$d" confirmed --audit --engine claude)
  assert_eq 0 "$rc" "exit 0 (achado nao e falha)"
  assert_contains "$A/results/phase-02.tsv" $'E001\tCONFIRMED\tevidence/E001.cycle-1.log\t' "E001 CONFIRMED com evidencia"
  assert_contains "$A/evidence/E001.cycle-1.log" "MOCK-EVIDENCIA" "evidencia gravada pelo ralph"
  assert_eq $'reset\nexec runner ralph-poc-E001\nreset' \
    "$(sed 's/^\(exec runner ralph-poc-E001\)\..*$/\1/' "$d/state/sandbox_order" 2> /dev/null)" \
    "reset antes do exec (PoC empacotado) e reset final"
  assert_contains "$d/state/verify_prompt_2" "MOCK-EVIDENCIA" "verificador recebeu a evidencia do PoC"
  assert_contains "$d/out.log" "1 confirmados" "placar de achados no relatorio"
  assert_contains "$d/out.log" "CONFIRMED  high" "tabela de achados com severidade"
  assert_eq "finding" "$(task_status "$d" 2 1)" "task do achado fica 'finding' no painel"
  assert_eq "1 confirmados · 0 suspeitos · 0 rejeitados" "$(meta "$d" findings)" "placar publicado no estado"
  assert_contains "$d/state/analyze_prompt_phase-02_1" '`takes-id`' "prompt traz o checklist das tags da fase"
  assert_not_contains "$d/state/analyze_prompt_phase-02_1" '`exec`' "prompt nao traz tag ausente da fase"
  assert_not_contains "$d/state/analyze_prompt_phase-02_1" "Neste stack" "sem perfil, sem notas de stack"
  assert_eq "" "$(git -C "$d/repo" status --porcelain)" "arvore do projeto intocada"
fi

# ===========================================================================
# 3. PoC exit 3 -> SUSPECT, sem ciclo de correcao
# ===========================================================================
if case_enabled suspect; then
  header "3. PoC nao reproduz -> SUSPECT"
  d=$(new_case suspect); A=$(audit_of "$d")
  rc=$(run_ralph "$d" suspect --audit --engine claude)
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$A/results/phase-02.tsv" $'E001\tSUSPECT\t' "E001 SUSPECT"
  assert_not_contains "$d/out.log" "Gate 2 vermelho" "exit 3 nao reprova o gate 2"
  assert_eq 1 "$(count_of "$d/state/analyze_phase-02")" "sem ciclo de correcao"
fi

# ===========================================================================
# 4. PoC quebrado no ciclo 1, corrigido no 2
# ===========================================================================
if case_enabled poc-broken-once; then
  header "4. PoC quebrado -> ciclo de correcao com a saida"
  d=$(new_case poc-broken-once); A=$(audit_of "$d")
  rc=$(run_ralph "$d" poc-broken-once --audit --engine claude)
  assert_eq 0 "$rc" "exit 0 depois da correcao"
  assert_eq 2 "$(count_of "$d/state/analyze_phase-02")" "2 ciclos na fase 2"
  assert_contains "$d/state/analyze_prompt_phase-02_2" "POC-QUEBRADO" "correcao recebe a saida do PoC quebrado"
  assert_contains "$d/state/analyze_prompt_phase-02_2" "exit 2" "correcao recebe o exit"
  assert_contains "$A/results/phase-02.tsv" $'E001\tCONFIRMED\tevidence/E001.cycle-2.log\t' "evidencia do ciclo 2"
fi

# ===========================================================================
# 5. personas.env no ambiente do PoC
# ===========================================================================
if case_enabled poc-persona; then
  header "5. PoC le as personas do ambiente"
  d=$(new_case poc-persona); A=$(audit_of "$d")
  rc=$(run_ralph "$d" poc-persona --audit --engine claude)
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$A/evidence/E001.cycle-1.log" "login como a@sandbox.test" "PERSONA_A_EMAIL veio do personas.env"
  assert_contains "$A/results/phase-02.tsv" $'E001\tCONFIRMED\t' "E001 CONFIRMED"
fi

# ===========================================================================
# 6. exit 3 com erro de shell = PoC quebrado, nao SUSPECT
# ===========================================================================
if case_enabled poc-shell-error; then
  header "6. exit 3 com erro de shell -> PoC quebrado"
  d=$(new_case poc-shell-error); A=$(audit_of "$d")
  rc=$(run_ralph "$d" poc-shell-error --audit --engine claude)
  assert_eq 0 "$rc" "exit 0 depois da correcao"
  assert_eq 2 "$(count_of "$d/state/analyze_phase-02")" "erro de shell gera ciclo de correcao"
  assert_contains "$d/state/analyze_prompt_phase-02_2" "PERSONA_INEXISTENTE" "correcao recebe o diagnostico do shell"
  assert_not_contains "$A/results/phase-02.tsv" "SUSPECT" "nao vira SUSPECT"
fi

# ===========================================================================
# 7. Check faltando no findings -> ciclo de correcao com a lista
# ===========================================================================
if case_enabled missing-check; then
  header "7. findings sem um check"
  d=$(new_case missing-check)
  rc=$(run_ralph "$d" missing-check --audit --engine claude)
  assert_eq 0 "$rc" "exit 0 depois da correcao"
  assert_contains "$d/state/analyze_prompt_phase-02_2" "falta CHECK E002" "correcao cita o check que falta"
fi

# ===========================================================================
# 8. CLEAN sem where: -> vermelho
# ===========================================================================
if case_enabled lazy-clean; then
  header "8. CLEAN sem where: e reprovado"
  d=$(new_case lazy-clean)
  rc=$(run_ralph "$d" lazy-clean --audit --engine claude)
  assert_eq 0 "$rc" "exit 0 depois da correcao"
  assert_eq 2 "$(count_of "$d/state/analyze_phase-01")" "fase 1 em 2 ciclos"
  assert_contains "$d/state/analyze_prompt_phase-01_2" "CHECK G01: CLEAN exige 'where:'" "causa: where obrigatorio"
fi

# ===========================================================================
# 9. Analise edita o projeto -> aborta o run inteiro, sem reverter
# ===========================================================================
if case_enabled app-edit; then
  header "9. analise escreve fora de audit/ -> aborta"
  d=$(new_case app-edit)
  rc=$(run_ralph "$d" app-edit --audit --engine claude --keep-going)
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "CONTRATO VIOLADO" "mensagem de contrato violado"
  assert_contains "$d/out.log" "src/app.txt" "aponta o arquivo alterado"
  assert_contains "$d/repo/src/app.txt" "editado pela analise" "nada revertido"
  assert_eq 1 "$(count_of "$d/state/analyze_calls")" "abortou na primeira fase, mesmo com --keep-going"
fi

if case_enabled spec-edit; then
  header "10. analise edita .spec/security/ fora de audit/ -> aborta"
  d=$(new_case spec-edit)
  rc=$(run_ralph "$d" spec-edit --audit --engine claude)
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "CONTRATO VIOLADO" "edicao no ACCESS.md (fora do git) e pega"
  assert_contains "$d/out.log" "ACCESS.md" "aponta o ACCESS.md"
fi

# ===========================================================================
# 10b. Recusa do provedor: fase falha sem ciclo de correcao
# ===========================================================================
if case_enabled refusal; then
  header "10b. provedor recusa a sessao (politica de conteudo)"
  for eng in codex claude; do
    d=$(new_case "refusal-$eng"); A=$(audit_of "$d")
    rc=$(run_ralph "$d" refusal --audit --engine "$eng" --keep-going)
    other=claude; [ "$eng" = "claude" ] && other=codex
    assert_eq 1 "$rc" "$eng: exit 1"
    assert_eq 1 "$(count_of "$d/state/analyze_phase-02")" "$eng: recusa nao ganha ciclo de correcao"
    assert_contains "$d/out.log" "recusou a sessao" "$eng: causa diz que o provedor recusou"
    assert_contains "$d/out.log" "--engine $other --from 2 --to 2" "$eng: sugere a outra engine para a fase"
    assert_contains "$d/out.log" "Fases recusadas pelo provedor da engine $eng" "$eng: relatorio final lista as recusas"
    assert_contains "$A/results/phase-01.tsv" $'G01\tCLEAN' "$eng: fase sem recusa segue auditada"
  done
  d=$(new_case refusal-not)
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_contains "$d/state/analyze_prompt_phase-01_1" "carregar skill" "prompt da analise proibe carregar skill"
  assert_contains "$d/state/verify_prompt_1" "nao carregue skill" "prompt do verificador proibe carregar skill"
fi

# ===========================================================================
# 10c. Analise que nao chamou ferramenta nenhuma: para sem ciclo de correcao
# ===========================================================================
if case_enabled no-action; then
  header "10c. analise sem nenhuma ferramenta"
  for eng in codex claude; do
    d=$(new_case "no-action-$eng"); A=$(audit_of "$d")
    rc=$(run_ralph "$d" no-action --audit --engine "$eng" --keep-going)
    assert_eq 1 "$rc" "$eng: exit 1"
    assert_eq 1 "$(count_of "$d/state/analyze_phase-02")" "$eng: sem ciclo de correcao"
    assert_contains "$d/out.log" "gate 1 — sessao sem nenhuma acao" "$eng: causa reportada"
    assert_not_contains "$d/out.log" "Fases recusadas pelo provedor" "$eng: nao conta como recusa do provedor"
    assert_contains "$A/results/phase-01.tsv" $'G01\tCLEAN' "$eng: fase que trabalhou segue auditada"
  done
fi

# ===========================================================================
# 11. Preflight: aprovacao, sandbox fora do ar, arvore suja, sem SURFACE
# ===========================================================================
if case_enabled approval-mismatch; then
  header "11. sandbox mudou depois da aprovacao"
  d=$(new_case approval-mismatch)
  echo "# mudanca" >> "$d/repo/.spec/security/sandbox/sandbox.sh"
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "/mktux:security-sandbox" "manda reaprovar o sandbox"
  assert_eq 0 "$(count_of "$d/state/analyze_calls")" "nenhuma sessao"
fi

if case_enabled sandbox-down; then
  header "12. sandbox fora do ar: o ralph sobe"
  d=$(new_case sandbox-down); A=$(audit_of "$d")
  rc=$(CASE_HEALTH=after-up run_ralph "$d" clean --audit --engine claude)
  assert_eq 0 "$rc" "exit 0 depois do up"
  assert_eq "up" "$(head -n 1 "$d/state/sandbox_order" 2> /dev/null)" "rodou sandbox.sh up"
  test -f "$d/repo/.phases/logs/sandbox.log" && ok "log do up em .phases/logs/sandbox.log" \
    || bad "log do up em .phases/logs/sandbox.log"

  d=$(new_case sandbox-dead)
  rc=$(CASE_HEALTH=never run_ralph "$d" clean --audit --engine claude)
  assert_eq 1 "$rc" "sandbox que nao sobe -> exit 1"
  assert_eq 0 "$(count_of "$d/state/analyze_calls")" "nenhuma sessao"
fi

if case_enabled reset-fails; then
  header "13. reset do sandbox falha -> aborta"
  d=$(new_case reset-fails)
  rc=$(CASE_RESET=fail run_ralph "$d" confirmed --audit --engine claude --keep-going)
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "reset' falhou antes do PoC E001" "causa: reset antes do PoC"
  assert_not_contains "$d/state/sandbox_order" "exec" "PoC nao rodou"
fi

if case_enabled dirty-tree; then
  header "14. arvore suja"
  d=$(new_case dirty-tree)
  echo "sujo" >> "$d/repo/src/app.txt"
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "A auditoria julga o codigo em HEAD" "mensagem da auditoria"
fi

if case_enabled no-surface; then
  header "15. sem SURFACE.md"
  d=$(new_case no-surface)
  rm -f "$d/repo/.spec/security/SURFACE.md"
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "/mktux:security-recon" "manda rodar o recon"
fi

# ===========================================================================
# 16. Verificador
# ===========================================================================
if case_enabled verify-rejects-clean; then
  header "16. verificador rejeita CLEAN -> ciclo de correcao"
  d=$(new_case verify-rejects-clean)
  rc=$(run_ralph "$d" verify-rejects-clean --audit --engine claude)
  assert_eq 0 "$rc" "exit 0 depois da correcao"
  assert_eq 2 "$(count_of "$d/state/analyze_phase-01")" "fase 1 reanalisada"
  assert_contains "$d/state/analyze_prompt_phase-01_2" "a guarda nao cobre a rota de logout" "correcao recebe o motivo"
fi

if case_enabled verify-rejects-finding; then
  header "17. verificador rejeita FINDING -> REJECTED, nao vermelho"
  d=$(new_case verify-rejects-finding); A=$(audit_of "$d")
  rc=$(run_ralph "$d" verify-rejects-finding --audit --engine claude)
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$A/results/phase-02.tsv" $'E001\tREJECTED\t' "E001 REJECTED"
  assert_contains "$A/results/phase-02.tsv" "verificador: falso positivo" "nota leva o motivo do verificador"
  assert_eq 1 "$(count_of "$d/state/analyze_phase-02")" "sem ciclo de correcao"
fi

if case_enabled verify-partial; then
  header "18. verificador com cobertura incompleta -> vermelho"
  d=$(new_case verify-partial)
  rc=$(run_ralph "$d" verify-partial --audit --engine claude --to 1)
  assert_eq 1 "$rc" "exit 1 (cobertura nunca fecha)"
  assert_contains "$d/out.log" "falta CHECK G02" "causa: check sem veredito"
fi

# ===========================================================================
# 19. Flags
# ===========================================================================
if case_enabled flags; then
  header "19. flags --full, --to, --test-cmd"
  d=$(new_case flags)
  rc=$(run_ralph "$d" clean --full --engine claude)
  assert_eq 1 "$rc" "--full sem --audit -> exit 1"
  assert_contains "$d/out.log" "--full so existe no modo auditoria" "mensagem do --full"
  rc=$(run_ralph "$d" clean --audit --from 2 --to 1 --engine claude)
  assert_eq 1 "$rc" "--to antes de --from -> exit 1"
  rc=$(run_ralph "$d" clean --audit --to x --engine claude)
  assert_eq 1 "$rc" "--to nao numerico -> exit 1"
  rc=$(run_ralph "$d" clean --audit)
  assert_eq 0 "$rc" "--audit sem --engine: exit 0"
  assert_contains "$d/state/analyze_flags" "tools=Read,Glob,Grep,Write,Edit" "--audit sem --engine usa o claude"
  rc=$(run_ralph "$d" clean --audit --engine claude --test-cmd "false")
  assert_eq 0 "$rc" "--test-cmd e ignorado na auditoria"
  assert_contains "$d/out.log" "--test-cmd" "avisa que o --test-cmd nao vale"
fi

# ===========================================================================
# 20. Faixa: --to e --from
# ===========================================================================
if case_enabled range; then
  header "20. --to 1 e --from 2"
  d=$(new_case range); A=$(audit_of "$d")
  rc=$(run_ralph "$d" clean --audit --engine claude --to 1)
  assert_eq 0 "$rc" "--to 1: exit 0"
  assert_eq 1 "$(count_of "$d/state/analyze_calls")" "--to 1: so a fase 1"
  test -f "$A/results/phase-02.tsv" && bad "--to 1: fase 2 sem results" || ok "--to 1: fase 2 sem results"
  rc=$(run_ralph "$d" clean --audit --engine claude --from 2)
  assert_eq 0 "$rc" "--from 2: exit 0"
  assert_eq 1 "$(count_of "$d/state/analyze_phase-02")" "--from 2: fase 2 analisada"
  assert_eq 1 "$(count_of "$d/state/analyze_phase-01")" "--from 2: fase 1 nao roda de novo"
fi

# ===========================================================================
# 21. Re-auditoria incremental
# ===========================================================================
if case_enabled reuse; then
  header "21. store: segundo run reaproveita, mudanca invalida, --full reanalisa"
  d=$(new_case reuse); A=$(audit_of "$d")
  rc=$(run_ralph "$d" confirmed --audit --engine claude)
  assert_eq 0 "$rc" "1o run: exit 0"
  ck=$(awk -F'\t' '$1 == "E001" { print $5 }' "$A/results/phase-02.tsv")
  test -f "$A/store/$ck/block.md" && ok "check arquivado em store/<ckey>/" || bad "check arquivado em store/<ckey>/"
  test -f "$A/store/$ck/poc.sh" && ok "PoC arquivado no store" || bad "PoC arquivado no store"

  rc=$(run_ralph "$d" confirmed --audit --engine claude)
  assert_eq 0 "$rc" "2o run: exit 0"
  assert_eq 2 "$(count_of "$d/state/analyze_calls")" "2o run: nenhuma sessao nova"
  assert_contains "$d/out.log" "reaproveitada" "2o run: fases reaproveitadas"
  assert_contains "$A/results/phase-02.tsv" $'E001\tCONFIRMED\t' "results restaurado do store"
  assert_contains "$A/findings/phase-02.md" "CHECK E001: FINDING" "findings restaurado do store"
  assert_eq "2" "$(meta "$d" reused)" "estado publica as fases reaproveitadas"
  assert_eq "finding" "$(task_status "$d" 2 1)" "painel mostra o achado reaproveitado"
  assert_contains "$d/out.log" "1 confirmados" "placar inclui o reaproveitado"

  echo "app mudou" >> "$d/repo/src/app.txt"
  git -C "$d/repo" commit -qam "chore: muda o app"
  rc=$(run_ralph "$d" confirmed --audit --engine claude)
  assert_eq 0 "$rc" "3o run: exit 0"
  assert_eq 4 "$(count_of "$d/state/analyze_calls")" "3o run: arquivo citado mudou -> as 2 fases reanalisadas"

  rc=$(run_ralph "$d" confirmed --audit --engine claude --full)
  assert_eq 6 "$(count_of "$d/state/analyze_calls")" "--full reanalisa tudo"
fi

# O FIXES.md da triagem roda no modo implementacao, que reescreve .phases/
# (fases, .progress, run.tsv). O progresso da auditoria e o store: a proxima
# auditoria reaproveita o que as correcoes nao tocaram.
if case_enabled fixes-run; then
  header "21b. FIXES.md no modo implementacao nao perde o store"
  d=$(new_case fixes-run)
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 0 "$rc" "auditoria: exit 0"
  printf '%s\n' '# Fixes: fixture' '<!-- Generated by /mktux:security-triage — decisions:sha256:0000000000000000 -->' '' \
    '## Phase 1: RC01 — corrige (severity: high)' '' '- [ ] **Task:** Correção — filtra pelo dono' \
    '  - **Arquivos:** `src/other.txt`' > "$d/repo/.spec/security/FIXES.md"
  rc=$(CASE_VERIFY=off run_ralph "$d" clean --engine codex --test-cmd true .spec/security/FIXES.md)
  assert_eq 0 "$rc" "FIXES.md no modo implementacao: exit 0"
  assert_eq "impl" "$(meta "$d" mode)" "o run do FIXES.md reescreveu o estado (mode=impl)"
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 0 "$rc" "re-auditoria: exit 0"
  assert_eq 2 "$(count_of "$d/state/analyze_calls")" "re-auditoria: as 2 fases reaproveitadas do store, nenhuma sessao nova"
fi

if case_enabled fixes-verify; then
  header "21c. FIXES.md da triagem: verificador no nivel da auditoria"
  fixes_fixture() {
    printf '%s\n' '# Fixes: fixture' "$2" '' \
      '## Phase 1: RC01 — corrige (severity: high)' '' '- [ ] **Task:** Correção — filtra pelo dono' \
      '  - **Arquivos:** `src/other.txt`' > "$1/repo/.spec/security/FIXES.md"
  }
  stamp='<!-- Generated by /mktux:security-triage — decisions:sha256:0000000000000000 -->'
  d=$(new_case fixes-verify-codex); fixes_fixture "$d" "$stamp"
  rc=$(run_ralph "$d" clean --engine codex --test-cmd true .spec/security/FIXES.md)
  assert_eq 0 "$rc" "codex: exit 0"
  assert_contains "$d/state/impl_verify_flags" "model=gpt-6.2-sol effort=medium" "codex: verificador do FIXES.md com esforco medio"
  d=$(new_case fixes-verify-claude); fixes_fixture "$d" "$stamp"
  rc=$(run_ralph "$d" clean --engine claude --test-cmd true .spec/security/FIXES.md)
  assert_eq 0 "$rc" "claude: exit 0"
  assert_contains "$d/state/impl_verify_flags" "model=sonnet" "claude: verificador do FIXES.md usa sonnet"
  # Plano sem o carimbo da triagem: o verificador barato de sempre.
  d=$(new_case fixes-verify-plain); fixes_fixture "$d" '<!-- plano comum -->'
  rc=$(run_ralph "$d" clean --engine codex --test-cmd true .spec/security/FIXES.md)
  assert_contains "$d/state/impl_verify_flags" "model=gpt-6.2-sol effort=low" "plano sem carimbo: esforco baixo"
  d=$(new_case fixes-verify-override); fixes_fixture "$d" "$stamp"
  rc=$(CASE_VERIFY_EFFORT=high run_ralph "$d" clean --engine codex --test-cmd true .spec/security/FIXES.md)
  assert_contains "$d/state/impl_verify_flags" "effort=high" "RALPH_VERIFY_EFFORT ainda manda no FIXES.md"
  # Engine default: claude no FIXES.md da triagem, codex no plano comum.
  d=$(new_case fixes-engine-default); fixes_fixture "$d" "$stamp"
  rc=$(run_ralph "$d" clean --test-cmd true .spec/security/FIXES.md)
  assert_eq 0 "$rc" "FIXES.md sem --engine: exit 0"
  assert_eq "claude" "$(meta "$d" engine)" "FIXES.md da triagem sem --engine roda no claude"
  d=$(new_case fixes-engine-plain); fixes_fixture "$d" '<!-- plano comum -->'
  rc=$(run_ralph "$d" clean --test-cmd true .spec/security/FIXES.md)
  assert_eq "codex" "$(meta "$d" engine)" "plano sem carimbo sem --engine roda no codex"
  d=$(new_case fixes-engine-explicit); fixes_fixture "$d" "$stamp"
  rc=$(run_ralph "$d" clean --engine codex --test-cmd true .spec/security/FIXES.md)
  assert_eq "codex" "$(meta "$d" engine)" "--engine codex ainda manda no FIXES.md"
fi

if case_enabled reuse-access; then
  header "22. store: linha do ACCESS.md mudou -> so a fase do E reanalisada"
  d=$(new_case reuse-access)
  rc=$(run_ralph "$d" clean --audit --engine claude)
  sed -i 's/| E001 | `http GET \/orders\/{id}` | deny | own |/| E001 | `http GET \/orders\/{id}` | deny | allow |/' \
    "$d/repo/.spec/security/ACCESS.md"
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 0 "$rc" "exit 0"
  assert_eq 1 "$(count_of "$d/state/analyze_phase-01")" "fase G nao reanalisada"
  assert_eq 2 "$(count_of "$d/state/analyze_phase-02")" "fase com E001 reanalisada"
fi

if case_enabled read-dep; then
  header "23. store: arquivo LIDO pela sessao vira dep (claude e codex)"
  for eng in claude codex; do
    d=$(new_case "read-dep-$eng")
    echo "src/other.txt" > "$d/state/read-phase-01"
    rc=$(run_ralph "$d" clean --audit --engine "$eng")
    assert_eq 0 "$rc" "$eng: 1o run exit 0"
    assert_contains "$d/repo/.phases/logs/phase-01.deps.tsv" "src/other.txt" "$eng: arquivo lido no deps da fase"
    assert_not_contains "$d/repo/.phases/logs/phase-01.deps.tsv" "ACCESS.md" "$eng: .spec/ fora dos deps"
    echo "mudou" >> "$d/repo/src/other.txt"
    git -C "$d/repo" commit -qam "chore: muda o outro"
    rc=$(run_ralph "$d" clean --audit --engine "$eng")
    assert_eq 2 "$(count_of "$d/state/analyze_phase-01")" "$eng: arquivo lido mudou -> fase reanalisada"
    assert_eq 1 "$(count_of "$d/state/analyze_phase-02")" "$eng: fase que nao o leu, reaproveitada"
  done
fi

if case_enabled read-dep-unicode; then
  header "23b. store: caminho com escape JSON no transcript (acento, BMP, par substituto)"
  d=$(new_case read-dep-unicode)
  printf 'x\n' > "$d/repo/src/café⚡😀.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -qm "chore: arquivo unicode"
  # O transcript traz o caminho com os escapes \uXXXX crus.
  printf '%s' 'src/caf\u00e9\u26a1\ud83d\ude00.txt' > "$d/state/read-phase-01"
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/repo/.phases/logs/phase-01.deps.tsv" "src/café⚡😀.txt" "escape decodificado para o nome real"
  # E o mesmo caminho em UTF-8 cru.
  d=$(new_case read-dep-utf8)
  printf 'x\n' > "$d/repo/src/café⚡😀.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -qm "chore: arquivo unicode"
  printf '%s' 'src/café⚡😀.txt' > "$d/state/read-phase-01"
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_contains "$d/repo/.phases/logs/phase-01.deps.tsv" "src/café⚡😀.txt" "UTF-8 cru tambem vira dep"
fi

# ===========================================================================
# 24. Codex: travas das sessoes e veredito pelo -o
# ===========================================================================
if case_enabled codex; then
  header "24. codex: workspace-write na analise, read-only no verificador"
  d=$(new_case codex); A=$(audit_of "$d")
  rc=$(run_ralph "$d" confirmed --audit --engine codex)
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/state/analyze_flags" "sandbox=workspace-write" "analise com --sandbox workspace-write"
  assert_contains "$d/state/verify_flags" "sandbox=read-only" "verificador com --sandbox read-only"
  assert_contains "$d/state/verify_flags" "model=gpt-6.2-sol effort=medium" "verificador da auditoria com esforco medio"
  assert_contains "$A/results/phase-02.tsv" $'E001\tCONFIRMED\t' "E001 CONFIRMED"
  d=$(new_case codex-override)
  rc=$(CASE_VERIFY_EFFORT=high run_ralph "$d" clean --audit --engine codex)
  assert_contains "$d/state/verify_flags" "effort=high" "RALPH_VERIFY_EFFORT troca o esforco"
fi

# ===========================================================================
# 25. Auditoria de dependencias
# ===========================================================================
add_deps_phase() {
  local repo="$1"
  cat >> "$repo/.spec/security/SURFACE.md" << 'EOF'

## Phase 3: [G] Dependencias e supply chain (tier: global)

OWASP: A03
- [ ] G03 — Advisories conhecidos nas dependências — saída de `.spec/security/deps-audit.sh` em `.spec/security/audit/deps/`
      Onde: `.spec/security/audit/deps/`, `deps.lock`
EOF
  echo "pacote 1.0" > "$repo/deps.lock"
  git -C "$repo" add deps.lock
  git -C "$repo" commit -qm "chore: lockfile"
}

if case_enabled deps; then
  header "25. deps-audit.sh: roda uma vez, saida vira insumo e dep"
  d=$(new_case deps); A=$(audit_of "$d")
  add_deps_phase "$d/repo"
  cat > "$d/repo/.spec/security/deps-audit.sh" << 'EOF'
#!/usr/bin/env bash
out=.spec/security/audit/deps
mkdir -p "$out"
echo '{"advisories":[]}' > "$out/mocktool.json"
echo 0 > "$out/mocktool.exit"
echo "# ausente: outra-ferramenta" > "$out/outra.missing"
echo "rodou" >> "$MOCK_STATE/deps_runs"
EOF
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 0 "$rc" "exit 0"
  assert_eq 1 "$(wc -l < "$d/state/deps_runs" | tr -d ' ')" "deps-audit.sh rodou uma vez"
  assert_contains "$d/out.log" "1 ferramenta(s) rodaram, 1 ausente(s)" "resumo da auditoria de dependencias"
  assert_contains "$d/state/analyze_prompt_phase-03_1" "mocktool" "fase de dependencias recebe a saida"
  assert_contains "$d/repo/.phases/logs/phase-03.deps.tsv" ".spec/security/audit/deps/mocktool.json" "saida do deps-audit e dep da fase"
  assert_contains "$d/repo/.phases/logs/phase-03.deps.tsv" "deps.lock" "lockfile e dep da fase"

  d=$(new_case deps-guard)
  add_deps_phase "$d/repo"
  printf '#!/usr/bin/env bash\necho "instalado" >> deps.lock\n' > "$d/repo/.spec/security/deps-audit.sh"
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 1 "$rc" "deps-audit.sh que mexe no projeto -> exit 1"
  assert_contains "$d/out.log" "deps-audit.sh alterou o projeto" "mensagem do guard"
  assert_eq 0 "$(count_of "$d/state/analyze_calls")" "nenhuma sessao"
fi

# ===========================================================================
# 26. Copia de lockfile no contexto de build divergente -> aviso e segue
# ===========================================================================
if case_enabled stale-copy; then
  header "26. copia divergente no contexto de build"
  d=$(new_case stale-copy)
  echo "pacote 2.0" > "$d/repo/deps.lock"
  git -C "$d/repo" add deps.lock && git -C "$d/repo" commit -qm "chore: lockfile"
  mkdir -p "$d/repo/.spec/security/sandbox/app"
  printf 'FROM scratch\nCOPY deps.lock /app/deps.lock\n' > "$d/repo/.spec/security/sandbox/app/Dockerfile"
  echo "pacote 1.0" > "$d/repo/.spec/security/sandbox/app/deps.lock"
  approve_sandbox "$d/repo"
  rc=$(run_ralph "$d" clean --audit --engine claude)
  assert_eq 0 "$rc" "exit 0 (avisa e segue)"
  assert_contains "$d/out.log" "deps.lock" "aviso cita a copia divergente"
  assert_contains "$d/out.log" "copias que divergem do repo" "relatorio final repete o aviso"
fi

# ===========================================================================
# 27. Perfil de stack: notas por tag no prompt
# ===========================================================================
if case_enabled profile-notes; then
  header "27. perfil de stack acrescenta notas por tag"
  d=$(new_case profile-notes)
  # Projeto do perfil node (package.json na raiz).
  echo '{"name":"fixture","scripts":{"test":"true"}}' > "$d/repo/package.json"
  git -C "$d/repo" add package.json && git -C "$d/repo" commit -qm "chore: manifest"
  rc=$(run_ralph "$d" clean --audit --engine claude --to 2 --from 2)
  assert_eq 0 "$rc" "exit 0 (sem node_modules: a auditoria nao roda suite)"
  assert_contains "$d/state/analyze_prompt_phase-02_1" "Neste stack (node):" "prompt traz as notas do perfil"
  assert_contains "$d/state/analyze_prompt_phase-02_1" "findUnique" "nota da tag takes-id"
fi

# ===========================================================================
# 28. Painel: modo auditoria
# ===========================================================================
if case_enabled watch; then
  header "28. ralph-watch mostra o modo auditoria"
  d=$(new_case watch)
  rc=$(run_ralph "$d" confirmed --audit --engine claude)
  wrc=0
  RALPH_WATCH_COLS=140 bash "$WATCH" --once --no-color "$d/repo" > "$d/watch.log" 2>&1 || wrc=$?
  assert_eq 0 "$wrc" "watch --once sai 0"
  assert_contains "$d/watch.log" "auditoria de seguranca" "titulo do modo auditoria"
  assert_contains "$d/watch.log" "Achados: 1 confirmados" "placar no painel"
  assert_contains "$d/watch.log" "Agora:" "linha de atividade"
fi

# ===========================================================================
# 29. ckey: algoritmo (o mesmo da triagem)
# ===========================================================================
if case_enabled ckey; then
  header "29. ckey estavel por conteudo"
  out=$(
    mkdir -p "$TMP/$FLAVOR/ckey" && cd "$TMP/$FLAVOR/ckey" || exit 1
    printf '%s' "$SURFACE_FIXTURE" > surface.md
    printf '%s\n' '## Phase 3: [G] Repetido (tier: global)' '- [ ] G03 — sessao   por cookie com expiracao' \
      '- [ ] G04 — sessao por cookie com expiracao' >> surface.md
    # shellcheck disable=SC1090
    for l in security-preflight security-prompts security-gates security-store; do . "$SCRIPTS/lib/$l.sh"; done
    sec_index_surface surface.md
    printf '%s %s %s %s\n' "${SX_CK[2:E001]}" "${SX_CK[1:G01]}" "${SX_CK[3:G03]}" "${SX_CK[3:G04]}"
  )
  h() { printf '%s' "$1" | sha256sum | cut -c1-16; }
  read -r ck_e ck_g ck_r1 ck_r2 <<< "$out"
  assert_eq "$(h 'E|http GET /orders/{id}')" "$ck_e" "E: primeiro trecho entre crases"
  assert_eq "$(h 'G|sessao por cookie com expiracao')" "$ck_g" "G: resto com espacos normalizados"
  assert_eq "$(h 'G|sessao por cookie com expiracao#2')" "$ck_r1" "repeticao: 2a ocorrencia leva #2"
  assert_eq "$(h 'G|sessao por cookie com expiracao#3')" "$ck_r2" "repeticao: 3a ocorrencia leva #3"
fi

# ===========================================================================
# 30. Hash de aprovacao: ralph e check-sandbox.sh concordam
# ===========================================================================
if case_enabled hash-parity; then
  header "30. hash de aprovacao igual ao do check-sandbox.sh"
  d=$(new_case hash-parity)
  mkdir -p "$d/repo/.spec/security/sandbox/sub dir" "$d/repo/.spec/security/sandbox/.gate"
  echo "x" > "$d/repo/.spec/security/sandbox/sub dir/B.txt"
  echo "y" > "$d/repo/.spec/security/sandbox/a.txt"
  echo "ignorado" > "$d/repo/.spec/security/sandbox/.gate/live-pass"
  want=$(cd "$d/repo" && bash "$SCRIPTS/check-sandbox.sh" .spec/security 2> /dev/null | sed -n 's/^  hash: sha256://p')
  got=$(
    cd "$d/repo" || exit 1
    # shellcheck disable=SC1090
    . "$SCRIPTS/lib/security-preflight.sh"
    sandbox_approval_hash
  )
  assert_eq "$want" "$got" "sandbox_approval_hash == hash do check-sandbox.sh"
fi

}

# ---------------------------------------------------------------------------
# Uma rodada por implementacao de awk
# ---------------------------------------------------------------------------

ORIG_PATH="$PATH"
RAN=0
for impl in gawk mawk busybox; do
  command -v "$impl" > /dev/null 2>&1 || continue
  shim="$TMP/shim-$impl"
  mkdir -p "$shim"
  if [ "$impl" = "busybox" ]; then
    busybox awk 'BEGIN { exit 0 }' 2> /dev/null || continue
    printf '#!/bin/sh\nexec busybox awk "$@"\n' > "$shim/awk"
    chmod +x "$shim/awk"
  else
    ln -s "$(command -v "$impl")" "$shim/awk"
  fi
  PATH="$shim:$ORIG_PATH"
  FLAVOR="$impl"
  echo -e "\n${YELLOW}######## awk: $impl${NC}"
  run_suite
  RAN=$((RAN + 1))
done
PATH="$ORIG_PATH"
if [ "$RAN" -eq 0 ]; then
  FLAVOR="default"
  echo -e "\n${YELLOW}######## awk: default do sistema${NC}"
  run_suite
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [ "$FAIL" -eq 0 ]; then
  echo -e "${GREEN}TODOS VERDES: $PASS asserts${NC}"
  exit 0
fi
echo -e "${RED}$FAIL FALHA(S)${NC} de $((PASS + FAIL)) asserts"
exit 1
