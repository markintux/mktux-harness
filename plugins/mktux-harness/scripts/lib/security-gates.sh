# shellcheck shell=bash
#
# security-gates.sh — modo auditoria do ralph: os gates de cada fase.
#
# Portado do bc-harness (MIT © Beer and Code), commit fa9c123.
#
#   0 engine terminou (gate0_engine_finished do ralph)
#   1 analise integra: arvore intocada fora de .spec/security/audit/ (senao
#     aborta o run inteiro) e findings no formato
#   2 PoCs, executados PELO ralph no sandbox aprovado (reset antes de cada um e
#     no fim; personas.env no ambiente do PoC). exit 0 = CONFIRMED, 3 = SUSPECT,
#     3 com erro de shell na saida ou outro exit = PoC quebrado
#   3 verificador independente, read-only, CHECK a CHECK
#
# Achado nao e falha: a fase fecha verde com ou sem achados.


# Parse mecanico do findings. Emite, separados por \037 (campo vazio preservado):
#   REC id veredito resumo owasp where severity-hint poc expect
#   ERR mensagem
sec_parse_findings() {
  local file="$1" want="$2"
  LC_ALL=C awk -v want="$want" '
    function clean(s) { gsub(/[\t\037]/, " ", s); sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function flush() {
      if (id != "")
        printf "REC\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n", id, v, summ, k["owasp"], k["where"], k["severity-hint"], k["poc"], k["expect"]
      id = ""; split("", k)
    }
    { sub(/\r$/, "") }
    $0 ~ ("^# Findings: Phase " want "([^0-9]|$)") { hdr = 1; next }
    /^CHECK[ \t]/ {
      flush()
      if (!match($0, /^CHECK [GEF][0-9]+: (CLEAN|FINDING|NA)/)) {
        print "ERR\037linha CHECK fora do formato \"CHECK <ID>: CLEAN|FINDING|NA — <texto>\": " clean($0)
        next
      }
      head = substr($0, 1, RLENGTH); rest = substr($0, RLENGTH + 1)
      if (rest != "" && rest !~ /^[ \t]/ && rest !~ /^(—|–|-)/) {
        print "ERR\037linha CHECK fora do formato \"CHECK <ID>: CLEAN|FINDING|NA — <texto>\": " clean($0)
        next
      }
      id = head; sub(/^CHECK /, "", id); sub(/:.*$/, "", id)
      v = head; sub(/^.*: /, "", v)
      rest = clean(rest)
      if (rest ~ /^(—|–|-)/) sub(/^(—|–|-)[ \t]*/, "", rest)
      summ = clean(rest)
      next
    }
    id != "" && /^[ \t]+[a-z-]+:/ {
      line = $0; sub(/^[ \t]+/, "", line)
      key = line; sub(/:.*$/, "", key)
      k[key] = clean(substr(line, length(key) + 2))
      next
    }
    END {
      flush()
      if (!hdr) print "ERR\037falta o cabecalho \"# Findings: Phase " want " — <titulo>\""
    }
  ' "$file"
}

# Container do PoC: header "# ralph-poc-in: runner|app" na primeira linha apos
# o shebang. Ecoa o servico; retorna 1 (ecoando o valor lido) se invalido.
sec_poc_service() {
  local f="$1" l1="" l2="" cand val
  { IFS= read -r l1 || true; IFS= read -r l2 || true; } < "$f"
  if [[ "$l1" == '#!'* ]]; then cand="$l2"; else cand="$l1"; fi
  cand="${cand%$'\r'}"
  if [[ "$cand" =~ ^#[[:space:]]*ralph-poc-in:[[:space:]]*(.*)$ ]]; then
    val="${BASH_REMATCH[1]}"
    val="${val%"${val##*[![:space:]]}"}"
    case "$val" in
      runner|app) printf '%s' "$val"; return 0 ;;
      *)          printf '%s' "$val"; return 1 ;;
    esac
  fi
  printf 'runner'
  return 0
}

# O contrato do PoC promete as variaveis de personas.env no ambiente; o
# sandbox.sh so entrega o caminho (SANDBOX_PERSONAS, contrato S6). O ralph
# cumpre a promessa: copia o PoC para um temporario com a carga das personas
# no lugar do shebang (mesma contagem de linhas: o diagnostico do shell aponta
# a linha certa do poc/<ID>.sh). Ecoa o caminho do temporario
# (ralph-poc-<ID>.XXXXXX: o log do sandbox continua dizendo qual PoC rodou).
sec_poc_wrap() {
  local src="$1" tmp id
  id=$(basename "$src" .sh)
  tmp=$(mktemp "${TMPDIR:-/tmp}/ralph-poc-$id.XXXXXX") || return 1
  {
    printf '%s\n' 'set -a; if [ -n "${SANDBOX_PERSONAS:-}" ] && [ -r "$SANDBOX_PERSONAS" ]; then . "$SANDBOX_PERSONAS"; fi; set +a'
    awk 'NR == 1 && /^#!/ { next } { print }' "$src"
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  printf '%s' "$tmp"
}

# Diagnosticos do shell (dash, busybox, bash) na saida de um PoC: o script
# morreu antes de testar a aplicacao (variavel nao definida, comando
# inexistente, sintaxe). Ate 5 linhas; vazio = nenhum.
sec_poc_shell_errors() {
  grep -E ':( line)? [0-9]+: .*(parameter not set|parameter null or not set|unbound variable|not found|[Ss]yntax error)' -- "$1" 2>/dev/null \
    | head -n 5 || true
}

declare -A F_VERDICT=() F_SUMMARY=() F_WHERE=() F_SEV=() F_POC=() F_EXPECT=() F_OWASP=()
declare -A POC_EXIT=() POC_EVID=() V_REJECT=()
POC_IDS=()
SEC_HAS_FINDING=0
SEC_G3_RAN=0
SEC_PHASE_SUMMARY=""

# Atividade corrente (painel): o que o ralph esta fazendo fora de uma sessao.
sec_activity() {
  SEC_ACTIVITY="$1"
  state_publish
}

# Status de uma task da fase corrente no painel (indice = posicao do item).
sec_task_status() {
  local seq="$1" idx="$2" status="$3" i
  for ((i = 1; i <= TSK_N; i++)); do
    if [ "${TSK_SEQ[$i]}" = "$seq" ] && [ "${TSK_IDX[$i]}" = "$idx" ]; then
      TSK_STATUS[$i]="$status"
      return 0
    fi
  done
  return 0
}

# Gate 1 (b) — findings/phase-NN.md existe e obedece ao formato. Preenche os
# F_* por ID. Vermelho vira ciclo de correcao com a lista de erros.
sec_gate1_findings() {
  local phase_num="$1" file="$2"
  local -a errs=()
  local -A seen=()
  local kind id v summ ow wh sev poc exp hdr e
  local where_re='[^ ,]+:[0-9]+'
  F_VERDICT=(); F_SUMMARY=(); F_WHERE=(); F_SEV=(); F_POC=(); F_EXPECT=(); F_OWASP=()
  SEC_HAS_FINDING=0

  if [ ! -f "$file" ]; then
    GATE_CAUSE="A sessao de analise nao escreveu $file (obrigatorio, mesmo que todo check seja CLEAN)."
    return 1
  fi

  while IFS=$'\037' read -r kind id v summ ow wh sev poc exp; do
    if [ "$kind" = "ERR" ]; then errs+=("$id"); continue; fi
    [ "$kind" = "REC" ] || continue
    if [ -z "${SEC_IDX[$id]+x}" ]; then
      errs+=("CHECK $id: ID nao pertence a esta fase (IDs da fase: ${SEC_IDS[*]})")
      continue
    fi
    if [ -n "${seen[$id]+x}" ]; then errs+=("CHECK $id: repetido"); continue; fi
    seen[$id]=1
    F_VERDICT[$id]="$v"; F_SUMMARY[$id]="$summ"; F_OWASP[$id]="$ow"; F_WHERE[$id]="$wh"
    # crases em volta do valor (markdown) nao mudam o significado
    poc="${poc//\`/}"
    F_SEV[$id]="$sev"; F_POC[$id]="$poc"; F_EXPECT[$id]="$exp"

    case "$v" in
      CLEAN|FINDING)
        [[ "$wh" =~ $where_re ]] \
          || errs+=("CHECK $id: $v exige 'where:' com ao menos um caminho:linha (ex: src/orders/handler.ext:42)")
        ;;
      NA)
        [ -n "$summ" ] || errs+=("CHECK $id: NA exige o motivo depois do travessao")
        ;;
    esac
    if [ "$v" = "FINDING" ]; then SEC_HAS_FINDING=1; fi
    if [ -n "$sev" ]; then
      case "$sev" in
        critical|high|medium|low) ;;
        *) errs+=("CHECK $id: severity-hint '$sev' invalido (critical|high|medium|low)") ;;
      esac
    fi
    if [ -n "$poc" ]; then
      if [ "$v" != "FINDING" ]; then
        errs+=("CHECK $id: 'poc:' so e permitido em FINDING (veredito: $v)")
      elif [ "$poc" != "poc/$id.sh" ]; then
        errs+=("CHECK $id: 'poc:' deve ser exatamente poc/$id.sh (veio: $poc)")
      elif [ ! -f "$AUDIT_DIR/poc/$id.sh" ]; then
        errs+=("CHECK $id: declara poc/$id.sh mas $AUDIT_DIR/poc/$id.sh nao existe")
      else
        [ -n "$exp" ] || errs+=("CHECK $id: 'expect:' e obrigatorio quando ha poc")
        hdr=$(sec_poc_service "$AUDIT_DIR/poc/$id.sh") \
          || errs+=("CHECK $id: poc/$id.sh com header '# ralph-poc-in: $hdr' invalido (aceitos: runner | app)")
      fi
    fi
  done < <(sec_parse_findings "$file" "$phase_num")

  for id in "${SEC_IDS[@]}"; do
    [ -n "${seen[$id]+x}" ] || errs+=("falta CHECK $id")
  done

  if [ "${#errs[@]}" -gt 0 ]; then
    GATE_CAUSE="O arquivo $file nao obedece ao formato obrigatorio (${#errs[@]} erro(s)):"
    for e in "${errs[@]}"; do GATE_CAUSE+=$'\n'"- $e"; done
    return 1
  fi

  success "Gate 1 — findings integro (${#SEC_IDS[@]} checks)"
  return 0
}

