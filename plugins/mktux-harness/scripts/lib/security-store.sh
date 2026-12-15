# shellcheck shell=bash
#
# security-store.sh — modo auditoria do ralph: re-auditoria incremental.
#
# Portado do bc-harness (MIT © Beer and Code), commit fa9c123. Sem a migracao
# dos results de 4 colunas do upstream: o mktux nunca gravou esse formato.
#
# Toda fase verde e arquivada em store/<ckey>/ com os arquivos de que a
# analise dependeu e o sha256 de cada um: (a) citados no corpo da fase,
# (b) where: do findings, (c) lidos pelas sessoes (claude: Read no transcript;
# codex: arquivos do repo nomeados nos comandos que a sessao rodou). Fase cujos
# checks estao todos no store com o mesmo sha256 hoje, a mesma linha do
# ACCESS.md e o mesmo SEC_PROMPT_VERSION e reaproveitada, sem sessao. --full
# ignora o store. Limite: mudanca em codigo que a sessao nao leu nem citou nao
# invalida a analise.
#
# Chave estavel de check (ckey). Os IDs do SURFACE sao posicionais e renumeram
# quando o recon roda de novo; a ckey nao. A triagem (etapa 4) usa o MESMO
# algoritmo (contrato compartilhado — mudou la, muda aqui):
#   item  ^[[:space:]]*- \[[ xX]\] ([GEF][0-9]+) — <resto>   (dentro de "## Phase N:")
#   sig   E    -> conteudo do primeiro trecho entre crases do <resto>
#         G, F -> <resto> sem espacos nas pontas, cada sequencia de [[:space:]]
#                 reduzida a um espaco (crases mantidas)
#   ckey  primeiros 16 hex de sha256 dos bytes de S = "<letra>|<sig>"
#   repeticao: percorrendo os itens na ordem do documento, a k-esima ocorrencia
#         (k >= 2) do mesmo S usa S + "#" + k (ex: "G|cookie de sessao#2"); a
#         primeira fica com S puro. Nao existe ckey duplicada no SURFACE.
#
# Armazem por conteudo: $SEC_STORE/<ckey>/
#   block.md      bloco CHECK do findings (linha CHECK + sub-linhas), ID original
#   result.tsv    veredito, evidencia, nota, owasp, severity-hint, poc (TAB)
#   deps.tsv      <caminho>\t<sha256>, ordenado (deps da fase em que foi analisado)
#   access        linha normalizada do ACCESS.md (so E; vazio se nao ha linha)
#   poc.sh, evidence.log   copias, quando houver
#   meta          prompt_version, analisado_em, titulo_fase, engine (TAB)
#
# Fase reaproveitavel <=> para TODO check dela: store/<ckey> existe, mesmo
# prompt_version, mesmo access, todo arquivo do deps.tsv com o mesmo sha256
# hoje, e todo arquivo citado HOJE no corpo da fase esta no deps.tsv (corpo
# novo citando arquivo novo = a analise antiga nao o considerou). Sem
# reaproveitamento parcial: um check invalido reanalisa a fase inteira.

declare -A SX_TITLE SX_IDS SX_CK SX_SIG SX_IDX SX_A ACC_NORM SEC_SHA SEC_REUSE SEC_REUSE_AT
SX_NUMS=()
SEC_ROOT_L=""
SEC_ROOT_P=""
SEC_NORM=""
SEC_OW=""
SEC_ACC=""

sec_ckey() { printf '%s' "$1" | sha256sum | cut -c1-16; }

