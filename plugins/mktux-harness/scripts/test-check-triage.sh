#!/usr/bin/env bash
#
# test-check-triage.sh — suite red/green do scripts/check-triage.sh.
#
# Portada do bc-harness (MIT © Beer and Code), commit fa9c123. Fixture neutra:
# a aplicacao auditada e inventada (src/, tests/security/), os vetores de ckey
# tambem.
#
# Monta um projeto sintetico (.spec/security com SURFACE.md, results de 9
# colunas, DECISIONS.tsv) em diretorio temporario e aplica uma mutacao por
# caso: collect (ckey, estados, stale/missing), gate do report, decisions
# (merge, idempotencia) e gate do fixes. Compara a ckey com a do ralph --audit
# (scripts/lib/security-store.sh) e o **Read first:** do FIXES.md com o
# recorte que o ralph faz (scripts/lib/phase-context.sh). Roda a suite inteira
# uma vez por implementacao de awk disponivel (gawk, mawk, busybox) — o script
# precisa dar o mesmo veredito em todas.
#
# Uso: scripts/test-check-triage.sh [nome-do-caso]   (exit 0 = tudo verde)
#   CHECK_TRIAGE_BIN  aponta para uma copia patchada (prova red)

set -uo pipefail
shopt -s extglob

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="${CHECK_TRIAGE_BIN:-$ROOT/scripts/check-triage.sh}"
LIB="$ROOT/scripts/lib"
ONLY="${1:-}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
FLAVOR=""

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

ok()  { PASS=$((PASS + 1)); echo -e "  ${GREEN}ok${NC}   $1"; }
bad() { FAIL=$((FAIL + 1)); echo -e "  ${RED}FAIL${NC} $1"; }

# Oraculo independente da ckey (nao passa pelo awk do script).
ck()    { printf '%s' "$1" | sha256sum | cut -c1-16; }
sha16() { sha256sum < "$1" | cut -c1-16; }
tabs()  { local IFS=$'\t'; printf '%s\n' "$*"; }

# ---------------------------------------------------------------------------
# Chaves do fixture
# ---------------------------------------------------------------------------

# Vetores do contrato: literais (o oraculo confere que batem com sha256).
V_E=ce711f7cfff7a70d   # "E|http POST /password/forgot"
V_G=dddd3ce0ec6654ea   # "G|sessao por cookie `sid` (store `sessions`)"
V_F=5c322652b2c3844d   # "F|Login e logout por sessão"

CK_G02=$(ck 'G|Rate limiting global no login')
CK_E002=$(ck 'E|http POST /login')
CK_E003=$(ck 'E|http GET /orders/{order}')
CK_E004=$(ck 'E|http PUT /orders/{order}')

FK_G02="$CK_G02/A07"
FK_E001="$V_E/A07"
FK_E002="$CK_E002/A01+A05"
FK_E003="$CK_E003/A01"
FK_E004="$CK_E004/A01"
FK_F01="$V_F/A07"
FK_ORPH="0123456789abcdef/A02"

DEP1=1111111111111111
DEP2=2222222222222222
DEP3=3333333333333333
DEP4=4444444444444444

T1="Autorizacao ausente em objetos e campos"
T2="Login sem limite de tentativas"
T3="Regra de leitura de pedidos duvidosa"

TODAY=2026-12-01
export TRIAGE_TODAY="$TODAY"

# ---------------------------------------------------------------------------
# Fixture valida
# ---------------------------------------------------------------------------

make_fixture() {
  local dir="$1"
  mkdir -p "$dir/audit/results"
  echo 'app' > "$(dirname "$(dirname "$dir")")/app.txt"

  cat > "$dir/SURFACE.md" <<'EOF'
# Surface: demo

## Reconciliação

_Sem divergências._

## Phase 1: [G] Autenticação e sessão (tier: global)

Antes de analisar, leia:
1. `.spec/security/LIFECYCLE.md` — pipeline

OWASP: A07
- [ ] G01 — sessao por cookie `sid` (store `sessions`)
      Onde: `src/auth/config.ext:10`
- [ ] G02 — Rate limiting global no login
      Onde: ausente — procurado em `src/http/kernel.ext`

## Phase 2: [A] auth — senha e login (tier: critical)

Antes de analisar, leia:
1. `.spec/security/ACCESS.md` — gabarito

- [ ] E001 — `http POST /password/forgot` → `src/auth/forgot_password.ext:12`
      Guarda: `guest`
      Entrada: `email`
      Tags: unauth, auth-flow, mutates
- [ ] E002 — `http POST /login` → `auth.login` (`src/auth/login.ext:20`)
      Guarda: `session`
      Entrada: body `email`, `password`
      Tags: unauth, auth-flow, mutates

## Phase 3: [A] orders — handler de pedidos (tier: high)

- [ ] E003 — `http GET /orders/{order}` → `orders.show`
      Guarda: `auth`
      Entrada: path `order`
      Tags: takes-id, pii
- [ ] E004 — `http PUT /orders/{order}` → `orders.update`
      Guarda: `auth`
      Entrada: path `order`
      Tags: takes-id, mutates

### Phase 3.1: notas (sub-fase nao vira sessao)

## Phase 4: [F] Login (tier: critical)

- [ ] F01 — Login e logout por sessão
      Passos: E002
      Estado: sessao

## Phase 5: [A] dashboard (tier: low)

- [ ] E005 — `http GET /dashboard`
      Tags: nenhuma

## Phase 6: [A] reports (tier: low)

- [ ] E006 — `http GET /reports`
      Tags: nenhuma

## Fora de escopo

- E099 — `http GET /health` — sem dado
EOF

  local r="$dir/audit/results"
  {
    tabs G01 CLEAN - "sessao ok" "$V_G" A07 - "$DEP1" -
    tabs G02 CONFIRMED evidence/G02.cycle-1.log "sem throttle no login" "$CK_G02" A07 high "$DEP1" poc/G02.sh
  } > "$r/phase-01.tsv"
  {
    tabs E001 SUSPECT - "token de reset previsivel" "$V_E" A07 medium "$DEP2" -
    tabs E002 CONFIRMED evidence/E002.cycle-1.log "login aceita mass-assign" "$CK_E002" A01+A05 critical "$DEP2" poc/E002.sh
  } > "$r/phase-02.tsv"
  {
    tabs E003 REJECTED - "regra de leitura parece faltar" "$CK_E003" A01 low "$DEP3" -
    tabs E004 CONFIRMED evidence/E004.cycle-2.log "IDOR no update" "$CK_E004" A01 high "$DEP3" poc/E004.sh
  } > "$r/phase-03.tsv"
  tabs F01 CLEAN - "logout invalida sessao" "$V_F" A07 - "$DEP4" - > "$r/phase-04.tsv"
  # phase-05 ausente (missing); phase-06 com 4 colunas (stale)
  tabs E006 CLEAN - "sem achado" > "$r/phase-06.tsv"

  {
    printf '# fkey\tdecision\treason\tdecided_at\tdeps_hash\tverdict_at_decision\trc\tstatus\n'
    tabs "$FK_E001" accept "risco aceito: token expira em 60 min" 2026-11-01 "$DEP2" SUSPECT "RC02 Reset de senha" open
    tabs "$FK_E003" fix - 2026-11-01 "$DEP3" REJECTED "RC03 Leitura de pedidos" open
    tabs "$FK_E004" accept "so admin edita" 2026-11-01 9999999999999999 CONFIRMED "RC01 IDOR" open
    tabs "$FK_F01" fix - 2026-11-01 "$DEP4" CONFIRMED "RC04 Logout" open
    tabs "$FK_ORPH" fix - 2026-11-01 "$DEP1" CONFIRMED "RC09 Antigo" open
  } > "$dir/DECISIONS.tsv"
}

DEPS_NONE="Auditoria de dependências não executada."