# Assinatura de .spec/security/ fora de audit/ (e do runtime do sandbox).
# .spec/security/ fica no .git/info/exclude, entao o git status nao enxerga
# uma edicao no ACCESS.md, no SURFACE.md ou no sandbox — isto enxerga.
sec_spec_manifest() {
  [ -d "$SEC_DIR" ] || return 0
  find "$SEC_DIR" \( -path "$AUDIT_DIR" -o -path "$SANDBOX_DIR/.state" -o -path "$SANDBOX_DIR/.gate" \) -prune \
    -o -type f -print0 2> /dev/null | LC_ALL=C sort -z | xargs -0 -r sha256sum 2> /dev/null || true
  return 0
}

# Estado do git fora de .phases/ e .harness/: uma linha por caminho do
# porcelain, com o sha256 do conteudo (pega edicao extra num arquivo que ja
# estava sujo).
sec_git_state() {
  local l p h
  git status --porcelain -uall 2> /dev/null | while IFS= read -r l; do
    p="${l:3}"; p="${p#*-> }"; p="${p#\"}"
    case "$p" in .phases/*|.harness/*) continue ;; esac
    h=$(sha256sum -- "$p" 2> /dev/null | cut -c1-64)
    printf '%s %s\n' "${h:-ausente}" "$l"
  done
  return 0
}

# Gate 1 (a) — o que a sessao de analise alterou fora de .spec/security/audit/.
# Compara com o estado ANTES da sessao: so conta o que mudou durante ela.
# Saida vazia = contrato respeitado.
sec_contract_violations() {
  local before="$1" git_before="${2:-}" changed
  diff <(printf '%s\n' "$git_before") <(sec_git_state) | sed -n 's/^> [^ ]* //p' || true
  changed=$(diff <(printf '%s\n' "$before") <(sec_spec_manifest) \
    | sed -n 's/^[<>] [0-9a-f]\{64\}  //p' | LC_ALL=C sort -u || true)
  if [ -n "$changed" ]; then printf '%s\n' "$changed" | sed 's/^/ M /'; fi
  return 0
}

# Recusa pela politica de conteudo do provedor da engine (o classificador barra
# o prompt de auditoria ou o PoC): o mesmo prompt seria recusado de novo, entao
# ciclo de correcao so gasta tempo. Ecoa a linha da recusa; 1 = nao houve.
#   codex:  "This content was flagged for possible cybersecurity risk"
#   claude: "... appears to violate our Usage Policy"
sec_provider_refusal() {
  grep -m1 -E 'flagged for possible cybersecurity risk|violates? our Usage Policy' "$1" 2> /dev/null \
    | sed -E 's/^[[:space:]]+//' | cut -c1-300
}

sandbox_reset() {
  mkdir -p "$LOG_DIR"
  timeout -k 10 600 bash "$SANDBOX_SH" reset < /dev/null >> "$LOG_DIR/sandbox.log" 2>&1
}

# Gate 2 — PoCs executados PELO ralph, no sandbox, na ordem da fase.
# Retorna 0 = verde (ou nada a rodar), 1 = PoC quebrado (ciclo de correcao),
# 2 = sandbox quebrado (RUN_ABORT: nao e culpa da fase).
sec_gate2_pocs() {
  local cycle="$1"
  local id svc evid rc wrapped shdiag broken=""
  POC_IDS=(); POC_EXIT=(); POC_EVID=()
  mkdir -p "$AUDIT_DIR/evidence"

  for id in "${SEC_IDS[@]}"; do
    [ "${F_VERDICT[$id]:-}" = "FINDING" ] || continue
    [ -n "${F_POC[$id]:-}" ] || continue

    sec_activity "sandbox: reset antes do PoC $id"
    if ! sandbox_reset; then
      RUN_ABORT=1
      RUN_ABORT_MSG="'bash $SANDBOX_SH reset' falhou antes do PoC $id — infraestrutura do sandbox quebrada (log: $LOG_DIR/sandbox.log)"
      return 2
    fi

    svc=$(sec_poc_service "$AUDIT_DIR/poc/$id.sh") || svc="runner"
    evid="$AUDIT_DIR/evidence/$id.cycle-$cycle.log"
    sec_activity "sandbox: PoC $id (--in $svc)"
    log "Gate 2 — PoC $id no sandbox (--in $svc, timeout ${POC_TIMEOUT}s)"

    if ! wrapped=$(sec_poc_wrap "$AUDIT_DIR/poc/$id.sh"); then
      RUN_ABORT=1
      RUN_ABORT_MSG="nao consegui copiar poc/$id.sh para um temporario (mktemp) — verifique \$TMPDIR"
      return 2
    fi
    rc=0
    timeout -k 10 "$POC_TIMEOUT" bash "$SANDBOX_SH" exec --in "$svc" "$wrapped" \
      < /dev/null > "$evid" 2>&1 || rc=$?
    rm -f -- "$wrapped"
    POC_IDS+=("$id"); POC_EXIT[$id]="$rc"; POC_EVID[$id]="$evid"

    # exit 3 so vale quando o ataque chegou a aplicacao. Com diagnostico do
    # shell na saida o script morreu antes (ex: PERSONA_* nao definida e o
    # login falhou) — aceitar como SUSPECT esconderia a vulnerabilidade.
    shdiag=""
    [ "$rc" -eq 3 ] && shdiag=$(sec_poc_shell_errors "$evid")
    if [ -n "$shdiag" ]; then
      POC_EXIT[$id]=2
      warn "  $id: exit 3 com erro de shell — PoC quebrado (morreu antes de testar)"
      broken+=$'\n'"--- poc/$id.sh: exit 3, mas o shell abortou antes do teste (exit 3 so vale quando a requisicao de ataque chegou e a defesa resistiu; falha de preparacao e exit 2). Diagnostico: ---"$'\n'"$shdiag"$'\n'"--- ultimas linhas da saida ($evid) ---"$'\n'"$(tail -n 40 "$evid")"
      continue
    fi

    case "$rc" in
      0) success "  $id: reproduziu (exit 0) — CONFIRMED" ;;
      3) log "  $id: nao reproduziu (exit 3) — SUSPECT" ;;
      124|137)
        warn "  $id: PoC estourou o timeout de ${POC_TIMEOUT}s"
        broken+=$'\n'"--- poc/$id.sh: timeout de ${POC_TIMEOUT}s (PoC quebrado) — ultimas linhas da saida ($evid) ---"$'\n'"$(tail -n 40 "$evid")"
        ;;
      *)
        warn "  $id: PoC quebrado (exit $rc)"
        broken+=$'\n'"--- poc/$id.sh: exit $rc (PoC quebrado) — ultimas linhas da saida ($evid) ---"$'\n'"$(tail -n 40 "$evid")"
        ;;
    esac
  done

  [ "${#POC_IDS[@]}" -gt 0 ] || return 0

  # O sandbox fica limpo para a proxima fase.
  sec_activity "sandbox: reset final"
  if ! sandbox_reset; then
    RUN_ABORT=1
    RUN_ABORT_MSG="'bash $SANDBOX_SH reset' final falhou — infraestrutura do sandbox quebrada (log: $LOG_DIR/sandbox.log)"
    return 2
  fi

  if [ -n "$broken" ]; then
    GATE_CAUSE="PoC quebrado: o contrato e exit 0 (reproduziu) ou exit 3 (nao reproduziu); qualquer outro exit ou timeout e defeito do script. Corrija o PoC (ou o veredito):$broken"
    return 1
  fi
  success "Gate 2 — ${#POC_IDS[@]} PoC(s) executado(s) no sandbox"
  return 0
}

# Resposta do verificador: a mensagem final (-o do codex; .result do JSON ou o
# texto do claude), senao o log inteiro.
sec_verify_output() {
  local log_file="$1" last
  last=$(last_message_file "$log_file")
  if [ -s "$last" ]; then
    cat "$last"
  else
    cat "$log_file" 2> /dev/null || true
  fi
}

# Gate 3 — verificador independente, read-only, CHECK a CHECK.
# REJECTED em CLEAN/NA e vermelho (possivel vulnerabilidade ignorada);
# REJECTED em FINDING vira veredito REJECTED (triagem humana), nao vermelho.
sec_gate3_verify() {
  local phase_file="$1" cycle="$2"
  local verify_log="$LOG_DIR/${phase_file%.md}.verify-${cycle}.log"
  local -A seen=()
  local -a bad=() red=()
  local lines line id v reason prompt_file expected e

  SEC_G3_RAN=0
  V_REJECT=()

  case "$VERIFY_MODE" in
    off)
      log "Gate 3 pulado (--no-verify)"
      return 0
      ;;
    auto)
      if [ "$cycle" -eq 1 ] && [ "$SEC_HAS_FINDING" -eq 0 ]; then
        log "Gate 3 pulado: nenhum FINDING no primeiro ciclo (RALPH_VERIFY=always para rodar sempre)"
        return 0
      fi
      ;;
  esac

  expected=${#SEC_IDS[@]}
  SEC_G3_RAN=1
  log "Gate 3 — verificador independente ($expected checks${VERIFY_MODEL:+, modelo: $VERIFY_MODEL})"
  prompt_file=$(build_sec_verify_prompt "$phase_file" "$cycle")
  run_engine "$prompt_file" "$verify_log" audit-verify || true

  lines=$(sec_verify_output "$verify_log" | sed 's/^[[:space:]]*//' \
    | grep -E '^CHECK [GEF][0-9]+: (UPHELD|REJECTED)' | awk '!seen[$0]++' || true)
  if [ -z "$lines" ]; then
    GATE_CAUSE="O verificador independente nao emitiu nenhuma linha 'CHECK <ID>: UPHELD|REJECTED'. Ultimas linhas do verificador:"$'\n'"$(engine_tail "$verify_log" 40)"
    return 1
  fi

  while IFS= read -r line; do
    id=$(sed -E 's/^CHECK ([GEF][0-9]+):.*/\1/' <<< "$line")
    v=$(sed -E 's/^CHECK [GEF][0-9]+: ([A-Z]+).*/\1/' <<< "$line")
    reason=$(sed -E 's/^CHECK [GEF][0-9]+: [A-Z]+[[:space:]]*//; s/^(—|–|-)[[:space:]]*//' <<< "$line")
    if [ -z "${SEC_IDX[$id]+x}" ]; then bad+=("CHECK $id: ID nao pertence a esta fase"); continue; fi
    if [ -n "${seen[$id]+x}" ]; then bad+=("CHECK $id: repetido"); continue; fi
    seen[$id]=1
    [ "$v" = "REJECTED" ] || continue
    case "${F_VERDICT[$id]:-}" in
      FINDING) V_REJECT[$id]="${reason:-sem motivo}" ;;
      *)       red+=("$line   (a analise disse ${F_VERDICT[$id]:-?})") ;;
    esac
  done <<< "$lines"

  for id in "${SEC_IDS[@]}"; do
    [ -n "${seen[$id]+x}" ] || bad+=("falta CHECK $id")
  done

  if [ "${#bad[@]}" -gt 0 ]; then
    GATE_CAUSE="O verificador cobriu ${#seen[@]} de $expected checks — cobertura incompleta ou invalida:"
    for e in "${bad[@]}"; do GATE_CAUSE+=$'\n'"- $e"; done
    GATE_CAUSE+=$'\n'"Linhas emitidas:"$'\n'"$lines"
    return 1
  fi

  if [ "${#red[@]}" -gt 0 ]; then
    GATE_CAUSE="O verificador independente REJEITOU vereditos CLEAN/NA (possivel vulnerabilidade ignorada). Refaca a analise destes checks levando o motivo em conta:"
    for e in "${red[@]}"; do GATE_CAUSE+=$'\n'"$e"; done
    return 1
  fi

  if [ "${#V_REJECT[@]}" -gt 0 ]; then
    success "Gate 3 — $expected/$expected checks julgados; ${#V_REJECT[@]} FINDING rejeitado(s) -> veredito REJECTED (triagem humana)"
  else
    success "Gate 3 — $expected/$expected checks confirmados pelo verificador"
  fi
  return 0
}