# Varre o SURFACE com a MESMA segmentacao do split_phases ("## Phase N:" abre,
# qualquer outro "## " fecha). Grava em <dir>/<k> os bytes de S de cada item
# (o hash sai de UMA chamada de sha256sum para todos), com o sufixo "#k" na
# k-esima repeticao do mesmo S. Emite, TAB:
#   P num titulo
#   I num idx ID letra k sig      (idx = posicao entre os "- [ ]" da fase)
#   A num caminho                 (trecho entre crases, cortado no primeiro ":")
sec_scan_surface() {
  local surface="$1" dir="$2"
  LC_ALL=C awk -v dir="$dir" '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function paths(s,   p) {
      while (match(s, /`[^`]+`/)) {
        p = substr(s, RSTART + 1, RLENGTH - 2)
        s = substr(s, RSTART + RLENGTH)
        sub(/:.*/, "", p)
        p = trim(p)
        if (p == "" || ((num SUBSEP p) in seen)) continue
        seen[num SUBSEP p] = 1
        print "A\t" num "\t" p
      }
    }
    { sub(/\r$/, "") }
    /^##[[:space:]]+Phase[[:space:]]+[0-9]+:/ {
      h = $0; sub(/^##[[:space:]]+Phase[[:space:]]+/, "", h)
      num = h; sub(/:.*/, "", num)
      t = h; sub(/^[0-9]+:[[:space:]]*/, "", t); t = trim(t)
      inph = 1; idx = 0
      print "P\t" num "\t" t
      paths($0)
      next
    }
    /^##[[:space:]]/ { inph = 0; next }
    !inph { next }
    { paths($0) }
    /^[[:space:]]*- \[[ xX]\]/ {
      idx++
      if (!match($0, /^[[:space:]]*- \[[ xX]\] [GEF][0-9]+ /)) next
      id = substr($0, 1, RLENGTH); r = substr($0, RLENGTH + 1)
      sub(/ $/, "", id); sub(/^.*\] /, "", id)
      L = substr(id, 1, 1)
      sub(/^[[:space:]]+/, "", r)
      if (substr(r, 1, 3) == "—") r = substr(r, 4)
      if (L == "E" && match(r, /`[^`]*`/)) {
        sig = substr(r, RSTART + 1, RLENGTH - 2)
      } else {
        sig = r; gsub(/[[:space:]]+/, " ", sig); sig = trim(sig)
      }
      k++
      S = L "|" sig
      occ[S]++
      if (occ[S] > 1) S = S "#" occ[S]
      f = dir "/" k
      printf "%s", S > f
      close(f)
      gsub(/\t/, " ", sig)
      print "I\t" num "\t" idx "\t" id "\t" L "\t" k "\t" sig
    }
  ' "$surface"
}

