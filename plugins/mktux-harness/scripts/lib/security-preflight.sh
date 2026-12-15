# shellcheck shell=bash
#
# security-preflight.sh — modo auditoria do ralph (`ralph --audit`): estado
# global e preflight. Sourced pelo ralph.sh; as funcoes leem as globais dele.
#
# Portado do bc-harness (MIT © Beer and Code), commit fa9c123.
#
# Tudo da auditoria mora sob .spec/security/ (fora do git, via info/exclude).
# Preflight: sandbox aprovado (hash dos arquivos de sandbox/ igual ao do
# APPROVED), de pe (health; senao o ralph roda o `up` do proprio sandbox) e a
# auditoria de dependencias rodada uma vez, no host.

SEC_DIR=".spec/security"
SANDBOX_DIR="$SEC_DIR/sandbox"
SANDBOX_SH="$SANDBOX_DIR/sandbox.sh"
AUDIT_DIR="$SEC_DIR/audit"
POC_TIMEOUT="${RALPH_POC_TIMEOUT:-180}"
SANDBOX_UP_TIMEOUT="${RALPH_SANDBOX_UP_TIMEOUT:-1800}"
# Re-auditoria incremental: analise arquivada por check em store/<ckey>/.
# SEC_PROMPT_VERSION entra no meta de cada entrada; suba quando o prompt de
# analise mudar de um jeito que invalide as analises antigas (todo o store
# deixa de ser reaproveitado). Nao suba por secao nova que so acrescenta
# contexto: invalidaria o store inteiro sem motivo.
SEC_STORE="$AUDIT_DIR/store"
SEC_PROMPT_VERSION=1
# Auditoria de dependencias: script do /mktux:security-recon, rodado uma vez no
# preflight, no host (o sandbox nao tem rede). Saida por ferramenta em DEPS_DIR.
DEPS_SCRIPT="$SEC_DIR/deps-audit.sh"
DEPS_DIR="$AUDIT_DIR/deps"
DEPS_LOG="$AUDIT_DIR/deps.log"
DEPS_TIMEOUT="${RALPH_DEPS_TIMEOUT:-600}"
# Marca da fase de dependencias: o corpo cita este caminho entre crases.
DEPS_MARK=".spec/security/audit/deps/"
DEPS_SUMMARY=""
# Copias de manifest/lockfile no contexto de build do sandbox que divergem do
# repo (aviso, uma por linha). Saem tambem no relatorio final.
SEC_STALE_COPIES=""
# Abort do run inteiro: contrato de escrita violado ou infraestrutura do
# sandbox quebrada. Vence o --keep-going.
RUN_ABORT=0
RUN_ABORT_MSG=""
# Placar e atividade do modo auditoria, publicados no run.tsv (painel).
SEC_FINDINGS_META=""
SEC_REUSED=0
SEC_ACTIVITY=""

exclude_security_dir() {
  local exclude_file
  exclude_file="$(git rev-parse --git-path info/exclude)"
  mkdir -p "$(dirname "$exclude_file")"
  if ! grep -qxF '/.spec/security/' "$exclude_file" 2> /dev/null; then
    echo '/.spec/security/' >> "$exclude_file"
    log "Registrado /.spec/security/ em .git/info/exclude (artefatos da auditoria ficam fora do git)"
  fi
}

# Hash de aprovacao do sandbox. COPIA FIEL do approval_hash do
# scripts/check-sandbox.sh: sha256 sobre "<sha256-do-conteudo>  <caminho>" de
# todo arquivo regular de sandbox/, ordenado (LC_ALL=C sort -z), fora APPROVED,
# .gate/** e .state/**. Mudou la, muda aqui: o test-ralph-audit.sh compara os
# dois com o check-sandbox.sh real.
sandbox_approval_hash() {
  local sb f rel h manifest="" line
  sb="$(cd "$SEC_DIR" && pwd -P)/sandbox" || return 1
  [ -d "$sb" ] || return 1
  while IFS= read -r -d '' f; do
    rel="${f#"$sb"/}"
    h=$(sha256sum < "$f" 2> /dev/null | cut -d' ' -f1)
    [ -n "$h" ] || return 1
    printf -v line '%s  %s\n' "$h" "$rel"
    manifest+="$line"
  done < <(find "$sb" \( -path "$sb/.gate" -o -path "$sb/.state" \) -prune -o -type f ! -path "$sb/APPROVED" -print0 | LC_ALL=C sort -z)
  printf '%s' "$manifest" | sha256sum | cut -d' ' -f1
}

