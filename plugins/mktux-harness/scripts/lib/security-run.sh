# shellcheck shell=bash
#
# security-run.sh — modo auditoria do ralph: o run (sec_main), a fase
# (run_phase_security) e o relatorio de achados.
#
# Portado do bc-harness (MIT © Beer and Code), commit fa9c123.
#
# Cada fase do SURFACE.md e um item de auditoria: sessao de ANALISE (escreve so
# findings e PoCs em .spec/security/audit/) -> PoCs rodados PELO ralph no
# sandbox aprovado -> verificador independente read-only. Nunca commita. Achado
# nao e falha: o run sai 0 quando todas as fases da faixa fecharam.

declare -A SEQ_FILE=() SEC_SEQ_OF=()
SEC_PHASE_NUMS=()
SEC_REFUSED=()

# Preparacao, ANTES do split: indices do SURFACE e do ACCESS.md.
sec_prepare() {
  SEC_ROOT_L="$PWD"
  SEC_ROOT_P="$(pwd -P)"
  sec_index_surface "$INPUT_FILE"
  sec_index_access
}

# Estado inicial depois do state_init. "Feita" = reaproveitavel do store, NAO o
# .phases/.progress (fase no .progress com codigo mudado precisa ser
# reanalisada). Fases reaproveitaveis sao materializadas aqui (findings,
# results, painel); o loop so registra "reaproveitada" e segue, sem sessao.
sec_state_init() {
  local seq=0 file num title n_reuse=0
  SEC_PHASE_NUMS=()
  while IFS='|' read -r file num title; do
    seq=$((seq + 1))
    SEQ_FILE[$seq]="$file"
    SEC_SEQ_OF[$num]="$seq"
    SEC_PHASE_NUMS+=("$num")
  done < <(manifest_entries)

  sec_compute_reuse
  for ((seq = 1; seq <= PH_TOTAL; seq++)); do
    num="${PH_NUM[$seq]}"
    file="${SEQ_FILE[$seq]}"
    if [ "$num" -lt "$FROM_PHASE" ] || { [ "$TO_PHASE" -gt 0 ] && [ "$num" -gt "$TO_PHASE" ]; }; then
      PH_STATUS[$seq]="skipped"
      continue
    fi
    if [ "${SEC_REUSE[$num]:-0}" = "1" ]; then
      if sec_restore_phase "$num" "$file" "${PH_TITLE[$seq]}" "$seq"; then
        PH_STATUS[$seq]="done"
        local g
        for g in 0 1 2 3; do G_STATUS[$((seq * 4 + g))]="skip"; done
        n_reuse=$((n_reuse + 1))
        continue
      fi
      warn "Phase $num: store ilegivel — fase sera reanalisada"
      unset "SEC_REUSE[$num]"
    fi
  done
  SEC_REUSED="$n_reuse"
  if [ "$n_reuse" -gt 0 ]; then
    log "Re-auditoria incremental: $n_reuse de $PH_TOTAL fase(s) reaproveitada(s) do store (codigo inalterado)"
  fi
  SEC_IDS=(); SEC_IDX=()
  sec_refresh_findings_meta
}

# Falha de fase: o que o operador precisa ver.
sec_phase_failed() {
  local phase_num="$1" phase_title="$2" phase_file="$3" phase_start="$4" seq="$5"
  state_phase "$seq" failed
  fail "Phase $phase_num: $phase_title — FALHOU ($(format_duration $(($(date +%s) - phase_start))))"
  fail "Ultima causa ($LAST_GATE):"
  printf '%s\n' "$GATE_CAUSE" | head -n 20 | sed 's/^/    /'
  fail "Logs em: $LOG_DIR/${phase_file%.md}.* · findings em: $(sec_findings_file "$phase_file")"
}