write_report() { # dir [corpo de ## Dependências] [RC extra, antes de ## Dependências]
  local dir="$1" deps="${2:-$DEPS_NONE}" extra="${3:-}"
  cat > "$dir/REPORT.md" <<EOF
# Security Report: demo
<!-- Generated by /mktux:security-triage — inventory:sha256:$(sha16 "$dir/triage/inventory.tsv") -->

## Resumo

Cobertura: 4 de 6 fases auditadas (1 stale, 1 missing). 1 critical, 1 high, 1 low.

## Causas raiz

### RC01: $T1 (severity: critical)
- Achados: $FK_E002, $FK_E004
- Confiança: confirmed
- OWASP: A01, A05
- Causa: handlers sem regra de acesso nem lista de campos gravaveis
- Impacto: usuario altera pedido alheio
- Exploração: persona user, PUT /orders/{id} de outro usuario
- Evidência: \`.spec/security/audit/poc/E002.sh\`, \`.spec/security/audit/evidence/E002.cycle-1.log\`,
  \`.spec/security/audit/poc/E004.sh\`, \`.spec/security/audit/evidence/E004.cycle-2.log\`
- Correção sugerida: regra de acesso por dono no handler

### RC02: $T2 (severity: high)
- Achados: $FK_G02
- Confiança: confirmed
- OWASP: A07
- Causa: nenhum throttle na rota de login
- Impacto: forca bruta de senha
- Exploração: guest, POST /login em laco
- Evidência: \`.spec/security/audit/poc/G02.sh\`, \`.spec/security/audit/evidence/G02.cycle-1.log\`
- Correção sugerida: limite de tentativas no login

### RC03: $T3 (severity: low)
- Achados: $FK_E003
- Confiança: rejected
- OWASP: A01
- Causa: regra de leitura nao localizada pela analise
- Impacto: leitura de pedido alheio, se a suspeita se confirmar
- Exploração: persona user, GET /orders/{id}
- Correção sugerida: confirmar a regra e cobrir com teste
$extra
## Dependências

$deps

## Decisões herdadas

- $FK_E001 — accept: risco aceito: token expira em 60 min

## Resolvidos

- $FK_F01 — logout invalida sessao

## Limites

O sandbox nao prova comportamento de producao (fila real, e-mail real).

## Checklist manual

- TLS e cabecalhos do proxy
- .env de producao e backups
EOF
}

write_answers() {
  {
    printf '%s\tfix\t\n' "$FK_G02"
    printf '%s\tfix\tcorrigir\n' "$FK_E002"
    printf '%s\tfalse-positive\tmiddleware cobre\n' "$FK_E004"
  } > "$1/triage/answers.tsv"
}

# read_first: como a linha **Read first:** cita o heading (padrao: REPORT.md
# nu antes do heading entre crases).
READ_FIRST_DOC='`REPORT.md`'

fix_phase() { # n rc titulo sev fkeys poc [entrada do item E]
  local n="$1" rc="$2" title="$3" sev="$4" fks="$5" poc="$6" ent="${7:-}"
  printf '## Phase %s: %s — %s (severity: %s)\n\n' "$n" "$rc" "$title" "$sev"
  printf 'Achados: %s\n' "$fks"
  printf '**Read first:** %s `%s: %s (severity: %s)`; findings `.spec/security/audit/findings/phase-0%s.md`\n\n' "$READ_FIRST_DOC" "$rc" "$title" "$sev" "$n"
  printf -- '- [ ] **Task:** Teste de regressão — `tests/security/%s_test.ext` (arquivo novo) cobre estes cenários, um caso de teste cada:\n' "$rc"
  printf -- '  - **Ordem:** escreva este teste antes da correção e confirme que ele falha contra o código atual\n'
  printf -- '  - **Arquivos:** `tests/security/%s_test.ext`\n' "$rc"
  printf -- '  - **Cenários:**\n'
  if [ -n "$poc" ]; then
    if [ -n "$ent" ]; then
      printf -- '    - atacante envia `%s` (PoC `.spec/security/%s`) → recusa, estado inalterado\n' "$ent" "$poc"
    else
      printf -- '    - atacante repete o pedido (PoC `.spec/security/%s`) → recusa, estado inalterado\n' "$poc"
    fi
  else
    printf -- '    - atacante repete o pedido descrito no REPORT → recusa, estado inalterado\n'
  fi
  printf -- '    - ator legítimo faz o mesmo pedido → resultado normal (controle)\n'
  printf -- '- [ ] **Task:** Correção — causa raiz de %s\n' "$rc"
  printf -- '  - **Arquivos:** `src/fix_%s.ext`\n' "$rc"
  printf -- '  - **Acceptance criteria:**\n'
  printf -- '    - o controle de %s fica num ponto compartilhado, antes do handler\n\n' "$rc"
}

write_fixes() { # dir [ordem de RC]
  local dir="$1" order="${2:-RC01 RC02 RC03}" n=0 r
  {
    printf '# Fixes: demo\n<!-- Generated by /mktux:security-triage — decisions:sha256:%s -->\n\n' "$(sha16 "$dir/DECISIONS.tsv")"
    printf 'Correções derivadas da triagem.\n\n'
    for r in $order; do
      n=$((n + 1))
      case "$r" in
        RC01) fix_phase "$n" RC01 "$T1" critical "$FK_E002" audit/poc/E002.sh "POST /login" ;;
        RC02) fix_phase "$n" RC02 "$T2" high "$FK_G02" audit/poc/G02.sh ;;
        RC03) fix_phase "$n" RC03 "$T3" low "$FK_E003" "" ;;
      esac
    done
  } > "$dir/FIXES.md"
}

# ---------------------------------------------------------------------------
# Helpers de caso
# ---------------------------------------------------------------------------

D=""
OUT="$TMP/out.txt"
RC=0

fresh() { rm -rf "$TMP/case"; D="$TMP/case/.spec/security"; OUT="$TMP/out.txt"; make_fixture "$D"; }

# Roda um modo; a ultima linha tem de ser SUMMARY em qualquer exit.
run() {
  bash "$CHECK" "$1" "$D" > "$OUT" 2>&1
  RC=$?
  case "$(tail -n 1 "$OUT")" in
    "SUMMARY "*) ;;
    *) bad "[$1] ultima linha nao e SUMMARY"; sed 's/^/        /' "$OUT" ;;
  esac
}

show() { sed 's/^/        /' "$OUT"; }

# expect <exit> <modo> <msg> [trecho esperado na saida]
expect() {
  local code="$1" mode="$2" msg="$3" needle="${4:-}"
  run "$mode"
  if [ "$RC" -ne "$code" ]; then bad "$msg (exit $RC, esperado $code)"; show; return; fi
  if [ "$code" -ne 0 ] && ! grep -q '^ERRO: ' "$OUT"; then bad "$msg (exit $code sem linha ERRO:)"; show; return; fi
  if [ -n "$needle" ] && ! grep -qF -- "$needle" "$OUT"; then bad "$msg (sem '$needle')"; show; return; fi
  ok "$msg"
}
expect_pass() { expect 0 "$@"; }
expect_fail() { expect 1 "$@"; }
expect_pre()  { expect 2 "$@"; }

expect_out() {
  local msg="$1" needle="$2"
  if grep -qF -- "$needle" "$OUT"; then ok "$msg"; else bad "$msg (nao achou '$needle')"; show; fi
}

# Passo de preparo: nao conta assert quando verde.
setup() {
  run "$1"
  if [ "$RC" -ne 0 ]; then bad "preparo: $1 saiu $RC"; show; return 1; fi
  return 0
}

inv_state() { awk -F'\t' -v k="$1" '$1 == k { print $2 }' "$D/triage/inventory.tsv"; }

expect_state() {
  local fk="$1" want="$2" msg="$3" got
  got=$(inv_state "$fk")
  if [ "$got" = "$want" ]; then ok "$msg"; else bad "$msg (state '$got', esperado '$want')"; sed 's/^/        /' "$D/triage/inventory.tsv"; fi
}

st_collect()   { fresh; setup collect; }
st_report()    { st_collect && write_report "$D"; }
st_decisions() { st_report && write_answers "$D" && setup decisions; }
st_fixes()     { st_decisions && write_fixes "$D"; }

# ---------------------------------------------------------------------------
# CLI e pre-condicoes
# ---------------------------------------------------------------------------

case_cli_usage() {
  fresh
  expect_pre foo "modo desconhecido: exit 2" "uso: check-triage.sh"
  expect_out "modo desconhecido: SUMMARY de erro" "SUMMARY errors=1"
  bash "$CHECK" collect "$D" extra > "$OUT" 2>&1; RC=$?
  if [ "$RC" -eq 2 ] && tail -n 1 "$OUT" | grep -q '^SUMMARY phases=0 '; then ok "argumento sobrando: exit 2 + SUMMARY"; else bad "argumento sobrando (exit $RC)"; show; fi
}

case_preconditions() {
  fresh; rm -f "$D/SURFACE.md"
  expect_pre collect "collect sem SURFACE.md: exit 2" "SURFACE.md nao existe"
  expect_out "collect sem SURFACE.md: SUMMARY zerado" "SUMMARY phases=0 audited=0 stale=0 missing=0"
  fresh; printf '# Surface: demo\n\n## Reconciliação\n' > "$D/SURFACE.md"
  expect_pre collect "SURFACE.md sem fases: exit 2" "sem nenhum heading"
  fresh
  expect_pre report "report sem inventory: exit 2" "rode: check-triage.sh collect"
  st_collect
  expect_pre report "report sem REPORT.md: exit 2" "REPORT.md nao existe"
  st_report
  expect_pre decisions "decisions sem answers.tsv: exit 2" "answers.tsv nao existe"
  st_report; write_answers "$D"
  TRIAGE_TODAY=01/12/2026 bash "$CHECK" decisions "$D" > "$OUT" 2>&1; RC=$?
  if [ "$RC" -eq 2 ] && grep -qF 'TRIAGE_TODAY fora do formato' "$OUT"; then ok "TRIAGE_TODAY invalido: exit 2"; else bad "TRIAGE_TODAY invalido (exit $RC)"; show; fi
  st_collect; printf 'lixo\n' >> "$D/triage/inventory.tsv"
  expect_pre report "inventory corrompido: exit 2" "corrompida — rode collect de novo"
  st_collect; sed -i '1s/.*/# inventario/' "$D/triage/inventory.tsv"
  expect_pre report "inventory sem cabecalho: exit 2" "cabecalho invalido"
}

# ---------------------------------------------------------------------------
# ckey
# ---------------------------------------------------------------------------

case_ckey_vectors() {
  # o oraculo do teste reproduz os vetores do contrato
  [ "$(ck 'E|http POST /password/forgot')" = "$V_E" ] && ok "vetor E (oraculo)" || bad "vetor E (oraculo)"
  [ "$(ck 'G|sessao por cookie `sid` (store `sessions`)')" = "$V_G" ] && ok "vetor G (oraculo)" || bad "vetor G (oraculo)"
  [ "$(ck 'F|Login e logout por sessão')" = "$V_F" ] && ok "vetor F (oraculo)" || bad "vetor F (oraculo)"
  # e o script chega aos mesmos valores: os results usam os literais
  st_collect
  if grep -q "^$V_E/A07	carried	SUSPECT	medium	2	E001	" "$D/triage/inventory.tsv"; then ok "ckey de E = $V_E (vetor)"; else bad "ckey de E diverge do vetor"; cat "$D/triage/inventory.tsv"; fi
  if grep -q "^$V_F/A07	resolved	CLEAN	-	4	F01	" "$D/triage/inventory.tsv"; then ok "ckey de F = $V_F (vetor, UTF-8)"; else bad "ckey de F diverge do vetor"; cat "$D/triage/inventory.tsv"; fi
  expect_out "ckey de G = $V_G (fase 1 auditada com o vetor)" "audited=4 "
  sed -i 's/^- \[ \] G01 — .*/- [ ] G01 — sessao por cookie `sid` (store `session`)/' "$D/SURFACE.md"
  expect_pass collect "texto de G mudou -> ckey muda -> fase stale" "Phase 1: stale — results linha 1 (G01): ckey difere"
}

case_ckey_whitespace() {
  fresh
  sed -i 's/^- \[ \] G01 — .*/- [x] G01 —   sessao por cookie `sid`  (store	`sessions`)   /' "$D/SURFACE.md"
  sed -i 's/^- \[ \] F01 — .*/  - [ ] F01 — Login  e logout	por sessão /' "$D/SURFACE.md"
  setup collect || return
  expect_out "G/F: espacos nas pontas e sequencias de espaco normalizados ([x] e recuo valem)" "audited=4 "
}

case_ckey_e_key_only() {
  fresh
  sed -i 's/^- \[ \] E001 — .*/- [ ] E001 — `http POST \/password\/forgot` → `outro\/handler.ext:99` (movido)/' "$D/SURFACE.md"
  setup collect || return
  expect_state "$FK_E001" carried "E: so o primeiro trecho entre crases entra na ckey"
}

case_ckey_renumber() {
  fresh
  sed -i 's/ E001 — / E101 — /' "$D/SURFACE.md"
  sed -i 's/^E001\t/E101\t/' "$D/audit/results/phase-02.tsv"
  setup collect || return
  if grep -q "^$FK_E001	carried	SUSPECT	medium	2	E101	" "$D/triage/inventory.tsv"; then ok "ID renumerado: fkey e decisao sobrevivem (ID atual no inventory)"; else bad "ID renumerado perdeu a decisao"; cat "$D/triage/inventory.tsv"; fi
  fresh
  sed -i 's/ E001 — / E101 — /' "$D/SURFACE.md"
  expect_pass collect "ID do SURFACE != ID do results: stale" "Phase 2: stale — results linha 1: ID E001 != E101"
}

case_ckey_duplicate() {
  fresh
  # E007 e E008 repetem a chave de E003 (S = "E|http GET /orders/{order}"):
  # a 1a ocorrencia mantem S puro; a 2a usa S#2, a 3a S#3 — nada fica duplicado
  sed -i 's/^- \[ \] E005 — .*/&\n- [ ] E007 — `http GET \/orders\/{order}` (rota duplicada)\n- [ ] E008 — `http GET \/orders\/{order}` (de novo)/' "$D/SURFACE.md"
  local s='E|http GET /orders/{order}'
  {
    tabs E005 CLEAN - "dashboard ok" "$(ck 'E|http GET /dashboard')" - - 5555555555555555 -
    tabs E007 CONFIRMED - "IDOR na rota duplicada" "$(ck "$s#2")" A01 high 5555555555555555 -
    tabs E008 CLEAN - "ok" "$(ck "$s#3")" A01 - 5555555555555555 -
  } > "$D/audit/results/phase-05.tsv"
  expect_pass collect "S repetido: 2a/3a ocorrencia com #2/#3, todas as fases auditadas" "SUMMARY phases=6 audited=5 stale=1 missing=0"
  expect_state "$FK_E003" pending-fix "S repetido: 1a ocorrencia mantem S puro (decisao preservada)"
  expect_state "$(ck "$s#2")/A01" new "S repetido: 2a ocorrencia vira fkey proprio (sha256 de S#2)"
  sed -i "s|^E007\t\(.*\)\t$(ck "$s#2")\t|E007\t\1\t$CK_E003\t|" "$D/audit/results/phase-05.tsv"
  expect_pass collect "2a ocorrencia com a ckey de S puro: stale" "Phase 5: stale — results linha 2 (E007): ckey difere"
}

# ---------------------------------------------------------------------------
# collect: estados, stale/missing, formato
# ---------------------------------------------------------------------------

case_states() {
  st_collect || return
  expect_out "contagens do fixture" "SUMMARY phases=6 audited=4 stale=1 missing=1 new=2 revalidate=1 pending_fix=1 carried=1 resolved=1"
  expect_state "$FK_G02"  new         "sem decisao -> new"
  expect_state "$FK_E002" new         "sem decisao (owasp composto) -> new"
  expect_state "$FK_E001" carried     "accept + deps igual -> carried"
  expect_state "$FK_E004" revalidate  "accept + deps diferente -> revalidate"
  expect_state "$FK_E003" pending-fix "fix + deps igual -> pending-fix"
  expect_state "$FK_F01"  resolved    "decisao open + check CLEAN -> resolved"
  if grep -qF "$FK_ORPH" "$D/triage/inventory.tsv"; then bad "decisao de ckey fora do SURFACE virou linha"; else ok "decisao de ckey fora do SURFACE nao vira linha"; fi
}

case_state_fp_carried() {
  fresh
  sed -i "s|^$FK_E004\taccept\tso admin edita\t2026-11-01\t9999999999999999|$FK_E004\tfalse-positive\tso admin edita\t2026-11-01\t$DEP3|" "$D/DECISIONS.tsv"
  setup collect || return
  expect_state "$FK_E004" carried "false-positive + deps igual -> carried"
}

case_state_fix_changed() {
  fresh
  sed -i "s|\t$DEP3\tREJECTED\t|\t5555555555555555\tREJECTED\t|" "$D/DECISIONS.tsv"
  setup collect || return
  expect_state "$FK_E003" revalidate "fix + deps diferente -> revalidate (fix nao resolveu)"
}

case_state_investigate() {
  fresh
  sed -i "s|^$FK_E003\tfix\t|$FK_E003\tinvestigate\t|" "$D/DECISIONS.tsv"
  setup collect || return
  expect_state "$FK_E003" revalidate "investigate -> revalidate"
}

case_state_resolved_owasp() {
  fresh
  tabs "$CK_E002/A01" fix - 2026-11-01 "$DEP2" CONFIRMED "RC01 Login" open >> "$D/DECISIONS.tsv"
  setup collect || return
  expect_state "$CK_E002/A01" resolved "achado mudou de owasp -> fkey antigo resolved"
  expect_state "$FK_E002" new "achado mudou de owasp -> fkey novo new"
}

case_state_reopened() {
  fresh
  sed -i "s|^$FK_F01\tfix\t-\t2026-11-01\t$DEP4\tCONFIRMED\tRC04 Logout\topen|$FK_F01\tfix\t-\t2026-11-01\t$DEP4\tCONFIRMED\tRC04 Logout\tresolved|" "$D/DECISIONS.tsv"
  setup collect || return
  if inv_state "$FK_F01" | grep -q .; then bad "decisao resolved + check CLEAN virou linha"; else ok "decisao ja resolved nao gera linha resolved de novo"; fi
  tabs F01 CONFIRMED - "regressao" "$V_F" A07 high "$DEP4" - > "$D/audit/results/phase-04.tsv"
  setup collect || return
  expect_state "$FK_F01" revalidate "decisao resolved + achado voltou -> revalidate"
}

case_owasp_normalized() {
  fresh
  sed -i "s|\tA01+A05\tcritical\t|\tA05, A01 (injection)\tcritical\t|" "$D/audit/results/phase-02.tsv"
  setup collect || return
  expect_state "$FK_E002" new "owasp do results normalizado (A05, A01 -> A01+A05)"
}

case_stale_missing() {
  st_collect || return
  expect_out "results de 4 colunas: stale" "Phase 6: stale — results linha 1: 4 coluna(s), esperado 9"
  expect_out "fase sem results: missing" "1 fase(s) sem results (missing): 5"
  fresh; sed -i '$d' "$D/audit/results/phase-03.tsv"
  expect_pass collect "results com linha a menos: stale" "Phase 3: stale — results com 1 linha(s), a fase tem 2"
  fresh; sed -i "s|\t$CK_G02\t|\tffffffffffffffff\t|" "$D/audit/results/phase-01.tsv"
  expect_pass collect "ckey do results != SURFACE: stale" "Phase 1: stale — results linha 2 (G02): ckey difere"
  fresh; sed -i 's/\tCONFIRMED\t/\tFINDING\t/' "$D/audit/results/phase-03.tsv"
  expect_pass collect "veredito fora do vocabulario: stale" "veredito fora do vocabulario \"FINDING\""
  fresh; sed -i 's|poc/E004.sh|../../poc.sh|' "$D/audit/results/phase-03.tsv"
  expect_pass collect "poc com .. : stale" "evidencia/poc fora do formato"
  fresh; sed -i 's|evidence/E004.cycle-2.log|/tmp/E004.log|' "$D/audit/results/phase-03.tsv"
  expect_pass collect "evidencia absoluta: stale" "evidencia/poc fora do formato"
  fresh; rm -rf "$D/audit"
  expect_pass collect "sem audit/: tudo missing, exit 0" "SUMMARY phases=6 audited=0 stale=0 missing=6"
}

case_inventory_format() {
  st_collect || return
  local inv="$D/triage/inventory.tsv" want got
  if [ "$(head -n 1 "$inv")" = "# inventory v1 surface:$(sha16 "$D/SURFACE.md")" ]; then ok "cabecalho com sha16 do SURFACE.md"; else bad "cabecalho do inventory: $(head -n 1 "$inv")"; fi
  if awk -F'\t' 'NR > 1 && NF != 13 { bad = 1 } END { exit bad }' "$inv"; then ok "toda linha tem 13 colunas"; else bad "linha sem 13 colunas"; cat "$inv"; fi
  want=$(tabs "$FK_G02" new CONFIRMED high 1 G02 A07 audit/evidence/G02.cycle-1.log audit/poc/G02.sh "$DEP1" - - "sem throttle no login")
  if grep -qxF -- "$want" "$inv"; then ok "linha new: evidencia/poc relativos a .spec/security, decisao anterior -"; else bad "linha de G02 difere"; cat "$inv"; fi
  want=$(tabs "$FK_E004" revalidate CONFIRMED high 3 E004 A01 audit/evidence/E004.cycle-2.log audit/poc/E004.sh "$DEP3" accept "so admin edita" "IDOR no update")
  if grep -qxF -- "$want" "$inv"; then ok "linha revalidate traz decisao e motivo anteriores"; else bad "linha de E004 difere"; cat "$inv"; fi
  want=$(tabs "$FK_F01" resolved CLEAN - 4 F01 A07 - - "$DEP4" fix - "logout invalida sessao")
  if grep -qxF -- "$want" "$inv"; then ok "linha resolved: veredito/fase/ID atuais"; else bad "linha de F01 difere"; cat "$inv"; fi
  got=$(awk -F'\t' 'NR > 1 { printf "%s ", $6 }' "$inv")
  if [ "$got" = "G02 E001 E002 E003 E004 F01 " ]; then ok "ordem estavel (fase, posicao)"; else bad "ordem: $got"; fi
  cp "$inv" "$TMP/inv1"
  setup collect || return
  if cmp -s "$inv" "$TMP/inv1"; then ok "collect idempotente"; else bad "collect 2x gerou inventory diferente"; fi
  if [ -z "$(find "$D/triage" -name '.*' ! -name . -print -quit)" ]; then ok "nenhum temporario sobra em triage/"; else bad "temporario sobrou em triage/"; ls -la "$D/triage"; fi
}

case_collect_bad_decisions() {
  fresh
  printf '%s\tfix\n' "$FK_G02" >> "$D/DECISIONS.tsv"
  expect_fail collect "DECISIONS.tsv corrompido: exit 1" "DECISIONS.tsv:7: 2 coluna(s), esperado 8"
  fresh
  sed -i "s|\topen$|\taberto|" "$D/DECISIONS.tsv"
  expect_fail collect "DECISIONS.tsv com status invalido: exit 1" "status fora do vocabulario \"aberto\""
  fresh
  sed -i "s|\trisco aceito: token expira em 60 min\t|\t-\t|" "$D/DECISIONS.tsv"
  expect_fail collect "DECISIONS.tsv com accept sem motivo: exit 1" "accept exige motivo"
}

# ---------------------------------------------------------------------------
# gate do report
# ---------------------------------------------------------------------------

case_report_valid() {
  st_report || return
  expect_pass report "REPORT.md valido passa" "SUMMARY rcs=3 critical=1 high=1 medium=0 low=1 info=0 errors=0"
  sed -i "s|^- Achados: $FK_G02$|- Achados: \`$FK_G02\`|" "$D/REPORT.md"
  expect_pass report "fkey entre crases tambem vale"
}

case_report_stamp() {
  st_report || return
  sed -i '2s/inventory:sha256:[0-9a-f]*/inventory:sha256:0000000000000000/' "$D/REPORT.md"
  expect_fail report "carimbo errado reprova" "nao confere com o inventory.tsv atual"
  st_report || return
  sed -i 's/sem throttle no login/sem throttle nenhum/' "$D/audit/results/phase-01.tsv"
  setup collect || return
  expect_fail report "inventory regenerado depois do REPORT: carimbo reprova" "nao confere com o inventory.tsv atual"
  st_report || return
  sed -i '2d' "$D/REPORT.md"
  expect_fail report "sem carimbo reprova" "linha 2 deve ser o carimbo"
  st_report || return
  sed -i '2s|/mktux:security-triage|/security:triage|' "$D/REPORT.md"
  expect_fail report "carimbo com o comando do upstream reprova" "linha 2 deve ser o carimbo \"<!-- Generated by /mktux:security-triage"
  st_report || return
  sed -i '1s/.*/# Relatorio/' "$D/REPORT.md"
  expect_fail report "linha 1 fora do formato reprova" 'linha 1 deve ser "# Security Report: <projeto>"'
}

case_report_membership() {
  st_report || return
  sed -i "s|^- Achados: $FK_E002, $FK_E004$|- Achados: $FK_E002|" "$D/REPORT.md"
  expect_fail report "achado triavel fora de qualquer RC reprova" "$FK_E004 (revalidate) nao aparece em nenhum"
  st_report || return
  sed -i "s|^- Achados: $FK_G02$|- Achados: $FK_G02, $FK_E004|" "$D/REPORT.md"
  expect_fail report "achado em dois RC reprova" "RC02: Achados: $FK_E004 ja aparece em RC01"
  st_report || return
  sed -i "s|^- Achados: $FK_E003$|- Achados: $FK_E003, $FK_E001|" "$D/REPORT.md"
  expect_fail report "carried em Achados reprova" "$FK_E001 tem state carried"
  st_report || return
  sed -i "s|^- Achados: $FK_E003$|- Achados: $FK_E003, $FK_F01|" "$D/REPORT.md"
  expect_fail report "resolved em Achados reprova" "$FK_F01 tem state resolved"
  st_report || return
  sed -i "s|^- Achados: $FK_E003$|- Achados: $FK_E003, ffffffffffffffff/A01|" "$D/REPORT.md"
  expect_fail report "fkey desconhecido em Achados reprova" "ffffffffffffffff/A01 nao existe no inventory.tsv"
  st_report || return
  sed -i "s|^- Achados: $FK_E003$|- Achados: $FK_E003, E003|" "$D/REPORT.md"
  expect_fail report "ID no lugar de fkey reprova" 'fkey fora do formato "E003"'
}

case_report_rc_rules() {
  st_report || return
  sed -i 's/^### RC03: /### RC04: /' "$D/REPORT.md"
  expect_fail report "RC com buraco na numeracao reprova" "RC04: numeracao deve ser RC01, RC02... sem buraco (esperado RC03)"
  st_report || return
  sed -i 's/^\(### RC03: .*\)(severity: low)$/\1(severity: critical)/' "$D/REPORT.md"
  expect_fail report "RC fora da ordem de severidade reprova" "RC03: fora da ordem de severidade"
  st_report || return
  sed -i 's/(severity: high)$/(severity: severe)/' "$D/REPORT.md"
  expect_fail report "severity fora do vocabulario reprova" 'RC02: severity fora do vocabulario "severe"'
  st_report || return
  sed -i 's/^### RC02: \(.*\) (severity: high)$/### RC02 - \1/' "$D/REPORT.md"
  expect_fail report "heading de RC fora do formato reprova" "heading de causa raiz fora do formato"
  st_report || return
  sed -i 's/^### RC02: Login sem limite/### RC02: `POST \/login` sem limite/' "$D/REPORT.md"
  expect_fail report "titulo de RC com crase reprova (o FIXES.md o cita entre crases)" "RC02: titulo sem crase"
  st_report || return
  sed -i 's/^- Confiança: rejected$/- Confiança: suspect/' "$D/REPORT.md"
  expect_fail report "Confiança diferente da recomputada reprova" 'RC03: Confiança "suspect" difere da recomputada "rejected"'
  st_report || return
  sed -i 's/^- Confiança: rejected$/- Confiança: alta/' "$D/REPORT.md"
  expect_fail report "Confiança fora do vocabulario reprova" 'Confiança fora do vocabulario "alta"'
  st_report || return
  sed -i 's/^- OWASP: A01, A05$/- OWASP: A01/' "$D/REPORT.md"
  expect_fail report "OWASP sem a uniao dos membros reprova" "RC01: OWASP nao contem A05 de $FK_E002"
  st_report || return
  sed -i 's/^- OWASP: A07$/- OWASP: A07, A09/' "$D/REPORT.md"
  expect_pass report "OWASP com tokens a mais passa"
  sed -i 's/^- OWASP: A07, A09$/- OWASP: A07 (Authentication Failures)/' "$D/REPORT.md"
  expect_fail report "OWASP fora do formato reprova" 'RC02: OWASP fora do formato "A01[, A05]"'
}

case_report_fields() {
  st_report || return
  sed -i '/^- Impacto: forca bruta de senha$/d' "$D/REPORT.md"
  expect_fail report "campo obrigatorio ausente reprova" 'RC02: falta o campo "- Impacto:"'
  st_report || return
  sed -i 's/^- Causa: nenhum throttle na rota de login$/- Causa:/' "$D/REPORT.md"
  expect_fail report "campo obrigatorio vazio reprova" 'RC02: campo "- Causa:" vazio'
  st_report || return
  sed -i 's/^- Causa: nenhum throttle na rota de login$/- Causa:\n  nenhum throttle na rota de login/' "$D/REPORT.md"
  expect_pass report "valor do campo na linha seguinte (recuada) vale"
  st_report || return
  sed -i '/^- Causa: nenhum throttle/{h;d};/^- Impacto: forca bruta/{G}' "$D/REPORT.md"
  expect_fail report "campos fora da ordem reprovam" "RC02: campos fora da ordem"
  st_report || return
  sed -i "\|^- Achados: $FK_G02\$|p" "$D/REPORT.md"
  expect_fail report "campo repetido reprova" 'RC02: campo "- Achados:" repetido'
  st_report || return
  sed -i 's|, `.spec/security/audit/evidence/E004.cycle-2.log`||' "$D/REPORT.md"
  expect_fail report "Evidência sem um caminho de evidencia reprova" "RC01: Evidência nao cita audit/evidence/E004.cycle-2.log"
  st_report || return
  sed -i 's|`.spec/security/audit/poc/G02.sh`, ||' "$D/REPORT.md"
  expect_fail report "Evidência sem o poc reprova" "RC02: Evidência nao cita audit/poc/G02.sh"
  st_report || return
  sed -i '/^- Evidência: `.spec\/security\/audit\/poc\/G02.sh/d' "$D/REPORT.md"
  expect_fail report "Evidência ausente com membro que tem poc reprova" 'RC02: falta o campo "- Evidência:"'
}