# Link simbolico nao entra no hash: trocar o alvo mudaria o sandbox sem
# invalidar a aprovacao (o check-sandbox.sh reprova pelo mesmo motivo).
sandbox_has_symlink() {
  local sb
  sb="$(cd "$SEC_DIR" && pwd -P)/sandbox" || return 1
  [ -n "$(find "$sb" \( -path "$sb/.gate" -o -path "$sb/.state" \) -prune -o -type l -print -quit 2> /dev/null)" ]
}

# Copias de arquivo do repo no contexto de build do sandbox (o agent copia
# manifest e lockfile para sandbox/<dir>/ e o Dockerfile dali os instala). O
# lockfile do repo muda depois do CP2 e a aprovacao continua valendo: os PoCs
# rodariam contra as dependencias antigas. Conta como copia o arquivo de
# sandbox/<dir>/ com o mesmo nome de um arquivo versionado na raiz do repo e
# citado num COPY/ADD do Dockerfile do mesmo diretorio. Aviso, nao abort: um
# stub com o proprio manifest de mesmo nome daria falso positivo.
sec_check_build_copies() {
  local df dir f name
  SEC_STALE_COPIES=""
  for df in "$SANDBOX_DIR"/*/Dockerfile; do
    [ -f "$df" ] || continue
    dir="${df%/Dockerfile}"
    for f in "$dir"/* "$dir"/.[!.]*; do
      [ -f "$f" ] && [ ! -L "$f" ] || continue
      name="${f##*/}"
      case "$name" in Dockerfile|Dockerfile.*|*.Dockerfile|.dockerignore) continue ;; esac
      [ -f "$name" ] || continue
      git ls-files --error-unmatch -- "$name" > /dev/null 2>&1 || continue
      grep -E '^[[:space:]]*(COPY|ADD)[[:space:]]' "$df" 2> /dev/null | grep -qwF -- "$name" || continue
      cmp -s -- "$f" "$name" && continue
      SEC_STALE_COPIES+="${SEC_STALE_COPIES:+$'\n'}$f difere de $name"
    done
  done
  [ -n "$SEC_STALE_COPIES" ] || return 0
  warn "O sandbox foi montado com copias que ja nao batem com o repo:"
  while IFS= read -r f; do warn "    $f"; done <<< "$SEC_STALE_COPIES"
  warn "Os PoCs rodam contra as dependencias da copia. Para auditar as de hoje, rode"
  warn "/mktux:security-sandbox de novo (refaz a copia e pede um novo CP2). Seguindo."
  return 0
}

# sandbox_health -> 0 se a app responde; saida do sandbox.sh em SBX_OUT.
sandbox_health() {
  local rc=0
  SBX_OUT=$(timeout -k 10 300 bash "$SANDBOX_SH" health < /dev/null 2>&1) || rc=$?
  return "$rc"
}