# run_phase_security <phase_file> <phase_num> <phase_title> <seq> <total>
run_phase_security() {
  local phase_file="$1" phase_num="$2" phase_title="$3" seq="$4" total="$5"
  local phase_start findings
  phase_start=$(date +%s)

  export RALPH_PHASE_TITLE="$phase_title"
  export RALPH_PHASE_NUM="$phase_num"
  export RALPH_PHASE_TOTAL="$total"
  export RALPH_PHASE_ATTEMPT=0

  LIMIT_WAITS=0
  GATE_CAUSE=""
  LAST_GATE=""
  CUR_SEQ="$seq"
  CUR_PHASE_FILE="$phase_file"
  state_phase "$seq" running
  state_tasks_all "$seq" pending

  echo ""
  log "[$seq/$total] Phase $phase_num: $phase_title"
  archive_phase_logs "$phase_file"

  findings=$(sec_findings_file "$phase_file")
  mkdir -p "$AUDIT_DIR/findings" "$AUDIT_DIR/poc" "$AUDIT_DIR/evidence" "$AUDIT_DIR/results"

  # Findings de um run anterior desta fase nao pode passar pelo gate 1 no
  # lugar da analise nova: sai do caminho, sem ser apagado.
  if [ -f "$findings" ]; then
    mv -f "$findings" "$findings.prev"
    log "Findings anterior desta fase preservado em $findings.prev (a analise comeca do zero)"
  fi

  sec_load_ids "$phase_file"
  if [ "${#SEC_IDS[@]}" -eq 0 ]; then
    LAST_GATE="formato da fase"
    GATE_CAUSE="A fase nao declara nenhum item '- [ ] <ID>' (G/E/F): nada a auditar. Corrija o SURFACE.md (/mktux:security-recon)."
    sec_phase_failed "$phase_num" "$phase_title" "$phase_file" "$phase_start" "$seq"
    return 1
  fi

  local cycle=1
  while [ "$cycle" -le "$MAX_CYCLES" ]; do
    export RALPH_PHASE_ATTEMPT="$cycle"
    [ "$cycle" -gt 1 ] && warn "Ciclo de correcao $cycle/$MAX_CYCLES..."
    state_cycle "$seq" "$cycle"

    local prompt_file log_file rc=0 spec_before git_before violations g0_ok=1 g0_cause g2 l
    log_file="$LOG_DIR/${phase_file%.md}.cycle-${cycle}.log"

    if [ "$cycle" -eq 1 ]; then
      prompt_file=$(build_sec_analyze_prompt "$phase_file" "$phase_num" "$phase_title" "$cycle")
    else
      prompt_file=$(build_sec_fix_prompt "$phase_file" "$phase_num" "$phase_title" "$cycle" "$LAST_GATE" "$GATE_CAUSE")
    fi

    spec_before=$(sec_spec_manifest)
    git_before=$(sec_git_state)
    sec_activity "analise da fase"
    run_engine "$prompt_file" "$log_file" audit || rc=$?

    sec_activity "avaliando os gates"
    GATE_CAUSE=""
    gate0_engine_finished "$log_file" "$rc" || g0_ok=0
    g0_cause="$GATE_CAUSE"

    # Gate 1 (a) — contrato de escrita. Vem antes de tudo e vale mesmo com o
    # engine reprovado: a sessao que escreveu fora de audit/ quebrou a premissa
    # da auditoria. Nada e revertido (o humano precisa ver o que foi feito) e o
    # run inteiro para, com ou sem --keep-going.
    violations=$(sec_contract_violations "$spec_before" "$git_before")
    if [ -n "$violations" ]; then
      state_gate 1 fail
      LAST_GATE="gate 1 — contrato de escrita da analise"
      GATE_CAUSE="A sessao de analise alterou arquivos fora de $AUDIT_DIR/:"$'\n'"$violations"
      RUN_ABORT=1
      RUN_ABORT_MSG="a sessao de analise da Phase $phase_num alterou arquivos fora de $AUDIT_DIR/ (contrato violado)"
      fail "Gate 1 vermelho — CONTRATO VIOLADO: a sessao de analise alterou arquivos fora de $AUDIT_DIR/:"
      while IFS= read -r l; do fail "    $l"; done <<< "$violations"
      fail "Nada foi revertido. Revise as mudancas (git status / git diff) antes de qualquer outra coisa:"
      fail "a sessao de analise nao devia escrever ali. Abortando o run inteiro (mesmo com --keep-going)."
      state_phase "$seq" failed
      return 1
    fi

    local gate_verdict="green"

    local refusal=""
    [ "$g0_ok" -eq 1 ] || refusal=$(sec_provider_refusal "$log_file")
    if [ -n "$refusal" ]; then
      # Sem ciclo de correcao: o provedor recusaria o mesmo conteudo de novo.
      LAST_GATE="gate 0 — recusa do provedor"
      GATE_CAUSE="O provedor da engine ($ENGINE) recusou a sessao pela politica de conteudo, antes de qualquer analise:"$'\n'"$refusal"$'\n'"O mesmo prompt seria recusado de novo, entao a fase nao ganha ciclo de correcao. Rode-a com a outra engine (--engine $( [[ "$ENGINE" == "codex" ]] && echo claude || echo codex ) --from $phase_num --to $phase_num) ou com o acesso que a mensagem do provedor indica."
      fail "Gate 0 vermelho — o provedor ($ENGINE) recusou a sessao (politica de conteudo)"
      SEC_REFUSED+=("$phase_num")
      sec_phase_failed "$phase_num" "$phase_title" "$phase_file" "$phase_start" "$seq"
      return 1
    elif [ "$g0_ok" -eq 0 ]; then
      GATE_CAUSE="$g0_cause"
      LAST_GATE="gate 0 — engine nao concluiu"
      fail "Gate 0 vermelho"
      gate_verdict="red"
    elif [ ! -s "$findings" ] && session_did_nothing "$log_file"; then
      LAST_GATE="gate 1 — sessao sem nenhuma acao"
      GATE_CAUSE=$(no_action_cause "$phase_num")
      state_gate 1 fail
      fail "Gate 1 vermelho — a sessao terminou sem chamar nenhuma ferramenta; sem ciclo de correcao"
      sec_phase_failed "$phase_num" "$phase_title" "$phase_file" "$phase_start" "$seq"
      return 1
    else
      state_gate 1 run
      if ! sec_gate1_findings "$phase_num" "$findings"; then
        state_gate 1 fail
        LAST_GATE="gate 1 — findings fora do contrato"
        fail "Gate 1 vermelho — findings fora do formato obrigatorio"
        gate_verdict="red"
      else
        state_gate 1 pass
        state_gate 2 run

        g2=0
        sec_gate2_pocs "$cycle" || g2=$?
        if [ "$g2" -eq 2 ]; then
          state_gate 2 fail
          LAST_GATE="gate 2 — sandbox"
          GATE_CAUSE="$RUN_ABORT_MSG"
          fail "Gate 2 — $RUN_ABORT_MSG"
          fail "Abortando o run: nao e culpa da fase. Repare o sandbox (bash $SANDBOX_SH up) e rode de novo."
          state_phase "$seq" failed
          return 1
        elif [ "$g2" -eq 1 ]; then
          state_gate 2 fail
          LAST_GATE="gate 2 — PoC quebrado"
          fail "Gate 2 vermelho — PoC quebrado"
          gate_verdict="red"
        else
          if [ "${#POC_IDS[@]}" -gt 0 ]; then
            state_gate 2 pass
          else
            state_gate 2 skip
            log "Gate 2 pulado: nenhum FINDING com poc"
          fi

          state_gate 3 run
          sec_activity "verificador independente julgando os checks"
          if ! sec_gate3_verify "$phase_file" "$cycle"; then
            state_gate 3 fail
            LAST_GATE="gate 3 — verificacao independente"
            fail "Gate 3 vermelho — verificador reprovou a analise"
            gate_verdict="red"
          elif [ "$SEC_G3_RAN" -eq 1 ]; then
            state_gate 3 pass
          else
            state_gate 3 skip
          fi
        fi
      fi
    fi
    sec_activity ""

    if [ "$gate_verdict" = "green" ]; then
      local phase_duration=$(($(date +%s) - phase_start))
      # deps da analise: (a) corpo + (b) where: + (c) o que as sessoes de
      # analise de TODOS os ciclos desta fase leram neste run. Fica em
      # .phases/logs/ para explicar uma reanalise futura.
      local deps_file dh lg
      local -a an_logs=()
      for lg in "$LOG_DIR/${phase_file%.md}".cycle-*.log; do
        if [ -f "$lg" ]; then an_logs+=("$lg"); fi
      done
      deps_file="$LOG_DIR/${phase_file%.md}.deps.tsv"
      sec_phase_deps "$phase_num" "$findings" ${an_logs[@]+"${an_logs[@]}"} > "$deps_file"
      dh=$(sha256sum < "$deps_file" | cut -c1-16)
      sec_finalize_phase "$phase_file" "$phase_num" "$dh" "$seq"
      sec_archive_phase "$phase_file" "$phase_num" "$phase_title" "$deps_file" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      is_phase_done "$phase_file" || mark_phase_done "$phase_file"
      state_phase "$seq" done
      sec_refresh_findings_meta
      success "Phase $phase_num: $phase_title — AUDITADA ($(format_duration "$phase_duration")) · $SEC_PHASE_SUMMARY"
      return 0
    fi

    cycle=$((cycle + 1))
  done

  LAST_GATE="${LAST_GATE:-?} (apos $MAX_CYCLES ciclos)"
  sec_phase_failed "$phase_num" "$phase_title" "$phase_file" "$phase_start" "$seq"
  return 1
}