case_report_inherited_resolved() {
  st_report || return
  sed -i "\|^- $FK_E001 — |d" "$D/REPORT.md"
  expect_fail report "Decisões herdadas sem um carried reprova" "Decisões herdadas: falta $FK_E001 (carried)"
  st_report || return
  sed -i "s|^- $FK_E001 — accept:|- $FK_E001 — fix:|" "$D/REPORT.md"
  expect_fail report "Decisões herdadas com decisao errada reprova" "deve trazer a decisao anterior \"accept: <motivo>\""
  st_report || return
  sed -i "s|^- $FK_E001 — .*|&\n- $FK_E003 — fix: pendente|" "$D/REPORT.md"
  expect_fail report "Decisões herdadas com nao-carried reprova" "Decisões herdadas: $FK_E003 nao e carried"
  st_report || return
  sed -i "\|^- $FK_F01 — |d" "$D/REPORT.md"
  expect_fail report "Resolvidos sem um resolved reprova" "Resolvidos: falta $FK_F01 (resolved)"
  st_report || return
  sed -i "s|^- $FK_F01 — logout invalida sessao$|- $FK_F01|" "$D/REPORT.md"
  expect_fail report "item de Resolvidos sem resumo reprova" "Resolvidos: item fora do formato"
  # sem resolved: a secao diz "Nenhum."
  fresh; sed -i "\|^$FK_F01\t|d" "$D/DECISIONS.tsv"; setup collect || return; write_report "$D"
  expect_fail report "Resolvidos com item que nao e resolved reprova" "Resolvidos: $FK_F01 nao e resolved"
  sed -i "s|^- $FK_F01 — logout invalida sessao$||" "$D/REPORT.md"
  expect_fail report "Resolvidos vazio sem \"Nenhum.\" reprova" 'Resolvidos: nenhum resolved — a secao deve dizer "Nenhum."'
  sed -i 's/^## Resolvidos$/## Resolvidos\n\nNenhum./' "$D/REPORT.md"
  expect_pass report "Resolvidos vazio com \"Nenhum.\" passa"
}

