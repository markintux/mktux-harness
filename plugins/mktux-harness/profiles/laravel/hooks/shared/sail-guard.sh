#!/usr/bin/env bash
#
# sail-guard.sh — hook PreToolUse (Bash). Identico em .claude/hooks e .codex/hooks.
#
# Origem: bc-harness (beerandcodeteam/beer-and-code-harness).
# Claude Code e Codex compartilham o contrato: exit 2 + stderr bloqueia a chamada.
#
# Se o projeto atual usa Laravel Sail (vendor/bin/sail presente), bloqueia
# comandos que rodariam PHP/DB no host — onde geralmente nao ha PHP instalado
# ou o banco/redis so existe dentro do container — e devolve ao agente o
# comando equivalente via Sail. Evita o loop de "php artisan migrate" falhando
# repetidamente por connection refused.
#
# Entrada: JSON do hook no stdin ({ cwd, tool_input.command, ... }).
# Saida:   exit 0 = deixa passar; exit 2 = bloqueia (stderr vai para o agente).
# Sem parser JSON disponivel (jq/python3), falha aberto: nao bloqueia nada.

set -u

INPUT="$(cat)"

# --- pre-filtro barato: roda em todo Bash call, sai cedo se nao ha suspeito
case "$INPUT" in
  *php*|*artisan*|*composer*|*vendor/bin/*|*mysql*|*mariadb*|*psql*|*redis-cli*) ;;
  *) exit 0 ;;
esac

# --- extrai cwd e command do JSON (jq > python3 > falha aberto)
if command -v jq > /dev/null 2>&1; then
  CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // empty')
  CMD=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty')
elif command -v python3 > /dev/null 2>&1; then
  CWD=$(printf '%s' "$INPUT" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("cwd",""))')
  CMD=$(printf '%s' "$INPUT" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("tool_input",{}).get("command",""))')
else
  exit 0
fi
[ -z "$CMD" ] && exit 0

# --- detecta Sail: sobe do cwd ate a raiz procurando vendor/bin/sail
# O Codex nao envia `cwd` no payload do PreToolUse (o Claude envia). Sem ele,
# ancora na raiz do git e so entao cai pro $PWD.
if [ -z "${CWD:-}" ]; then
  CWD=$(git rev-parse --show-toplevel 2>/dev/null || echo "$PWD")
fi

SAIL_ROOT=""
dir="$CWD"
while [ -n "$dir" ] && [ "$dir" != "/" ]; do
  if [ -f "$dir/vendor/bin/sail" ]; then
    SAIL_ROOT="$dir"
    break
  fi
  dir=$(dirname "$dir")
done
[ -z "$SAIL_ROOT" ] && exit 0

# --- quebra o comando em segmentos (&&, ||, |, ; e quebras de linha)
# Separador dentro de aspas NAO separa. Um padrao de regex com alternancia, por
# exemplo `grep -E "foo|artisan bar"`, e um comando so; quebrar no separador
# inventava um segmento comecando por "artisan " e disparava falso positivo.
# Corpo de heredoc e dado, nao comando: `cat > x.sh <<'EOF'` grava um script
# (que pode rodar dentro de um container) e `git commit -m "$(cat <<'EOF'`
# grava texto. Num run real, a trava barrou o script de diagnostico de um
# sandbox e mandou usar o wrapper do ambiente de dev. Excecao: o corpo que um
# shell le (`bash <<EOF`, `sh -s <<EOF`) roda no host e continua checado.
SEGMENTS=$(printf '%s' "$CMD" | awk '
  # primeira palavra do segmento, sem sudo nem VAR=valor, e um shell?
  function reads_script(s,    w) {
    sub(/^[ \t({]+/, "", s)
    sub(/^sudo[ \t]+/, "", s)
    while (match(s, /^[A-Za-z_][A-Za-z0-9_]*=[^ \t]*[ \t]+/)) s = substr(s, RLENGTH + 1)
    w = s
    sub(/[ \t].*$/, "", w)
    sub(/^.*\//, "", w)
    return (w ~ /^(ba|da|z|k|a)?sh$/)
  }
  BEGIN { sq = 0; dq = 0; hd = ""; nhd = "" }
  hd != "" {
    line = $0
    if (hdt) sub(/^\t+/, "", line)
    if (line == hd) hd = ""
    next
  }
  {
    if (NR > 1) { printf ";" }
    n = length($0); seg = ""
    for (i = 1; i <= n; i++) {
      c = substr($0, i, 1)
      if (c == "\\" && dq && i < n) { c = c substr($0, ++i, 1); printf "%s", c; seg = seg c; continue }
      if (c == "\047" && !dq) { sq = !sq; printf "%s", c; seg = seg c; continue }
      if (c == "\042" && !sq) { dq = !dq; printf "%s", c; seg = seg c; continue }
      if (!sq && !dq && (c == ";" || c == "\174" || c == "&")) { printf ";"; seg = ""; continue }
      # inicio de heredoc: << (nao <<<), fora de aspas simples; dentro de aspas
      # duplas so numa substituicao de comando ("$(cat <<EOF")
      if (c == "<" && !sq && nhd == "" && substr($0, i, 2) == "<<" && substr($0, i + 2, 1) != "<" &&
          (i == 1 || substr($0, i - 1, 1) != "<") && (!dq || index(seg, "$(") > 0)) {
        j = i + 2; t = 0
        if (substr($0, j, 1) == "-") { t = 1; j++ }
        while (substr($0, j, 1) == " " || substr($0, j, 1) == "\t") j++
        w = ""
        while (j <= n) {
          d = substr($0, j, 1)
          if (d == " " || d == "\t" || d == ";" || d == "\174" || d == "&" || d == "<" || d == ">" || d == "(" || d == ")") break
          w = w d; j++
        }
        gsub(/\\/, "", w); gsub("\047", "", w); gsub("\042", "", w)
        if (w != "" && !reads_script(seg)) { nhd = w; nhdt = t }
      }
      printf "%s", c; seg = seg c
    }
    if (nhd != "") { hd = nhd; hdt = nhdt; nhd = "" }
  }
')

OFFENDER=""
SUGGESTION=""
IFS=';' read -ra PARTS <<< "$SEGMENTS"
for part in "${PARTS[@]}"; do
  # trim + remove prefixos que nao mudam o veredito (sudo, VAR=valor)
  seg=$(printf '%s' "$part" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  seg=$(printf '%s' "$seg" | sed -E 's/^(sudo[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*//')
  [ -z "$seg" ] && continue

  # ja esta no Sail ou dentro de docker exec? passa
  case "$seg" in
    sail\ *|./vendor/bin/sail*|vendor/bin/sail*|*docker\ compose\ exec*|*docker-compose\ exec*|*docker\ exec*) continue ;;
  esac

  rest=""
  case "$seg" in
    php\ artisan\ *)          rest="artisan ${seg#php artisan }" ;;
    php[0-9.]*\ artisan\ *)   rest="artisan ${seg#* artisan }" ;;
    php|php\ *)               rest="php ${seg#php}" ;;
    php[0-9.]*\ *)            rest="php ${seg#* }" ;;
    ./artisan\ *|artisan\ *)  rest="artisan ${seg#*artisan }" ;;
    composer|composer\ *)     rest="composer ${seg#composer}" ;;
    ./vendor/bin/*)           rest="bin ${seg#./vendor/bin/}" ;;
    vendor/bin/*)             rest="bin ${seg#vendor/bin/}" ;;
    mysql|mysql\ *)           rest="mysql" ;;
    mariadb|mariadb\ *)       rest="mariadb" ;;
    psql|psql\ *)             rest="psql" ;;
    redis-cli|redis-cli\ *)   rest="redis" ;;
    *) continue ;;
  esac

  OFFENDER="$seg"
  # normaliza espacos duplicados do rest
  SUGGESTION="./vendor/bin/sail $(printf '%s' "$rest" | sed 's/[[:space:]]\{1,\}/ /g; s/^ //; s/ $//')"
  break
done

[ -z "$OFFENDER" ] && exit 0

# Sessao de auditoria (ralph --audit): nada roda no ambiente de dev. Mandar o
# comando para o Sail levaria a analise ao banco de dev; quem executa e o ralph,
# no sandbox aprovado, depois da sessao.
case "${RALPH_SESSION_MODE:-}" in
  audit|audit-verify)
    cat >&2 << EOF
BLOQUEADO pelo sail-guard: sessao de auditoria (ralph --audit).
Comando "$OFFENDER" nao roda aqui, nem pelo Sail: o ambiente de dev nao entra na auditoria.
Leia o codigo e escreva o PoC em .spec/security/audit/poc/<ID>.sh; o ralph o executa no sandbox.
EOF
    exit 2
    ;;
esac

cat >&2 << EOF
BLOQUEADO pelo sail-guard: este projeto usa Laravel Sail ($SAIL_ROOT/vendor/bin/sail existe).
Comando "$OFFENDER" rodaria no HOST, onde PHP/banco/redis podem nao existir — e vai falhar (connection refused, php not found).
Use o equivalente via Sail:
  $SUGGESTION
Se os containers nao estiverem de pe, suba antes com: ./vendor/bin/sail up -d
EOF
exit 2