sec_severity_of() {
  local findings="$1" id="$2" num="$3"
  [ -f "$findings" ] || return 0
  sec_parse_findings "$findings" "$num" | awk -F'\037' -v id="$id" '$1 == "REC" && $2 == id { print $7; exit }' || true
}

# Relatorio final: tabela de achados por fase concluida (inclui as
# reaproveitadas do store).
sec_final_report() {
  local seq num file res findings id v ev _nota sev any=0
  echo ""
  log "ACHADOS DA AUDITORIA (${SEC_FINDINGS_META:-sem placar})"
  for ((seq = 1; seq <= PH_TOTAL; seq++)); do
    [ "${PH_STATUS[$seq]}" = "done" ] || continue
    num="${PH_NUM[$seq]}"
    file="${SEQ_FILE[$seq]}"
    res=$(sec_results_file "$file")
    [ -f "$res" ] || continue
    grep -qvE $'^[^\t]*\t(CLEAN|NA)\t' "$res" || continue
    any=1
    findings=$(sec_findings_file "$file")
    printf '\n    Phase %s: %s\n' "$num" "${PH_TITLE[$seq]}"
    printf '      %-6s %-10s %-9s %s\n' "ID" "Veredito" "Severid." "Evidencia"
    while IFS=$'\t' read -r id v ev _nota; do
      case "$v" in CLEAN|NA) continue ;; esac
      sev=$(sec_severity_of "$findings" "$id" "$num")
      [ "$ev" = "-" ] || ev="$AUDIT_DIR/$ev"
      printf '      %-6s %-10s %-9s %s\n' "$id" "$v" "${sev:--}" "$ev"
    done < "$res"
  done
  [ "$any" -eq 1 ] || printf '    nenhum achado nas fases concluidas\n'
  echo ""
  log "Artefatos da auditoria: $AUDIT_DIR/ (findings/, poc/, evidence/, results/, store/)"
  log "Fases reaproveitadas do store neste run: ${SEC_REUSED:-0} (--full reanalisa tudo)"
  log "Auditoria de dependencias: ${DEPS_SUMMARY:-nao executada}"
  if [ -n "$SEC_STALE_COPIES" ]; then
    warn "Sandbox montado com copias que divergem do repo (PoCs contra dependencias antigas):"
    while IFS= read -r _nota; do warn "    $_nota"; done <<< "$SEC_STALE_COPIES"
  fi
  if [ "${#SEC_REFUSED[@]}" -gt 0 ]; then
    local other=codex
    [[ "$ENGINE" == "codex" ]] && other=claude
    warn "Fases recusadas pelo provedor da engine $ENGINE (politica de conteudo): ${SEC_REFUSED[*]}"
    warn "    rode cada uma com a outra engine: ralph --audit --engine $other --from <N> --to <N>"
  fi
  log "O sandbox continua de pe. Para desligar: bash $SANDBOX_SH down"
  return 0
}