case_report_sections() {
  st_report || return
  sed -i 's/^## Limites$/## Notas\n\nqualquer coisa\n\n## Limites/' "$D/REPORT.md"
  expect_fail report "secao ## extra reprova" "secao nao permitida: ## Notas"
  st_report || return
  sed -i 's/^## Resolvidos$/## RESOLVIDOS_TMP/; s/^## Limites$/## Resolvidos/; s/^## RESOLVIDOS_TMP$/## Limites/' "$D/REPORT.md"
  expect_fail report "secoes fora de ordem reprovam" "secao fora de ordem"
  st_report || return
  sed -i '/^## Checklist manual$/,$d' "$D/REPORT.md"
  expect_fail report "secao ausente reprova" 'falta a secao "## Checklist manual"'
  st_report || return
  sed -i '/^O sandbox nao prova/d' "$D/REPORT.md"
  expect_fail report "secao de prosa vazia reprova" 'secao "## Limites" vazia'
  st_report || return
  sed -i 's/^## Resumo$/## Resumo\n\n## Resumo/' "$D/REPORT.md"
  expect_fail report "secao duplicada reprova" "secao duplicada: ## Resumo"
}

# Dependências: secao propria; sem o item de advisories no SURFACE.md a secao
# diz que a auditoria nao rodou; com o item, cita o ID atual dele.
DEP_ITEM='Advisories conhecidos nas dependências — saída de `.spec/security/deps-audit.sh` em `.spec/security/audit/deps/`'
CK_GDEP=$(ck "G|$DEP_ITEM")
FK_GDEP="$CK_GDEP/A03"
T4="Dependências com advisory alcançável"