# Indice do SURFACE (uma passada, ckeys num unico sha256sum): SX_NUMS,
# SX_TITLE[n], SX_IDS[n] (IDs em ordem), SX_IDX/SX_CK/SX_SIG[n:ID],
# SX_A[n] (candidatos a dep (a)).
sec_index_surface() {
  local surface="$1" tmpd kind a b c d e f h k key ck
  local -A kof=() kh=()
  SX_NUMS=(); SX_TITLE=(); SX_IDS=(); SX_CK=(); SX_SIG=(); SX_IDX=(); SX_A=()
  tmpd=$(mktemp -d)
  while IFS=$'\t' read -r kind a b c d e f; do
    case "$kind" in
      P) SX_NUMS+=("$a"); SX_TITLE[$a]="$b"; SX_IDS[$a]="" ;;
      I) SX_IDS[$a]+="${SX_IDS[$a]:+ }$c"; SX_IDX[$a:$c]="$b"; kof[$a:$c]="$e"; SX_SIG[$a:$c]="$f" ;;
      A) SX_A[$a]+="$b"$'\n' ;;
    esac
  done < <(sec_scan_surface "$surface" "$tmpd")
  while read -r h k; do
    kh[${k##*/}]="${h:0:16}"
  done < <(cd "$tmpd" && find . -type f -print0 | xargs -0 -r sha256sum -- 2>/dev/null || true)
  rm -rf "$tmpd"

  for key in "${!kof[@]}"; do
    ck="${kh[${kof[$key]}]:-}"
    if [ -n "$ck" ]; then SX_CK[$key]="$ck"; fi
  done
  return 0
}

# Linhas da tabela de "## Matrix" do ACCESS.md -> ACC_NORM[sig] =
# "papel=celula;papel=celula" (colunas de papel = entre Entrada (2o campo) e
# Fonte). sig = primeiro trecho entre crases da Entrada. Fonte/Confianca/
# Entrada ficam de fora (prosa). Mais de uma linha com a mesma sig: todas,
# uma por linha (qualquer celula mudada invalida).
sec_index_access() {
  local f="$SEC_DIR/ACCESS.md" sig norm
  ACC_NORM=()
  [ -f "$f" ] || return 0
  while IFS=$'\t' read -r sig norm; do
    [ -n "$sig" ] || continue
    ACC_NORM[$sig]+="${ACC_NORM[$sig]:+$'\n'}$norm"
  done < <(LC_ALL=C awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    { sub(/\r$/, "") }
    /^##[[:space:]]+Matrix([[:space:]]|$)/ { inm = 1; hdr = 0; next }
    /^##[[:space:]]/ { inm = 0; next }
    !inm { next }
    !/^[ \t]*\|/ { hdr = 0; next }
    {
      line = $0
      gsub(/\\\|/, "\001", line)
      sub(/^[ \t]*\|/, "", line); sub(/\|[ \t]*$/, "", line)
      n = split(line, c, "|")
      for (i = 1; i <= n; i++) { c[i] = trim(c[i]); gsub(/\001/, "\\|", c[i]) }
      if (!hdr) {
        hdr = 1; fo = n + 1
        for (i = 3; i <= n; i++) if (c[i] == "Fonte") { fo = i; break }
        if (fo == n + 1) for (i = 3; i <= n; i++) if (c[i] == "Confiança" || c[i] == "Confianca") { fo = i; break }
        for (i = 3; i < fo; i++) role[i] = c[i]
        next
      }
      sep = 1
      for (i = 1; i <= n; i++) if (c[i] !~ /^:?-+:?$/) { sep = 0; break }
      if (sep || n < 2) next
      if (!match(c[2], /`[^`]*`/)) next
      sig = substr(c[2], RSTART + 1, RLENGTH - 2)
      gsub(/\t/, " ", sig)
      out = ""
      for (i = 3; i < fo && i <= n; i++) out = out (out == "" ? "" : ";") role[i] "=" c[i]
      print sig "\t" out
    }
  ' "$f")
  return 0
}

# Linha normalizada do ACCESS.md para o check (so E) -> SEC_ACC.
sec_access_of() {
  local num="$1" id="$2" sig
  SEC_ACC=""
  [ "${id:0:1}" = "E" ] || return 0
  sig="${SX_SIG[$num:$id]:-}"
  [ -n "$sig" ] || return 0
  SEC_ACC="${ACC_NORM[$sig]:-}"
  return 0
}

# owasp normalizado -> SEC_OW: tokens A\d\d unicos, ordenados, unidos por "+";
# nenhum -> "-".
sec_owasp_norm() {
  local s="$1" t i j
  local -A seen=()
  local -a toks=()
  while [[ "$s" =~ A[0-9][0-9] ]]; do
    t="${BASH_REMATCH[0]}"
    s="${s#*"$t"}"
    if [ -z "${seen[$t]+x}" ]; then seen[$t]=1; toks+=("$t"); fi
  done
  for ((i = 1; i < ${#toks[@]}; i++)); do
    t="${toks[$i]}"; j=$((i - 1))
    while [ "$j" -ge 0 ] && [[ "${toks[$j]}" > "$t" ]]; do toks[$((j + 1))]="${toks[$j]}"; j=$((j - 1)); done
    toks[$((j + 1))]="$t"
  done
  if [ "${#toks[@]}" -eq 0 ]; then SEC_OW="-"; else SEC_OW=$(IFS=+; printf '%s' "${toks[*]}"); fi
  return 0
}

# Normaliza um candidato a dep -> SEC_NORM: relativo a raiz do repo, arquivo
# regular existente, fora de .spec/ .phases/ .git/. .env e .env.* (exceto
# .env.example) nunca entram: segredo real nao e lido nem para hash. Sem
# subshell: roda milhares de vezes no inicio do run.
sec_norm_dep() {
  local p="$1" b
  SEC_NORM=""
  p="${p%$'\r'}"
  case "$p" in ''|*$'\t'*|*$'\n'*) return 1 ;; esac
  if [[ "$p" == /* ]]; then
    if [ -n "$SEC_ROOT_P" ] && [[ "$p" == "$SEC_ROOT_P"/* ]]; then p="${p#"$SEC_ROOT_P"/}"
    elif [ -n "$SEC_ROOT_L" ] && [[ "$p" == "$SEC_ROOT_L"/* ]]; then p="${p#"$SEC_ROOT_L"/}"
    else return 1; fi
  fi
  while [[ "$p" == ./* ]]; do p="${p#./}"; done
  case "/$p/" in */../*|*/./*|*//*) return 1 ;; esac
  case "$p" in .spec/*|.phases/*|.git/*) return 1 ;; esac
  b="${p##*/}"
  case "$b" in
    .env.example) ;;
    .env|.env.*) return 1 ;;
    # Documentacao nao muda o comportamento do app. AGENTS.md/CLAUDE.md sao
    # lidos por toda sessao: como dep, uma edicao neles (ex: /ai-context)
    # invalidaria todas as fases da auditoria.
    *.md|*.MD|*.markdown) return 1 ;;
  esac
  [ -f "$p" ] || return 1
  SEC_NORM="$p"
  return 0
}

# Cache de sha256 por caminho (stdin: um caminho por linha). Um unico
# sha256sum para todos os que faltam; arquivo ausente fica "" (= mudado).
sec_sha_fill() {
  local p l i
  local -a todo=() hs=()
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ -z "${SEC_SHA[$p]:-}" ] || continue
    SEC_SHA[$p]=""
    if [ -f "$p" ] && [ -r "$p" ]; then todo+=("$p"); fi
  done
  [ "${#todo[@]}" -gt 0 ] || return 0
  mapfile -t hs < <(printf '%s\0' "${todo[@]}" | xargs -0 sha256sum -- 2>/dev/null || true)
  if [ "${#hs[@]}" -eq "${#todo[@]}" ]; then
    for ((i = 0; i < ${#todo[@]}; i++)); do
      l="${hs[$i]#\\}"
      SEC_SHA[${todo[$i]}]="${l:0:64}"
    done
  else
    # saida desalinhada (arquivo ilegivel no meio): um por um
    for p in "${todo[@]}"; do
      l=$(sha256sum < "$p" 2>/dev/null) || l=""
      SEC_SHA[$p]="${l:0:64}"
    done
  fi
  return 0
}

# Caminhos dos where: do findings (cortados no primeiro ":"), um por linha.
sec_where_paths() {
  sec_parse_findings "$1" "$2" | LC_ALL=C awk -F'\037' '
    $1 == "REC" {
      n = split($6, w, ",")
      for (i = 1; i <= n; i++) {
        p = w[i]; gsub(/`/, "", p); sub(/:.*/, "", p); gsub(/^[ \t]+|[ \t]+$/, "", p)
        if (p != "") print p
      }
    }' || true
}

# Arquivos lidos pela sessao (engine claude): eventos tool_use "name":"Read"
# do transcript JSONL da sessao; file_path com os escapes JSON decodificados
# (\uXXXX inclusive pares substitutos: nome de arquivo pode ter emoji). Um
# caminho (absoluto) por linha.
sec_read_paths() {
  LC_ALL=C awk '
    function hexv(h,   i, c, v) {
      v = 0
      for (i = 1; i <= length(h); i++) {
        c = index("0123456789abcdef", tolower(substr(h, i, 1)))
        if (c == 0) return -1
        v = v * 16 + c - 1
      }
      return v
    }
    function u8(cp) {
      if (cp < 128) return sprintf("%c", cp)
      if (cp < 2048) return sprintf("%c%c", 192 + int(cp / 64), 128 + cp % 64)
      if (cp < 65536) return sprintf("%c%c%c", 224 + int(cp / 4096), 128 + int(cp / 64) % 64, 128 + cp % 64)
      return sprintf("%c%c%c%c", 240 + int(cp / 262144), 128 + int(cp / 4096) % 64, 128 + int(cp / 64) % 64, 128 + cp % 64)
    }
    function unjson(s,   o, n, c, cp, lo) {
      o = ""
      while ((n = index(s, "\\")) > 0) {
        o = o substr(s, 1, n - 1)
        c = substr(s, n + 1, 1)
        if (c == "u") {
          cp = hexv(substr(s, n + 2, 4)); s = substr(s, n + 6)
          if (cp >= 55296 && cp <= 56319 && substr(s, 1, 2) == "\\u") {
            lo = hexv(substr(s, 3, 4))
            if (lo >= 56320 && lo <= 57343) { cp = 65536 + (cp - 55296) * 1024 + (lo - 56320); s = substr(s, 7) }
          }
          if (cp > 0) o = o u8(cp)
        } else {
          if (c == "n") o = o "\n"
          else if (c == "t") o = o "\t"
          else if (c == "r") o = o "\r"
          else o = o c
          s = substr(s, n + 2)
        }
      }
      return o s
    }
    index($0, "\"Read\"") == 0 { next }
    {
      line = $0
      while (match(line, /"name"[ \t]*:[ \t]*"Read"([^{}]|[{][^{}]*[}])*"input"[ \t]*:[ \t]*[{][^{}]*[}]/)) {
        obj = substr(line, RSTART, RLENGTH)
        line = substr(line, RSTART + RLENGTH)
        sub(/^.*"input"[ \t]*:[ \t]*[{]/, "", obj)
        if (match(obj, /"file_path"[ \t]*:[ \t]*"([^"\\]|\\.)*"/)) {
          fp = substr(obj, RSTART, RLENGTH)
          sub(/^"file_path"[ \t]*:[ \t]*"/, "", fp); sub(/"$/, "", fp)
          print unjson(fp)
        }
      }
    }' "$@" 2>/dev/null || true
}

# Transcript JSONL da sessao do claude que gravou <log>: o session_id do
# resultado JSON, procurado em <config>/projects/*/<id>.jsonl (o nome da pasta
# do projeto e derivado do cwd pela engine; procurar pelo id nao depende disso).
sec_claude_transcript() {
  local log_file="$1" sid root
  sid=$(grep -oE '"session_id"[[:space:]]*:[[:space:]]*"[0-9a-f-]{36}"' "$log_file" 2> /dev/null \
    | tail -n 1 | grep -oE '[0-9a-f-]{36}') || return 0
  [ -n "$sid" ] || return 0
  root="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"
  [ -d "$root" ] || return 0
  find "$root" -mindepth 2 -maxdepth 2 -type f -name "$sid.jsonl" -print -quit 2> /dev/null || true
}

# Arquivos que a sessao do codex leu: todo acesso passa pelo shell, entao sao
# as palavras dos comandos dos blocos `exec` do transcript que nomeiam um
# arquivo existente. Sobra (um arquivo so procurado com rg) so reanalisa mais;
# glob e expansao de chaves nao entram (a analise ainda tem o corpo e o where:).
sec_codex_read_paths() {
  LC_ALL=C awk '
    $0 == "exec" { inexec = 1; next }
    inexec && (/^ (succeeded|exited|failed|declined)/ || /^(codex|tokens used|exec)$/) { inexec = 0 }
    inexec {
      line = $0
      sub(/ in \/[^ ]*$/, "", line)
      gsub(/[\047"();|&<>{}=,]/, " ", line)
      n = split(line, w, /[ \t]+/)
      for (i = 1; i <= n; i++) if (w[i] ~ /[A-Za-z0-9]/ && w[i] !~ /^-/ && !(w[i] in seen)) { seen[w[i]] = 1; print w[i] }
    }' "$@" 2> /dev/null || true
}

# Caminhos lidos pelas sessoes dos logs dados, conforme a engine do run.
sec_session_read_paths() {
  local l t
  if [[ "$ENGINE" == "claude" ]]; then
    for l in "$@"; do
      t=$(sec_claude_transcript "$l")
      if [ -n "$t" ]; then sec_read_paths "$t"; fi
    done
  else
    sec_codex_read_paths "$@"
  fi
  return 0
}

# deps.tsv da fase (stdout): (a) citados no corpo + (b) where: do findings +
# (c) lidos pelas sessoes (logs em "$@"), normalizados, unicos,
# "<caminho>\t<sha256>" ordenado por caminho. O sha vem do cache do inicio do
# run quando existe: arquivo mudado no meio do run invalida no proximo.
sec_phase_deps() {
  local num="$1" findings="$2" p l
  shift 2
  local -a cand=() logs=() out=()
  local -A seen=()
  for l in "$@"; do
    if [ -f "$l" ]; then logs+=("$l"); fi
  done
  mapfile -t cand < <(
    printf '%s' "${SX_A[$num]:-}"
    if [ -f "$findings" ]; then sec_where_paths "$findings" "$num"; fi
    if [ "${#logs[@]}" -gt 0 ]; then sec_session_read_paths "${logs[@]}"; fi
  )
  for p in "${cand[@]}"; do
    sec_norm_dep "$p" || continue
    [ -z "${seen[$SEC_NORM]+x}" ] || continue
    seen[$SEC_NORM]=1
    out+=("$SEC_NORM")
  done
  # Fase de dependencias: a saida do deps-audit.sh (fora *.stderr) tambem e
  # dep — o sec_norm_dep barra .spec/, entao entra aqui. Advisory novo,
  # sumido ou mudado = fase reanalisada. Lockfiles entram pelo Onde:/where:.
  if sec_is_deps_phase "$num"; then
    while IFS= read -r p; do
      [ -n "$p" ] && [ -z "${seen[$p]+x}" ] || continue
      seen[$p]=1
      out+=("$p")
    done < <(sec_deps_outputs)
  fi
  [ "${#out[@]}" -gt 0 ] || return 0
  sec_sha_fill < <(printf '%s\n' "${out[@]}")
  for p in "${out[@]}"; do
    if [ -n "${SEC_SHA[$p]:-}" ]; then printf '%s\t%s\n' "$p" "${SEC_SHA[$p]}"; fi
  done | LC_ALL=C sort
  return 0
}

# Blocos CHECK do findings, um arquivo por ID em <dir>/<ID>: a linha CHECK e
# as linhas indentadas que vem depois dela (o que o parse le).
sec_split_blocks() {
  LC_ALL=C awk -v dir="$2" '
    { sub(/\r$/, "") }
    /^CHECK[ \t]/ {
      if (cur != "") close(cur)
      cur = ""
      if (match($0, /^CHECK [GEF][0-9]+:/)) {
        cur = dir "/" substr($0, 7, RLENGTH - 7)
        print > cur
      }
      next
    }
    /^[^ \t]/ { if (cur != "") close(cur); cur = ""; next }
    cur != "" && /^[ \t]/ { print >> cur }
  ' "$1" 2>/dev/null || true
}

# Arquiva no store os checks de uma fase verde, a partir do
# results de 9 colunas ja gravado.
# sec_archive_phase <phase_file> <num> <titulo> <deps_file> <analisado_em> [engine]
sec_archive_phase() {
  local phase_file="$1" num="$2" title="$3" deps_file="$4" at="$5" engine="${6:-$ENGINE}"
  local res findings blkdir line id v ev nota ck ow sev dh poc tmp ev_s poc_s n=0
  res=$(sec_results_file "$phase_file")
  findings=$(sec_findings_file "$phase_file")
  [ -f "$res" ] || return 0
  mkdir -p "$SEC_STORE"
  blkdir="$SEC_STORE/.blocks.$$"
  rm -rf "$blkdir"; mkdir -p "$blkdir"
  sec_split_blocks "$findings" "$blkdir"
  while IFS= read -r line || [ -n "$line" ]; do
    IFS=$'\037' read -r id v ev nota ck ow sev dh poc <<< "${line//$'\t'/$'\037'}" || true
    [ -n "$ck" ] && [ "$ck" != "-" ] || continue
    if [ ! -f "$blkdir/$id" ]; then
      warn "Phase $num: bloco CHECK $id ausente no findings — $id nao arquivado (sera reanalisado)"
      continue
    fi
    tmp="$SEC_STORE/.tmp-$ck.$$"
    rm -rf "$tmp"; mkdir -p "$tmp"
    cp -f "$blkdir/$id" "$tmp/block.md"
    ev_s="-"; poc_s="-"
    if [ "$ev" != "-" ] && [ -f "$AUDIT_DIR/$ev" ]; then cp -f "$AUDIT_DIR/$ev" "$tmp/evidence.log"; ev_s="evidence.log"; fi
    if [ "$poc" != "-" ] && [ -f "$AUDIT_DIR/$poc" ]; then cp -f "$AUDIT_DIR/$poc" "$tmp/poc.sh"; poc_s="poc.sh"; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$v" "$ev_s" "$nota" "$ow" "$sev" "$poc_s" > "$tmp/result.tsv"
    cp -f "$deps_file" "$tmp/deps.tsv"
    sec_access_of "$num" "$id"
    if [ -n "$SEC_ACC" ]; then printf '%s\n' "$SEC_ACC" > "$tmp/access"; else : > "$tmp/access"; fi
    printf 'prompt_version\t%s\nanalisado_em\t%s\ntitulo_fase\t%s\nengine\t%s\n' \
      "$SEC_PROMPT_VERSION" "$at" "$title" "$engine" > "$tmp/meta"
    rm -rf "${SEC_STORE:?}/$ck"
    mv -f "$tmp" "$SEC_STORE/$ck"
    n=$((n + 1))
  done < "$res"
  rm -rf "$blkdir"
  log "Store: $n check(s) da Phase $num arquivado(s) em $SEC_STORE/"
  return 0
}

# Quais fases sao reaproveitaveis do store: SEC_REUSE[num]=1 e
# SEC_REUSE_AT[num] = analisado_em mais recente dos checks dela. Le o store
# sem fork (redirecionamento) e calcula os sha256 de todos os deps num unico
# sha256sum: 208 fases precisam ser rapidas.
sec_compute_reuse() {
  SEC_REUSE=(); SEC_REUSE_AT=()
  if [ "$AUDIT_FULL" -eq 1 ]; then
    log "--full: store ignorado — todas as fases serao reanalisadas (e arquivadas de novo)"
    return 0
  fi
  # --from/--to so delimitam a faixa do run: o store continua valendo dentro
  # dela, para a auditoria poder ser feita em pedacos (parar e retomar a
  # mesma faixa nao reanalisa o que ja terminou). Reanalise forcada = --full.
  [ -d "$SEC_STORE" ] || return 0

  local num id ck st k v line p ok maxat pv at
  local -A cok=() c_at=() c_paths=()
  local -a want=() dl=() acand=() acur=()

  for num in "${SEC_PHASE_NUMS[@]}"; do
    for id in ${SX_IDS[$num]:-}; do
      ck="${SX_CK[$num:$id]:-}"
      [ -n "$ck" ] || continue
      [ -z "${cok[$ck]+x}" ] || continue
      cok[$ck]=0
      st="$SEC_STORE/$ck"
      [ -f "$st/meta" ] && [ -f "$st/result.tsv" ] && [ -f "$st/block.md" ] \
        && [ -f "$st/deps.tsv" ] && [ -f "$st/access" ] || continue
      pv=""; at=""
      while IFS=$'\t' read -r k v || [ -n "$k" ]; do
        case "$k" in
          prompt_version) pv="$v" ;;
          analisado_em)   at="$v" ;;
        esac
      done < "$st/meta"
      [ "$pv" = "$SEC_PROMPT_VERSION" ] || continue
      line=""
      IFS= read -r -d '' line < "$st/access" || true
      sec_access_of "$num" "$id"
      [ "${line%$'\n'}" = "$SEC_ACC" ] || continue
      mapfile -t dl < "$st/deps.tsv"
      c_paths[$ck]=$'\n'
      for line in "${dl[@]}"; do
        want+=("${line%%$'\t'*}")
        c_paths[$ck]+="${line%%$'\t'*}"$'\n'
      done
      want+=("$st/deps.tsv")
      cok[$ck]=1; c_at[$ck]="$at"
    done
  done

  if [ "${#want[@]}" -gt 0 ]; then sec_sha_fill < <(printf '%s\n' "${want[@]}"); fi

  for ck in "${!cok[@]}"; do
    [ "${cok[$ck]}" = 1 ] || continue
    mapfile -t dl < "$SEC_STORE/$ck/deps.tsv"
    for line in "${dl[@]}"; do
      if [ "${SEC_SHA[${line%%$'\t'*}]:-}" != "${line#*$'\t'}" ]; then cok[$ck]=0; break; fi
    done
  done

  for num in "${SEC_PHASE_NUMS[@]}"; do
    [ -n "${SX_IDS[$num]:-}" ] || continue
    acur=()
    mapfile -t acand <<< "${SX_A[$num]:-}"
    for p in "${acand[@]}"; do
      if sec_norm_dep "$p"; then acur+=("$SEC_NORM"); fi
    done
    # fase de dependencias: todo arquivo de saida de hoje tem de estar nos deps
    # guardados (arquivo novo = reanalise; sumido/mudado cai no sha acima)
    if sec_is_deps_phase "$num"; then
      while IFS= read -r p; do
        if [ -n "$p" ]; then acur+=("$p"); fi
      done < <(sec_deps_outputs)
    fi
    ok=1; maxat=""
    for id in ${SX_IDS[$num]}; do
      ck="${SX_CK[$num:$id]:-}"
      if [ -z "$ck" ] || [ "${cok[$ck]:-0}" != 1 ]; then ok=0; break; fi
      for p in "${acur[@]}"; do
        if [[ "${c_paths[$ck]}" != *$'\n'"$p"$'\n'* ]]; then ok=0; break 2; fi
      done
      if [[ "${c_at[$ck]}" > "$maxat" ]]; then maxat="${c_at[$ck]}"; fi
    done
    if [ "$ok" -eq 1 ]; then SEC_REUSE[$num]=1; SEC_REUSE_AT[$num]="$maxat"; fi
  done
  return 0
}

# Materializa uma fase reaproveitavel a partir do store: findings (IDs atuais,
# inclusive a linha poc:), poc/<ID>.sh, evidence/<ID>.reused.log, results de 9
# colunas, .progress e o painel (seq). Nenhuma sessao de engine.
sec_restore_phase() {
  local num="$1" file="$2" title="$3" seq="${4:-}"
  local findings res tmpf tmpr id ck st old first line v evs nota ow sev pocs ev poc dh idx
  local -a blk=()
  findings=$(sec_findings_file "$file"); res=$(sec_results_file "$file")
  mkdir -p "$AUDIT_DIR/findings" "$AUDIT_DIR/poc" "$AUDIT_DIR/evidence" "$AUDIT_DIR/results"
  tmpf="$findings.$$.tmp"; tmpr="$res.$$.tmp"
  printf '# Findings: Phase %s — %s\n' "$num" "$title" > "$tmpf"
  : > "$tmpr"
  for id in ${SX_IDS[$num]}; do
    ck="${SX_CK[$num:$id]}"; st="$SEC_STORE/$ck"
    mapfile -t blk < "$st/block.md"
    first="${blk[0]:-}"
    if ! [[ "$first" =~ ^CHECK\ ([GEF][0-9]+): ]]; then rm -f "$tmpf" "$tmpr"; return 1; fi
    old="${BASH_REMATCH[1]}"
    {
      printf 'CHECK %s:%s\n' "$id" "${first#"CHECK $old:"}"
      for line in "${blk[@]:1}"; do printf '%s\n' "${line//poc\/$old.sh/poc/$id.sh}"; done
    } >> "$tmpf"
    line=""
    IFS= read -r line < "$st/result.tsv" || true
    IFS=$'\037' read -r v evs nota ow sev pocs <<< "${line//$'\t'/$'\037'}" || true
    ev="-"; poc="-"
    if [ "$evs" != "-" ] && [ -f "$st/evidence.log" ]; then
      cp -f "$st/evidence.log" "$AUDIT_DIR/evidence/$id.reused.log"; ev="evidence/$id.reused.log"
    fi
    if [ "$pocs" != "-" ] && [ -f "$st/poc.sh" ]; then
      cp -f "$st/poc.sh" "$AUDIT_DIR/poc/$id.sh"; poc="poc/$id.sh"
    fi
    dh="${SEC_SHA[$st/deps.tsv]:-}"
    if [ -z "$dh" ]; then dh=$(sha256sum < "$st/deps.tsv"); fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$id" "$v" "$ev" "$nota" "$ck" "$ow" "$sev" "${dh:0:16}" "$poc" >> "$tmpr"
    idx="${SX_IDX[$num:$id]:-}"
    if [ -n "$idx" ] && [ -n "$seq" ]; then
      case "$v" in
        CLEAN|NA) sec_task_status "$seq" "$idx" done ;;
        *)        sec_task_status "$seq" "$idx" finding ;;
      esac
    fi
  done
  # findings de outra analise (ex: run que falhou depois) sai do caminho, sem sumir
  if [ -f "$findings" ] && ! cmp -s "$tmpf" "$findings"; then mv -f "$findings" "$findings.prev"; fi
  mv -f "$tmpf" "$findings"
  mv -f "$tmpr" "$res"
  is_phase_done "$file" || mark_phase_done "$file"
  return 0
}