# O run de auditoria inteiro, chamado pelo main() depois do preflight.
sec_main() {
  sec_prepare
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
  log "$total_phases fases para auditar (modo auditoria, engine: $ENGINE, max-cycles: $MAX_CYCLES, verificador: ${VERIFY_MODEL:-default})"
  [ "$FROM_PHASE" -gt 1 ] && log "Iniciando a partir da fase $FROM_PHASE"
  [ "$TO_PHASE" -gt 0 ] && log "Parando depois da fase $TO_PHASE"
  echo ""

  state_init
  sec_state_init

  local seq file num title
  for ((seq = 1; seq <= PH_TOTAL; seq++)); do
    num="${PH_NUM[$seq]}"; title="${PH_TITLE[$seq]}"
    case "${PH_STATUS[$seq]}" in
      skipped) echo -e "  ${BLUE}[$num] $title (fora da faixa --from/--to)${NC}" ;;
      done)    echo -e "  ${GREEN}[$num] $title (reaproveitada do store)${NC}" ;;
      *)       echo -e "  ${YELLOW}[$num] $title${NC}" ;;
    esac
  done
  state_publish
  start_dashboard

  local start_time
  start_time=$(date +%s)
  echo ""
  log "Inicio: $(date '+%d/%m/%Y %H:%M:%S')"

  local failed_phases=() skipped_phases=() completed_phases=() reused_phases=()
  seq=0
  # fd 3, nunca stdin: comandos do corpo leem stdin quando nao e TTY e
  # engoliriam o resto do manifest.
  while IFS='|' read -r -u 3 file num title; do
    seq=$((seq + 1))
    if [ "${PH_STATUS[$seq]}" = "skipped" ]; then
      skipped_phases+=("$title")
      continue
    fi
    if [ "${SEC_REUSE[$num]:-0}" = "1" ]; then
      success "Phase $num: reaproveitada (codigo inalterado desde ${SEC_REUSE_AT[$num]:-?})"
      reused_phases+=("$title")
      continue
    fi

    if run_phase_security "$file" "$num" "$title" "$seq" "$total_phases"; then
      completed_phases+=("$title")
    else
      failed_phases+=("$title")
      if [ "$RUN_ABORT" -eq 1 ]; then
        fail "Run abortado: $RUN_ABORT_MSG"
        break
      fi
      if $KEEP_GOING; then
        warn "--keep-going: seguindo para a proxima fase"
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
  SEC_ACTIVITY=""
  if [ ${#failed_phases[@]} -eq 0 ]; then
    state_run_status done
  else
    state_run_status failed
  fi
  stop_dashboard

  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  log "RELATORIO FINAL DA AUDITORIA (engine: $ENGINE)"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  local phase
  if [ ${#completed_phases[@]} -gt 0 ]; then
    echo ""
    success "Auditadas neste run (${#completed_phases[@]}):"
    for phase in "${completed_phases[@]}"; do printf '    %b%s%b\n' "$GREEN" "$phase" "$NC"; done
  fi
  if [ ${#reused_phases[@]} -gt 0 ]; then
    echo ""
    log "Reaproveitadas do store (${#reused_phases[@]})"
  fi
  if [ ${#skipped_phases[@]} -gt 0 ]; then
    echo ""
    log "Fora da faixa --from/--to (${#skipped_phases[@]})"
  fi
  if [ ${#failed_phases[@]} -gt 0 ]; then
    echo ""
    fail "Falharam (${#failed_phases[@]}):"
    for phase in "${failed_phases[@]}"; do printf '    %b%s%b\n' "$RED" "$phase" "$NC"; done
    echo ""
    fail "Verifique os logs em $LOG_DIR/"
  fi

  sec_final_report

  echo ""
  log "Inicio: $(fmt_ts "$start_time")"
  log "Fim:    $(fmt_ts "$end_time")"
  log "Duracao total: $(format_duration "$total_duration")"
  echo ""

  [ ${#failed_phases[@]} -eq 0 ] || exit 1
}