DEPS_TABLE="G03 — 1 de 2 advisories alcançáveis. Rodaram: tool-a (exit 1). Faltou: tool-b (\`tool-b.missing\`).

| Advisory | Pacote@versão | Alcance | Motivo | Causa raiz |
|---|---|---|---|---|
| GHSA-aaaa-bbbb-cccc | template-lib@3.5.1 | alcançável | pagina publica renderiza entrada do cliente com a funcao vulneravel | RC04 |
| GHSA-dddd-eeee-ffff | admin-panel@3.2.0 | não-alcançável | painel nao exposto | - |"

RC_DEP="
### RC04: $T4 (severity: low)
- Achados: $FK_GDEP
- Confiança: suspect
- OWASP: A03
- Causa: template-lib@3.5.1 com GHSA-aaaa-bbbb-cccc
- Impacto: execucao de codigo na renderizacao, se alcancavel
- Exploração: guest, payload no campo renderizado pela pagina publica
- Correção sugerida: atualizar template-lib para a primeira versao corrigida
"

# fase 7 [G] A03 com o item de advisories (opcional: results com o veredito)
add_deps_item() { # dir [veredito]
  local dir="$1" v="${2:-}"
  printf '\n## Phase 7: [G] Dependencies and supply chain (tier: global)\n\nOWASP: A03\n- [ ] G03 — %s\n      Onde: `.spec/security/audit/deps/`, `app.lock`\n' "$DEP_ITEM" >> "$dir/SURFACE.md"
  if [ -n "$v" ]; then
    tabs G03 "$v" - "advisory alcancavel sem PoC" "$CK_GDEP" A03 "$([ "$v" = CLEAN ] && echo - || echo low)" 7777777777777777 - > "$dir/audit/results/phase-07.tsv"
  fi
}

case_report_deps_sections() {
  st_report || return
  sed -i '/^## Dependências$/,/^## Decisões herdadas$/{/^## Decisões herdadas$/!d}' "$D/REPORT.md"
  expect_fail report "sem ## Dependências reprova" 'falta a secao "## Dependências"'
  st_report || return
  sed -i '/^Auditoria de dependências não executada\.$/d' "$D/REPORT.md"
  expect_fail report "## Dependências vazia reprova" 'secao "## Dependências" vazia'
  st_report || return
  # Dependências depois de Decisões herdadas
  sed -i '/^## Dependências$/,/^## Decisões herdadas$/{/^## Decisões herdadas$/!d}' "$D/REPORT.md"
  sed -i "s/^## Resolvidos\$/## Dependências\n\n$DEPS_NONE\n\n## Resolvidos/" "$D/REPORT.md"
  expect_fail report "## Dependências fora de ordem reprova" "secao fora de ordem: ## Dependências (ordem: Resumo, Causas raiz, Dependências, Decisões herdadas"
}

case_report_deps_absent() {
  st_report || return
  expect_pass report "sem item de advisories + frase de nao executada passa"
  write_report "$D" "Nada a declarar."
  expect_fail report "sem item de advisories e sem a frase reprova" 'a secao deve dizer "Auditoria de dependências não executada."'
  st_collect || return
  rm -f "$D/SURFACE.md"; write_report "$D" "Nada a declarar."
  expect_pass report "sem SURFACE.md legivel: so exige a secao nao vazia"
}

case_report_deps_item() {
  fresh; add_deps_item "$D"
  setup collect || return
  write_report "$D" "$DEPS_TABLE"
  expect_pass report "item de advisories citado pelo ID + tabela passa"
  write_report "$D" "$DEPS_NONE"
  expect_fail report "item presente e ID nao citado reprova" "Dependências: nao cita G03 (item de advisories do SURFACE.md)"
  write_report "$D" "${DEPS_TABLE//G03 —/G030 —}"
  expect_fail report "G030 nao conta como citacao de G03" "Dependências: nao cita G03"
  write_report "$D" "${DEPS_TABLE//| Pacote@versão |/| Pacote |}"
  expect_fail report "cabecalho da tabela de advisories fora do formato reprova" "Dependências: cabecalho da tabela deve ser"
}

case_report_deps_flow() {
  fresh; add_deps_item "$D" SUSPECT
  setup collect || return
  expect_state "$FK_GDEP" new "achado do item de advisories entra no inventory (fluxo normal)"
  write_report "$D" "$DEPS_TABLE"
  expect_fail report "achado de advisories fora de causa raiz reprova" "$FK_GDEP (new) nao aparece em nenhum"
  write_report "$D" "$DEPS_TABLE" "$RC_DEP"
  expect_pass report "achado de advisories em RC proprio passa" "SUMMARY rcs=4 "
  fresh; add_deps_item "$D" CLEAN
  setup collect || return
  write_report "$D" "${DEPS_TABLE//alcançável |/não-alcançável |}"
  expect_pass report "item de advisories CLEAN: so a secao, sem causa raiz"
}

# ---------------------------------------------------------------------------
# decisions
# ---------------------------------------------------------------------------

case_decisions_valid() {
  st_report || return
  write_answers "$D"
  cp "$D/triage/answers.tsv" "$TMP/answers.orig"
  expect_pass decisions "decisions valido grava DECISIONS.tsv" "SUMMARY decided=3 fix=2 accept=0 false_positive=1 investigate=0 resolved=1 errors=0"
  {
    printf '# fkey\tdecision\treason\tdecided_at\tdeps_hash\tverdict_at_decision\trc\tstatus\n'
    tabs "$FK_E001" accept "risco aceito: token expira em 60 min" 2026-11-01 "$DEP2" SUSPECT "RC02 Reset de senha" open
    tabs "$FK_E003" fix - 2026-11-01 "$DEP3" REJECTED "RC03 Leitura de pedidos" open
    tabs "$FK_E004" false-positive "middleware cobre" "$TODAY" "$DEP3" CONFIRMED "RC01 $T1" open
    tabs "$FK_F01" fix - 2026-11-01 "$DEP4" CONFIRMED "RC04 Logout" resolved
    tabs "$FK_ORPH" fix - 2026-11-01 "$DEP1" CONFIRMED "RC09 Antigo" open
    tabs "$FK_G02" fix - "$TODAY" "$DEP1" CONFIRMED "RC02 $T2" open
    tabs "$FK_E002" fix corrigir "$TODAY" "$DEP2" CONFIRMED "RC01 $T1" open
  } > "$TMP/decisions.want"
  if cmp -s "$D/DECISIONS.tsv" "$TMP/decisions.want"; then ok "DECISIONS.tsv: upsert, resolved, intocadas iguais, novas no fim (ordem do inventory)"; else bad "DECISIONS.tsv difere do esperado"; diff "$TMP/decisions.want" "$D/DECISIONS.tsv" | sed 's/^/        /'; fi
  cp "$D/DECISIONS.tsv" "$TMP/decisions.1"
  setup decisions || return
  if cmp -s "$D/DECISIONS.tsv" "$TMP/decisions.1"; then ok "decisions idempotente (2x = mesmo arquivo)"; else bad "decisions 2x mudou o arquivo"; diff "$TMP/decisions.1" "$D/DECISIONS.tsv" | sed 's/^/        /'; fi
  if cmp -s "$D/triage/answers.tsv" "$TMP/answers.orig"; then ok "answers.tsv nao e alterado"; else bad "answers.tsv foi alterado"; fi
  if [ -z "$(find "$D" -name '.*' ! -name . -print -quit)" ]; then ok "escrita atomica nao deixa temporario"; else bad "temporario sobrou"; find "$D" -name '.*'; fi
  setup collect || return
  expect_state "$FK_G02" pending-fix "depois do decisions: fix vira pending-fix no proximo collect"
  expect_state "$FK_E004" carried "depois do decisions: false-positive vira carried"
}