preflight_security() {
  if [ -n "$TEST_CMD_FLAG" ] || [ -n "${RALPH_TEST_CMD:-}" ]; then
    warn "Modo auditoria nao roda suite de testes: --test-cmd / RALPH_TEST_CMD ignorados."
  fi

  if ! command -v timeout > /dev/null 2>&1; then
    fail "timeout(1) nao encontrado: o modo auditoria precisa dele para limitar cada PoC."
    fail "Instale o coreutils antes de rodar a auditoria."
    exit 1
  fi
  if ! command -v sha256sum > /dev/null 2>&1; then
    fail "sha256sum nao encontrado: a aprovacao do sandbox e o store dependem dele."
    exit 1
  fi

  exclude_security_dir

  if [ ! -f "$SANDBOX_SH" ]; then
    fail "Sandbox ausente: $SANDBOX_SH nao existe."
    fail "Monte e aprove o sandbox com /mktux:security-sandbox antes de rodar a auditoria."
    exit 1
  fi

  if [ ! -f "$SANDBOX_DIR/APPROVED" ]; then
    fail "Sandbox nao aprovado: $SANDBOX_DIR/APPROVED nao existe."
    fail "Rode /mktux:security-sandbox (gate ao vivo e CP2) antes da auditoria."
    exit 1
  fi

  if sandbox_has_symlink; then
    fail "$SANDBOX_DIR contem link simbolico (nao coberto pelo hash de aprovacao)."
    fail "Corrija e aprove de novo com /mktux:security-sandbox."
    exit 1
  fi

  local hash line=""
  hash=$(sandbox_approval_hash) || hash=""
  IFS= read -r line < "$SANDBOX_DIR/APPROVED" || true
  if [ -z "$hash" ] || [[ "$line" != "sha256:$hash "?* ]]; then
    fail "Aprovacao do sandbox nao confere: os arquivos de $SANDBOX_DIR mudaram depois do APPROVED"
    fail "(ou o APPROVED esta corrompido). PoC nenhum roda num sandbox que ninguem aprovou."
    fail "    hash atual:  sha256:${hash:-<nao calculado>}"
    fail "    APPROVED:    $(printf '%s' "$line" | cut -c1-90)"
    fail "Rode /mktux:security-sandbox de novo (gate ao vivo e CP2) antes de auditar."
    exit 1
  fi
  log "Sandbox aprovado (sha256:${hash:0:12})"

  sec_check_build_copies

  # O sandbox aprovado e feito para rodar sem ninguem olhando: fora do ar, o
  # ralph roda o `up` dele em vez de parar o run noturno por isso.
  if ! sandbox_health; then
    log "Sandbox fora do ar — subindo: bash $SANDBOX_SH up (timeout ${SANDBOX_UP_TIMEOUT}s, log em $LOG_DIR/sandbox.log)"
    mkdir -p "$LOG_DIR"
    local rc=0
    timeout -k 10 "$SANDBOX_UP_TIMEOUT" bash "$SANDBOX_SH" up < /dev/null >> "$LOG_DIR/sandbox.log" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] || ! sandbox_health; then
      fail "Sandbox fora do ar: 'bash $SANDBOX_SH up' saiu com $rc e o health nao responde."
      [ -n "$SBX_OUT" ] && printf '%s\n' "$SBX_OUT" | tail -n 5 | sed 's/^/    /'
      tail -n 10 "$LOG_DIR/sandbox.log" 2> /dev/null | sed 's/^/    /'
      fail "Todo PoC falharia por infraestrutura. Suba e confira o sandbox antes de rodar o ralph:"
      fail "    bash $SANDBOX_SH up && bash $SANDBOX_SH health"
      exit 1
    fi
  fi
  log "Sandbox: health ok"

  sec_run_deps_audit
}

# Retrato do que o deps-audit.sh nao pode tocar: porcelain do git COM os
# ignorados (pega pasta de dependencias criada por um install) fora de .phases/
# e .spec/security/, mais a assinatura de .spec/security/ fora de audit/
# (excluido do git, invisivel ao status).
sec_deps_snapshot() {
  local l p
  git status --porcelain --ignored 2> /dev/null | while IFS= read -r l; do
    p="${l:3}"; p="${p#\"}"
    case "$p" in .phases|.phases/*|.harness|.harness/*|.spec/|.spec/security|.spec/security/*) continue ;; esac
    printf '%s\n' "$l"
  done
  sec_spec_manifest
  return 0
}

# Ferramentas com saida em DEPS_DIR (nome sem extensao), uma por linha.
sec_deps_tools() {
  [ -d "$DEPS_DIR" ] || return 0
  # sem -printf: o find do busybox nao tem
  find "$DEPS_DIR" -maxdepth 1 -type f \( -name '*.json' -o -name '*.exit' -o -name '*.missing' -o -name '*.stderr' \) \
    -print 2> /dev/null | sed -E 's#^.*/##; s/\.(json|exit|missing|stderr)$//' | LC_ALL=C sort -u
  return 0
}

# Uma linha por ferramenta: "<tool>: exit N, <tool>.json B bytes" ou
# "<tool>: ausente — <o que foi tentado>".
sec_deps_tool_lines() {
  local t rc sz miss
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    if [ -f "$DEPS_DIR/$t.missing" ]; then
      miss=""
      IFS= read -r miss < "$DEPS_DIR/$t.missing" || true
      printf '%s: ausente — %s\n' "$t" "${miss:-sem detalhe}"
      continue
    fi
    rc="?"
    if [ -f "$DEPS_DIR/$t.exit" ]; then IFS= read -r rc < "$DEPS_DIR/$t.exit" || true; fi
    sz=0
    if [ -f "$DEPS_DIR/$t.json" ]; then sz=$(wc -c < "$DEPS_DIR/$t.json" | tr -d ' '); fi
    printf '%s: exit %s, %s.json %s bytes%s\n' "$t" "${rc:-?}" "$t" "$sz" \
      "$([ -f "$DEPS_DIR/$t.stderr" ] && printf ', stderr em %s.stderr' "$t")"
  done < <(sec_deps_tools)
  return 0
}