# Veredito final: CLEAN | NA | CONFIRMED | SUSPECT | REJECTED.
sec_final_verdict() {
  local id="$1"
  case "${F_VERDICT[$id]:-}" in
    CLEAN|NA) printf '%s' "${F_VERDICT[$id]}" ;;
    *)
      if [ -n "${V_REJECT[$id]+x}" ]; then printf 'REJECTED'
      elif [ "${POC_EXIT[$id]:-}" = "0" ]; then printf 'CONFIRMED'
      else printf 'SUSPECT'; fi
      ;;
  esac
}

# Fase verde: grava results/phase-NN.tsv (9 colunas, TAB, sem cabecalho) e
# espelha o veredito nas tasks do painel:
#   ID veredito evidencia nota ckey owasp severity-hint deps_hash poc
# evidencia e poc relativos a $AUDIT_DIR/ (ou -).
sec_finalize_phase() {
  local phase_file="$1" phase_num="$2" deps_hash="$3" seq="$4"
  local res tmp id v ev nota idx sev poc
  res=$(sec_results_file "$phase_file")
  mkdir -p "$(dirname "$res")"
  tmp="$res.$$"
  : > "$tmp"
  SEC_PHASE_SUMMARY=""
  local c=0 s=0 r=0
  for id in "${SEC_IDS[@]}"; do
    v=$(sec_final_verdict "$id")
    ev="-"
    [ -n "${POC_EVID[$id]:-}" ] && ev="${POC_EVID[$id]#"$AUDIT_DIR"/}"
    nota="${F_SUMMARY[$id]:-}"
    [ "$v" = "REJECTED" ] && nota+=" | verificador: ${V_REJECT[$id]}"
    nota="${nota//$'\t'/ }"
    sec_owasp_norm "${F_OWASP[$id]:-}"
    sev="${F_SEV[$id]:-}"; [ -n "$sev" ] || sev="-"
    poc="-"
    if [ -n "${F_POC[$id]:-}" ] && [ -f "$AUDIT_DIR/${F_POC[$id]}" ]; then poc="${F_POC[$id]}"; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$id" "$v" "$ev" "$nota" "${SX_CK[$phase_num:$id]:--}" "$SEC_OW" "$sev" "$deps_hash" "$poc" >> "$tmp"
    idx="${SEC_IDX[$id]}"
    case "$v" in
      CLEAN|NA)  sec_task_status "$seq" "$idx" done ;;
      CONFIRMED) sec_task_status "$seq" "$idx" finding; c=$((c + 1)) ;;
      SUSPECT)   sec_task_status "$seq" "$idx" finding; s=$((s + 1)) ;;
      REJECTED)  sec_task_status "$seq" "$idx" finding; r=$((r + 1)) ;;
    esac
  done
  mv -f "$tmp" "$res"
  SEC_PHASE_SUMMARY="$c confirmados · $s suspeitos · $r rejeitados"
  return 0
}

# Placar de achados do run: soma os results/*.tsv das fases feitas (inclui as
# reaproveitadas do store).
sec_refresh_findings_meta() {
  local seq res v _id _rest c=0 s=0 r=0
  for ((seq = 1; seq <= PH_TOTAL; seq++)); do
    [ "${PH_STATUS[$seq]}" = "done" ] || continue
    res=$(sec_results_file "${SEQ_FILE[$seq]}")
    [ -f "$res" ] || continue
    while IFS=$'\t' read -r _id v _rest; do
      case "$v" in
        CONFIRMED) c=$((c + 1)) ;;
        SUSPECT)   s=$((s + 1)) ;;
        REJECTED)  r=$((r + 1)) ;;
      esac
    done < "$res"
  done
  SEC_FINDINGS_META="$c confirmados · $s suspeitos · $r rejeitados"
  state_publish
  return 0
}