case_decisions_reject() {
  st_report || return
  write_answers "$D"; sed -i "\|^$FK_E004\t|d" "$D/triage/answers.tsv"
  cp "$D/DECISIONS.tsv" "$TMP/dec.before"
  expect_fail decisions "falta decisao para new|revalidate reprova" "falta decisao para $FK_E004 (revalidate)"
  if cmp -s "$D/DECISIONS.tsv" "$TMP/dec.before"; then ok "erro no answers nao grava DECISIONS.tsv"; else bad "DECISIONS.tsv mudou apesar do erro"; fi
  write_answers "$D"; printf 'ffffffffffffffff/A01\tfix\t\n' >> "$D/triage/answers.tsv"
  expect_fail decisions "fkey desconhecido reprova" "fkey desconhecido ffffffffffffffff/A01"
  write_answers "$D"; printf '%s\tfix\t\n' "$FK_F01" >> "$D/triage/answers.tsv"
  expect_fail decisions "fkey resolved reprova" "$FK_F01 esta resolved"
  write_answers "$D"; printf '%s\tfix\tde novo\n' "$FK_G02" >> "$D/triage/answers.tsv"
  expect_fail decisions "fkey duplicado reprova" "$FK_G02 duplicado (ja na linha 1)"
  write_answers "$D"; sed -i "s|^$FK_G02\tfix\t|$FK_G02\twontfix\t|" "$D/triage/answers.tsv"
  expect_fail decisions "decisao fora do vocabulario reprova" 'decision fora do vocabulario "wontfix"'
  write_answers "$D"; sed -i "s|^$FK_E004\tfalse-positive\t.*|$FK_E004\tfalse-positive\t|" "$D/triage/answers.tsv"
  expect_fail decisions "false-positive sem motivo reprova" "false-positive exige motivo"
  write_answers "$D"; sed -i "s|^$FK_E004\tfalse-positive\t.*|$FK_E004\taccept\t-|" "$D/triage/answers.tsv"
  expect_fail decisions "accept com motivo \"-\" reprova" "accept exige motivo"
  write_answers "$D"; printf 'lixo\n' >> "$D/triage/answers.tsv"
  expect_fail decisions "linha sem TAB reprova" "answers.tsv:4: esperado <fkey><TAB><decision><TAB><reason>"
  write_answers "$D"; sed -i 's/^- Confiança: rejected$/- Confiança: suspect/' "$D/REPORT.md"
  expect_fail decisions "REPORT.md vermelho bloqueia decisions" "ERRO: REPORT.md: RC03: Confiança"
  if cmp -s "$D/DECISIONS.tsv" "$TMP/dec.before"; then ok "REPORT vermelho nao grava DECISIONS.tsv"; else bad "DECISIONS.tsv mudou com REPORT vermelho"; fi
}

case_decisions_redecide() {
  st_report || return
  write_answers "$D"
  printf '%s\taccept\trevisto: token de 15 min\n' "$FK_E001" >> "$D/triage/answers.tsv"
  printf '%s\taccept\tbaixo risco\n' "$FK_E003" >> "$D/triage/answers.tsv"
  expect_pass decisions "re-decisao de carried e pending-fix aceita" "decided=5 fix=2 accept=2 false_positive=1"
  if grep -qxF -- "$(tabs "$FK_E001" accept "revisto: token de 15 min" "$TODAY" "$DEP2" SUSPECT "RC02 Reset de senha" open)" "$D/DECISIONS.tsv"; then ok "carried re-decidido: motivo/data novos, rc anterior mantido"; else bad "linha de E001 re-decidida difere"; cat "$D/DECISIONS.tsv"; fi
  st_report || return
  write_answers "$D"
  printf '%s\tfix\t\n' "$FK_E001" >> "$D/triage/answers.tsv"
  expect_fail decisions "fix para achado sem RC no REPORT (carried) reprova" "$FK_E001 (carried) nao esta em nenhum RC do REPORT.md"
}

# ---------------------------------------------------------------------------
# gate do fixes
# ---------------------------------------------------------------------------

case_fixes_valid() {
  st_fixes || return
  expect_pass fixes "FIXES.md valido passa" "SUMMARY phases=3 fkeys=3 errors=0"
  expect_out "fix/open fora do inventario vira aviso" "$FK_ORPH: fix/open fora do inventario atual"
}

case_fixes_stamp() {
  st_fixes || return
  sed -i '2s/decisions:sha256:[0-9a-f]*/decisions:sha256:0000000000000000/' "$D/FIXES.md"
  expect_fail fixes "carimbo errado reprova" "nao confere com o DECISIONS.tsv atual"
  st_fixes || return
  sed -i '1s/.*/# Correcoes/' "$D/FIXES.md"
  expect_fail fixes "linha 1 fora do formato reprova" 'linha 1 deve ser "# Fixes: <projeto>"'
}

case_fixes_membership() {
  st_fixes || return
  write_fixes "$D" "RC01 RC02"
  expect_fail fixes "fkey de F ausente reprova" "$FK_E003 (fix aberto, RC03) nao aparece"
  st_fixes || return
  sed -i "s|^Achados: $FK_E002$|Achados: $FK_E002, $FK_E004|" "$D/FIXES.md"
  expect_fail fixes "fkey fora de F reprova" "$FK_E004 fora do conjunto F"
  st_fixes || return
  sed -i "s|^Achados: $FK_E002$|Achados: $FK_E002, $FK_G02|" "$D/FIXES.md"
  expect_fail fixes "fkey em duas fases reprova" "Achados: $FK_G02 ja aparece em Phase 1"
  st_fixes || return
  # troca os Achados das fases 2 (RC02) e 3 (RC03)
  awk -v a="$FK_G02" -v b="$FK_E003" '/^Achados: /{ n++; if (n == 2) $0 = "Achados: " b; else if (n == 3) $0 = "Achados: " a } { print }' "$D/FIXES.md" > "$TMP/fx" && mv "$TMP/fx" "$D/FIXES.md"
  expect_fail fixes "fkey na fase de outro RC reprova" "Phase 2: $FK_E003 pertence a RC03 no REPORT.md, nao a RC02"
  st_fixes || return
  sed -i '/^Achados: /d' "$D/FIXES.md"
  expect_fail fixes "fase sem linha Achados reprova" 'Phase 1: falta a linha "Achados: <fkey>, <fkey>"'
}

case_fixes_phases() {
  st_fixes || return
  sed -i "s|^## Phase 2: RC02 — $T2 (severity: high)$|## Phase 2: RC02 — Outro titulo (severity: high)|" "$D/FIXES.md"
  expect_fail fixes "titulo diferente do REPORT reprova" "Phase 2: titulo deve ser \"RC02 — $T2 (severity: high)\""
  st_fixes || return
  sed -i 's/^\(## Phase 2: RC02 — .*\)(severity: high)$/\1(severity: medium)/' "$D/FIXES.md"
  expect_fail fixes "severity diferente do REPORT reprova" "Phase 2: titulo deve ser"
  st_fixes || return
  sed -i "s|^## Phase 3: RC03 — $T3 (severity: low)$|## Phase 3: RC02 — $T2 (severity: high)|" "$D/FIXES.md"
  expect_fail fixes "duas fases para o mesmo RC reprova" "Phase 3: RC02 ja tem a fase Phase 2"
  st_fixes || return
  sed -i 's/^## Phase 3: /## Phase 4: /' "$D/FIXES.md"
  expect_fail fixes "numeracao com buraco reprova" "Phase 4: numeracao deve ser 1, 2, 3... sem buraco (esperado 3)"
  st_fixes || return
  write_fixes "$D" "RC02 RC01 RC03"
  expect_fail fixes "fases fora da ordem de severidade reprovam" "Phase 2: fora da ordem de severidade"
  st_fixes || return
  sed -i 's/^## Phase 2: /## Notas\n\n## Phase 2: /' "$D/FIXES.md"
  expect_fail fixes "heading ## extra reprova" "heading de nivel 2 nao permitido: ## Notas"
  st_fixes || return
  sed -i 's/^## Phase 2: /## Phase 2 - /' "$D/FIXES.md"
  expect_fail fixes "## Phase fora do formato reprova" 'heading fora do formato "## Phase N: <titulo>"'
  st_fixes || return
  sed -i "s/^## Phase 1: RC01 — .*/## Phase 1: $T1/" "$D/FIXES.md"
  expect_fail fixes "titulo de fase sem RC reprova" "Phase 1: titulo fora do formato"
}

case_fixes_tasks() {
  st_fixes || return
  sed -i '0,/Teste de regressão — `tests\/security\/RC01_test.ext`/s//Teste — `tests\/security\/RC01_test.ext`/' "$D/FIXES.md"
  expect_fail fixes "primeira task que nao e regressao reprova" "Phase 1: a primeira task deve ser"
  st_fixes || return
  sed -i '0,/  - \*\*Arquivos:\*\* `src\/fix_RC02.ext`/s///' "$D/FIXES.md"
  expect_fail fixes "task sem **Arquivos:** reprova" "Phase 2: task 2 sem linha"
  st_fixes || return
  sed -i 's|  - \*\*Arquivos:\*\* `tests/security/RC03_test.ext`|  - **Arquivos:** tests/security/RC03_test.ext|' "$D/FIXES.md"
  expect_fail fixes "**Arquivos:** sem caminho entre crases reprova" "Phase 3: task 1 sem linha"
  st_fixes || return
  sed -i 's/\*\*Task:\*\* Correção — causa raiz de RC02/**Task:** Ajuste — causa raiz de RC02/' "$D/FIXES.md"
  expect_fail fixes "fase sem task de correcao reprova" "Phase 2: nenhuma task de correcao"
  st_fixes || return
  sed -i 's|PoC `.spec/security/audit/poc/E002.sh`|PoC do REPORT|' "$D/FIXES.md"
  expect_fail fixes "regressao sem citar o PoC reprova" "Phase 1: nenhum cenário de teste de regressão cita o PoC audit/poc/E002.sh"
  st_fixes || return
  sed -i '0,/^    - ator legítimo faz o mesmo pedido → resultado normal (controle)$/s//&\n    - [ ] subtarefa/' "$D/FIXES.md"
  expect_fail fixes "checkbox aninhado (vira task no ralph) reprova" "task fora do formato"
  st_fixes || return
  sed -i '0,/^- \[ \] \*\*Task:\*\* Correção/s//- [x] **Task:** Correção/' "$D/FIXES.md"
  expect_fail fixes "task ja marcada reprova" "task fora do formato"
}