# Arquivos de saida que entram nos deps do store da fase de dependencias (tudo
# em DEPS_DIR exceto *.stderr: ruido de progresso e rede), relativos a raiz.
sec_deps_outputs() {
  [ -d "$DEPS_DIR" ] || return 0
  find "$DEPS_DIR" -maxdepth 1 -type f ! -name '*.stderr' -print 2> /dev/null | LC_ALL=C sort
  return 0
}

# Roda o deps-audit.sh uma vez, no host (a consulta de advisories precisa de
# rede, que o sandbox nao tem). Ausente, falhou ou sem saida = aviso, segue;
# mexeu no projeto = abort, sem reverter nada.
sec_run_deps_audit() {
  local before after rc=0 changed n_run=0 n_miss=0 l
  if [ -d "$DEPS_DIR" ]; then chmod -R u+w "$DEPS_DIR" 2> /dev/null || true; fi
  if [ ! -f "$DEPS_SCRIPT" ]; then
    # saida de um run anterior nao pode passar por atual
    rm -rf "$DEPS_DIR"
    warn "sem $DEPS_SCRIPT — rode /mktux:security-recon (auditoria de dependencias nao roda neste run)"
    DEPS_SUMMARY="nao executada (sem $DEPS_SCRIPT)"
    return 0
  fi
  rm -rf "$DEPS_DIR"
  mkdir -p "$DEPS_DIR"

  log "Auditoria de dependencias: bash $DEPS_SCRIPT (timeout ${DEPS_TIMEOUT}s, log em $DEPS_LOG)"
  before=$(sec_deps_snapshot)
  timeout -k 10 "$DEPS_TIMEOUT" bash "$DEPS_SCRIPT" < /dev/null > "$DEPS_LOG" 2>&1 || rc=$?
  after=$(sec_deps_snapshot)

  changed=$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | sed -n 's/^[<>] //p' || true)
  if [ -n "$changed" ]; then
    fail "deps-audit.sh alterou o projeto: ele so pode escrever em $DEPS_DIR/. Mudancas:"
    while IFS= read -r l; do fail "    $l"; done <<< "$changed"
    fail "Nada foi revertido. Revise (git status / git diff) e corrija o $DEPS_SCRIPT"
    fail "(/mktux:security-recon) antes de auditar: o script e read-only (nunca instala nem"
    fail "escreve lockfile)."
    exit 1
  fi

  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    warn "deps-audit.sh estourou o timeout de ${DEPS_TIMEOUT}s (RALPH_DEPS_TIMEOUT) — seguindo com a saida parcial. Log: $DEPS_LOG"
  elif [ "$rc" -ne 0 ]; then
    warn "deps-audit.sh saiu com $rc — seguindo com a saida que houver. Log: $DEPS_LOG"
    tail -n 5 "$DEPS_LOG" 2> /dev/null | sed 's/^/    /' || true
  fi

  if [ -z "$(find "$DEPS_DIR" -maxdepth 1 -type f -print -quit 2> /dev/null)" ]; then
    warn "deps-audit.sh nao produziu saida nenhuma em $DEPS_DIR/ — a fase de dependencias fica sem insumo (NA). Log: $DEPS_LOG"
    DEPS_SUMMARY="sem saida (ver $DEPS_LOG)"
    return 0
  fi

  while IFS= read -r l; do
    [ -n "$l" ] || continue
    case "$l" in
      *": ausente — "*) n_miss=$((n_miss + 1)); warn "    deps: $l" ;;
      *) n_run=$((n_run + 1)); log "    deps: $l" ;;
    esac
  done < <(sec_deps_tool_lines)
  DEPS_SUMMARY="$n_run ferramenta(s) rodaram, $n_miss ausente(s)"
  log "Auditoria de dependencias: $DEPS_SUMMARY (saida em $DEPS_DIR/)"
  return 0
}