# Cenarios: o verificador do ralph julga a task de teste item a item quando ela
# traz a lista "<situacao> → <resultado>"; sem a lista, ele inventa a dele.
case_fixes_scenarios() {
  local i
  st_fixes || return
  sed -i '0,/^  - \*\*Cenários:\*\*$/s//  - **Acceptance criteria:**/' "$D/FIXES.md"
  expect_fail fixes "teste de regressão sem **Cenários:** reprova" 'Phase 1: task 1 (teste de regressão) sem a lista'
  st_fixes || return
  sed -i '0,/^    - ator legítimo faz o mesmo pedido → resultado normal (controle)$/{//d}' "$D/FIXES.md"
  sed -i '0,/^    - atacante envia `POST \/login` (PoC `.spec\/security\/audit\/poc\/E002.sh`) → recusa, estado inalterado$/{//d}' "$D/FIXES.md"
  expect_fail fixes "**Cenários:** vazio reprova" 'Phase 1: task 1 (teste de regressão) sem nenhum cenário'
  st_fixes || return
  sed -i '0,/^    - ator legítimo faz o mesmo pedido → resultado normal (controle)$/s//    - ator legítimo faz o mesmo pedido e recebe o resultado normal/' "$D/FIXES.md"
  expect_fail fixes "cenário sem → reprova" 'Phase 1: task 1 cenário fora do formato'
  st_fixes || return
  for i in 1 2 3 4 5 6; do
    sed -i "0,/^    - ator legítimo faz o mesmo pedido → resultado normal (controle)\$/s//&\n    - variante $i do pedido → recusa/" "$D/FIXES.md"
  done
  expect_pass fixes "8 cenários numa task passam"
  sed -i "0,/^    - variante 6 do pedido → recusa\$/s//&\n    - variante 7 do pedido → recusa/" "$D/FIXES.md"
  expect_fail fixes "9 cenários numa task reprovam" 'Phase 1: task 1 (teste de regressão) com 9 cenários'
  # PoC citado num segundo teste de regressao (outro arquivo) vale.
  st_fixes || return
  sed -i 's|^    - atacante envia `POST /login` (PoC `.spec/security/audit/poc/E002.sh`) → recusa, estado inalterado$|    - atacante repete o pedido do REPORT → recusa, estado inalterado|' "$D/FIXES.md"
  sed -i '0,/^- \[ \] \*\*Task:\*\* Correção — causa raiz de RC01$/s//- [ ] **Task:** Teste de regressão — `tests\/security\/RC01_b_test.ext` (arquivo novo) cobre estes cenários, um caso de teste cada:\n  - **Arquivos:** `tests\/security\/RC01_b_test.ext`\n  - **Cenários:**\n    - atacante envia `POST \/login` (PoC `.spec\/security\/audit\/poc\/E002.sh`) → recusa\n&/' "$D/FIXES.md"
  expect_pass fixes "PoC citado num segundo teste de regressão passa"
  # ... mas citado so numa task de correcao, nao.
  st_fixes || return
  sed -i 's|^    - atacante envia `POST /login` (PoC `.spec/security/audit/poc/E002.sh`) → recusa, estado inalterado$|    - atacante repete o pedido do REPORT → recusa, estado inalterado|' "$D/FIXES.md"
  sed -i '0,/^    - o controle de RC01 fica num ponto compartilhado, antes do handler$/s//&\n    - o pedido do PoC `.spec\/security\/audit\/poc\/E002.sh` é recusado/' "$D/FIXES.md"
  expect_fail fixes "PoC citado só na correção reprova" "Phase 1: nenhum cenário de teste de regressão cita o PoC audit/poc/E002.sh"
  # Cenario do PoC: "<ator> envia `<entrada>` <input> (PoC `<caminho>`) → ...".
  # Item E: a entrada do SURFACE.md, com ou sem o prefixo do tipo.
  local poc='(PoC `.spec\/security\/audit\/poc\/E002.sh`)'
  local base="    - atacante envia \`POST \\/login\` $poc → "
  local e002='Phase 1: task 1 cenário do PoC audit/poc/E002.sh sem a entrada de E002 entre crases, "`POST /login`"'
  local tail='Phase 1: task 1 cenário do PoC audit/poc/E002.sh sem o PoC no fim da situação'
  st_fixes || return
  sed -i "s|^$base|    - atacante envia \`http POST \\/login\` $poc → |" "$D/FIXES.md"
  expect_pass fixes "cenário do PoC com a entrada completa do SURFACE.md passa"
  st_fixes || return
  sed -i "s|^$base|    - atacante envia \`POST \\/login\` com \`email\` em array $poc → |" "$D/FIXES.md"
  expect_pass fixes "cenário do PoC com o input do ataque entre a entrada e o PoC passa"
  st_fixes || return
  sed -i "s|^$base|    - atacante repete o pedido $poc → |" "$D/FIXES.md"
  expect_fail fixes "cenário do PoC de item E sem a entrada reprova" "$e002"
  st_fixes || return
  sed -i "s|^$base|    - atacante envia \`POST \\/rota\` $poc → |" "$D/FIXES.md"
  expect_fail fixes "cenário do PoC com outra entrada reprova" "$e002"
  st_fixes || return
  sed -i "s|^$base|    - atacante envia \`POST \\/login\` $poc com um registro ativo → |" "$D/FIXES.md"
  expect_fail fixes "cenário com texto depois do PoC reprova" "$tail"
  st_fixes || return
  sed -i "s|^$base|    - atacante envia \`POST \\/login\` do PoC \`.spec\\/security\\/audit\\/poc\\/E002.sh\` → |" "$D/FIXES.md"
  expect_fail fixes "PoC citado sem \"(PoC ...)\" reprova" "$tail"
  # Item G (sem entrada no SURFACE.md): so o PoC no fim.
  local gpoc='(PoC `.spec\/security\/audit\/poc\/G02.sh`)'
  st_fixes || return
  sed -i "s|^    - atacante repete o pedido $gpoc → |    - atacante repete o pedido $gpoc e mais → |" "$D/FIXES.md"
  expect_fail fixes "item G: texto depois do PoC reprova" 'Phase 2: task 1 cenário do PoC audit/poc/G02.sh sem o PoC no fim da situação'
  # Do lado do resultado o PoC pode aparecer: a regra vale so para a situacao.
  st_fixes || return
  sed -i "s|^$base""recusa, estado inalterado\$|$base""recusa, como descreve o \`.spec\\/security\\/audit\\/poc\\/E002.sh\` com detalhe|" "$D/FIXES.md"
  expect_pass fixes "PoC citado de novo no resultado não conta como texto na situação"
}

# Forma das tasks: a linha do teste e os sub-itens sao os do agent. Num run
# real, uma engine moveu o PoC para um sub-item inventado ("referencia
# historica") e escreveu cenarios abstratos que nao repetiam o pedido.
case_fixes_shape() {
  local reg='- \[ \] \*\*Task:\*\* Teste de regressão — `tests\/security\/RC01_test.ext`'
  st_fixes || return
  sed -i 's|^    - atacante envia `POST /login` (PoC `.spec/security/audit/poc/E002.sh`) → |    - atacante repete o pedido do REPORT → |' "$D/FIXES.md"
  sed -i '0,/^  - \*\*Ordem:\*\* .*$/s//& (`.spec\/security\/audit\/poc\/E002.sh`)/' "$D/FIXES.md"
  expect_fail fixes "PoC citado na task de teste, mas fora dos cenários, reprova" "Phase 1: nenhum cenário de teste de regressão cita o PoC audit/poc/E002.sh"
  st_fixes || return
  sed -i '0,/^  - \*\*Cenários:\*\*$/s//  - **Referência histórica:** `.spec\/security\/audit\/poc\/E002.sh`\n&/' "$D/FIXES.md"
  expect_fail fixes "sub-item inventado no teste de regressão reprova" "Phase 1: task 1 com sub-item fora do formato (teste de regressão"
  st_fixes || return
  sed -i '0,/^  - \*\*Acceptance criteria:\*\*$/s//  - **Notas:** use o helper existente\n&/' "$D/FIXES.md"
  expect_fail fixes "sub-item inventado na correção reprova" "Phase 1: task 2 com sub-item fora do formato (correção"
  st_fixes || return
  sed -i '0,/^  - \*\*Acceptance criteria:\*\*$/s//  - **Cenários:**/' "$D/FIXES.md"
  expect_fail fixes "**Cenários:** numa task de correção reprova" "Phase 1: task 2 com sub-item fora do formato (correção"
  st_fixes || return
  sed -i "0,/^$reg (arquivo novo)/s//$reg (arquivo existente)/" "$D/FIXES.md"
  expect_fail fixes "arquivo existente sem a cláusula de só acrescentar reprova" "Phase 1: task 1 (teste de regressão) fora do formato"
  st_fixes || return
  sed -i "0,/^$reg (arquivo novo)/s//$reg (arquivo existente — acrescente casos; não reescreva o arquivo nem apague casos)/" "$D/FIXES.md"
  expect_pass fixes "arquivo existente com a cláusula de só acrescentar passa"
  st_fixes || return
  sed -i "0,/^$reg (arquivo novo)/s//$reg e \`tests\/security\/RC01_b_test.ext\` (arquivo novo)/" "$D/FIXES.md"
  expect_fail fixes "dois arquivos numa task de teste reprovam" "Phase 1: task 1 (teste de regressão) fora do formato"
}

# **Read first:** — o ralph recorta do REPORT.md a secao citada; sem a linha
# (ou citando outro heading) a sessao de correcao fica sem a causa raiz.
case_fixes_read_first() {
  st_fixes || return
  sed -i '/^\*\*Read first:\*\* .*`RC02: /d' "$D/FIXES.md"
  expect_fail fixes "fase sem **Read first:** reprova" 'Phase 2: falta a linha "**Read first:**"'
  st_fixes || return
  sed -i "s|\`RC02: $T2 (severity: high)\`|\`RC03: $T3 (severity: low)\`|" "$D/FIXES.md"
  expect_fail fixes "**Read first:** citando o heading de outro RC reprova" "Phase 2: \"**Read first:**\" deve citar \`RC02: $T2 (severity: high)\`"
  st_fixes || return
  sed -i "s|\`RC02: $T2 (severity: high)\`|RC02: $T2 (severity: high)|" "$D/FIXES.md"
  expect_fail fixes "heading sem crases no **Read first:** reprova" "Phase 2: \"**Read first:**\" deve citar"
  st_fixes || return
  sed -i '/^\*\*Read first:\*\* .*`RC02: /{h;d};/^- \[ \] \*\*Task:\*\* Correção — causa raiz de RC02/{G}' "$D/FIXES.md"
  expect_fail fixes "**Read first:** depois de uma task reprova" 'Phase 2: "**Read first:**" depois de uma task'
  st_fixes || return
  sed -i '/^\*\*Read first:\*\* .*`RC02: /p' "$D/FIXES.md"
  expect_fail fixes "duas linhas **Read first:** reprovam" 'Phase 2: mais de uma linha "**Read first:**"'
  st_fixes || return
  sed -i "s|^\\*\\*Read first:\\*\\* \`REPORT.md\` \`RC02: |**Read first:** \`REPORT.md\`\n\`RC02: |" "$D/FIXES.md"
  expect_pass fixes "**Read first:** em paragrafo de duas linhas passa"
}

# O mesmo **Read first:** que o gate exige e o que o ralph le: a sessao de
# correcao recebe a secao da causa raiz e so ela.
case_fixes_ralph_context() {
  local doc
  for doc in '`REPORT.md`' '`.spec/security/REPORT.md`'; do
    READ_FIRST_DOC="$doc"
    st_fixes || return
    setup fixes || return
    awk '/^## Phase 2: /{f=1} /^## Phase 3: /{f=0} f' "$D/FIXES.md" > "$TMP/phase-2.md"
    local got
    got=$(
      # shellcheck disable=SC1091
      . "$LIB/phase-context.sh"
      phase_context "$TMP/phase-2.md" "$D" "$D/FIXES.md"
    )
    if printf '%s\n' "$got" | grep -qxF "### RC02: $T2 (severity: high)" \
      && printf '%s\n' "$got" | grep -qxF -- "- Causa: nenhum throttle na rota de login" \
      && ! printf '%s\n' "$got" | grep -qF "### RC01: " \
      && ! printf '%s\n' "$got" | grep -qF "### RC03: "; then
      ok "ralph recorta do REPORT.md so a secao do RC da fase ($doc)"
    else
      bad "recorte do ralph para a fase 2 ($doc):"; printf '%s\n' "$got" | sed 's/^/        /'
    fi
  done
  READ_FIRST_DOC='`REPORT.md`'
}

case_fixes_presence() {
  st_report || return
  {
    printf '%s\taccept\tbaixo risco\n' "$FK_G02"
    printf '%s\tinvestigate\t\n' "$FK_E002"
    printf '%s\tfalse-positive\tmiddleware cobre\n' "$FK_E004"
    printf '%s\taccept\tbaixo risco\n' "$FK_E003"
  } > "$D/triage/answers.tsv"
  setup decisions || return
  write_fixes "$D"
  expect_fail fixes "sem fix aberto, FIXES.md presente reprova" "FIXES.md nao deve existir"
  rm -f "$D/FIXES.md"
  expect_pass fixes "sem fix aberto e sem FIXES.md passa" "SUMMARY phases=0 fkeys=0 errors=0"
  st_decisions || return
  expect_pre fixes "fix aberto sem FIXES.md: exit 2" "FIXES.md nao existe (3 achado(s) com fix aberto)"
  st_fixes || return
  sed -i 's/^- Confiança: rejected$/- Confiança: suspect/' "$D/REPORT.md"
  expect_fail fixes "REPORT.md vermelho bloqueia fixes" "ERRO: REPORT.md: RC03"
}

# ---------------------------------------------------------------------------
# Escopo de escrita e paridade com o ralph --audit
# ---------------------------------------------------------------------------

snap() { (cd "$TMP/case" && find . \( -path ./.spec/security/triage -o -path ./.spec/security/DECISIONS.tsv \) -prune -o -type f -print | LC_ALL=C sort | while IFS= read -r f; do sha256sum "$f"; done); }

case_write_scope() {
  fresh
  snap > "$TMP/snap.before"
  setup collect || return
  write_report "$D"; snap > "$TMP/snap.before"
  setup report || return
  write_answers "$D"; snap > "$TMP/snap.before"
  setup decisions || return
  write_fixes "$D"; snap > "$TMP/snap.before"
  setup fixes || return
  snap > "$TMP/snap.after"
  if cmp -s "$TMP/snap.before" "$TMP/snap.after"; then ok "nenhum modo escreve fora de triage/ e DECISIONS.tsv"; else bad "arquivo fora do escopo mudou"; diff "$TMP/snap.before" "$TMP/snap.after" | sed 's/^/        /'; fi
  if [ "$(ls -A "$D/triage" | tr '\n' ' ')" = "answers.tsv inventory.tsv " ]; then ok "triage/ so tem inventory.tsv e answers.tsv"; else bad "triage/: $(ls -A "$D/triage" | tr '\n' ' ')"; fi
  if grep -qE '\.env\b' "$CHECK"; then bad "o script referencia .env"; else ok "o script nao referencia .env"; fi
}

# A ckey gravada pelo ralph --audit nos results tem de ser a mesma que o
# collect recalcula, inclusive em itens fora do formato comum. Compara as duas
# implementacoes de verdade (nao so os vetores).
ralph_ckeys() {
  bash -c 'lib="$1"; d="$2"; set --
    for l in security-preflight security-prompts security-gates security-store; do . "$lib/$l.sh" || exit 1; done
    cd "$d" && sec_index_surface SURFACE.md || exit 1
    for n in "${SX_NUMS[@]}"; do for i in ${SX_IDS[$n]}; do printf "%s\t%s\t%s\n" "$n" "$i" "${SX_CK[$n:$i]}"; done; done' _ "$LIB" "$1"
}

# results todos CLEAN, com as ckeys que o ralph calculou
write_clean_results() {
  local dir="$1" n id ckey
  rm -rf "$dir/audit/results"; mkdir -p "$dir/audit/results"
  while IFS=$'\t' read -r n id ckey; do
    tabs "$id" CLEAN - "ok" "$ckey" - - 0000000000000000 - >> "$dir/audit/results/$(printf 'phase-%02d' "$n").tsv"
  done
}

case_ralph_parity() {
  fresh; rm -f "$D/DECISIONS.tsv"
  {
    printf '# Surface: paridade\n\n## Reconciliação\n\n'
    printf '## Phase 1: [G] Global (tier: global)\n\n'
    printf -- '- [ ] G01 —sem espaco depois do travessao\n      Onde: `a.ext:1`\n'
    printf -- '- [ ] G02 —   texto\tcom   espacos  \n'
    printf -- '- [ ] G03 — repetido\n- [ ] G04 — repetido\n\n'
    printf '## Phase 2: [A] Acesso (tier: high)\n\n'
    printf -- '- [ ] E001 — http GET /sem-crase\n      Tags: takes-id\n'
    printf -- '- [ ] E002 — `` vazio e depois `http GET /x`\n      Tags: unauth\n'
    printf -- '- [ ] E003 — `http GET /orders/{id}` → `src/x.ext:1`\n'
    printf -- '- [ ] E004 —  `http GET /orders/{id}` repetido\n\n'
    printf '## Phase 3: [F] Fluxo (tier: high)\n\n'
    printf -- '- [ ] F01 — Fluxo   \342\232\241 com unicode\n'
    printf -- '  - [x] F02 — recuado e marcado\n'
  } > "$D/SURFACE.md"
  local keys
  keys=$(ralph_ckeys "$D")
  if [ "$(printf '%s\n' "$keys" | grep -c .)" -ne 10 ]; then bad "paridade: ralph nao indexou os 10 itens"; printf '%s\n' "$keys" | sed 's/^/        /'; return; fi
  if [ "$(printf '%s\n' "$keys" | cut -f3 | sort -u | wc -l)" -eq 10 ]; then ok "paridade: 10 ckeys distintas no ralph (repeticoes com #k)"; else bad "paridade: ckey repetida no ralph"; fi
  printf '%s\n' "$keys" | write_clean_results "$D"
  expect_pass collect "paridade com o ralph --audit: itens fora do formato comum dao a mesma ckey" "SUMMARY phases=3 audited=3 stale=0 missing=0"
}

CASES=(
  cli_usage preconditions
  ckey_vectors ckey_whitespace ckey_e_key_only ckey_renumber ckey_duplicate
  states state_fp_carried state_fix_changed state_investigate state_resolved_owasp
  state_reopened owasp_normalized stale_missing inventory_format collect_bad_decisions
  report_valid report_stamp report_membership report_rc_rules report_fields
  report_inherited_resolved report_sections
  report_deps_sections report_deps_absent report_deps_item report_deps_flow
  decisions_valid decisions_reject decisions_redecide
  fixes_valid fixes_stamp fixes_membership fixes_phases fixes_tasks fixes_scenarios fixes_shape
  fixes_read_first fixes_ralph_context fixes_presence
  write_scope ralph_parity
)

run_suite() {
  local c
  for c in "${CASES[@]}"; do
    [ -n "$ONLY" ] && [ "$ONLY" != "$c" ] && continue
    "case_$c"
  done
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
  echo -e "${YELLOW}== awk: $impl${NC}"
  run_suite
  RAN=$((RAN + 1))
done

PATH="$ORIG_PATH"

if [ "$RAN" -eq 0 ]; then
  echo -e "${YELLOW}== awk: default do sistema${NC}"
  run_suite
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo -e "${GREEN}OK: $PASS asserts verdes.${NC}"
else
  echo -e "${RED}FALHA: $FAIL de $((PASS + FAIL)) asserts.${NC}"
fi
[ "$FAIL" -eq 0 ]
