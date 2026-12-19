#!/usr/bin/env bash
#
# test-layout.sh — checa o layout do plugin: todo caminho que um manifest, um
# perfil ou uma skill cita existe; os hooks, pelo dispatcher de perfil, ainda se
# comportam; o mktux-profile.sh responde o que os agents perguntam; e o core nao
# cita nome de stack fora de profiles/ e do registro de perfis.
#
# A test-ralph.sh cobre o ralph.sh; nada cobria hooks nem skills. Um hook movido
# sem atualizar o hooks.json some calado (o engine so loga o erro), e um
# references/*.md citado que nao existe faz a skill seguir sem as convencoes.
#
# Uso: scripts/test-layout.sh   (exit 0 = tudo verde)

set -uo pipefail

PLUGIN="$(cd "$(dirname "$0")/.." && pwd)"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

ok()     { PASS=$((PASS + 1)); echo -e "  ${GREEN}ok${NC}   $1"; }
bad()    { FAIL=$((FAIL + 1)); echo -e "  ${RED}FAIL${NC} $1"; }
header() { echo -e "\n${YELLOW}== $1${NC}"; }

assert_eq() {
  local expected="$1" actual="$2" msg="$3"
  if [ "$expected" = "$actual" ]; then ok "$msg"; else bad "$msg (esperado '$expected', veio '$actual')"; fi
}

assert_contains() {
  local haystack_file="$1" needle="$2" msg="$3"
  if grep -qF -- "$needle" "$haystack_file"; then ok "$msg"; else bad "$msg (nao achou '$needle')"; fi
}

# ---------------------------------------------------------------------------
# 1. Todo script citado nos manifests de hook existe
# ---------------------------------------------------------------------------
header "1. caminhos dos manifests de hook"
for manifest in "$PLUGIN/hooks/hooks.json" "$PLUGIN/hooks/codex-hooks.json"; do
  name="${manifest#"$PLUGIN/"}"
  paths=$(grep -oE '\$\{(CLAUDE_)?PLUGIN_ROOT\}/[^"\\]+' "$manifest" | sed -E 's#^\$\{(CLAUDE_)?PLUGIN_ROOT\}/##' | sort -u)
  if [ -z "$paths" ]; then
    bad "$name: nenhum caminho de script encontrado"
    continue
  fi
  while IFS= read -r p; do
    if [ -f "$PLUGIN/$p" ]; then ok "$name -> $p"; else bad "$name -> $p (nao existe)"; fi
  done <<< "$paths"
done

# Eventos do contrato (scripts/lib/profile.sh). Um evento com erro de digitacao
# no manifest nunca casa com o perfil e o hook some calado.
EVENTS="pre-bash claude-post-edit codex-stop"
for manifest in "$PLUGIN/hooks/hooks.json" "$PLUGIN/hooks/codex-hooks.json"; do
  name="${manifest#"$PLUGIN/"}"
  events=$(grep -oE 'profile-hook\.sh\\" [A-Za-z0-9_-]+' "$manifest" | awk '{print $2}')
  while IFS= read -r e; do
    [ -z "$e" ] && continue
    if [[ " $EVENTS " == *" $e "* ]]; then ok "$name: evento $e"; else bad "$name: evento desconhecido '$e' (contrato: $EVENTS)"; fi
  done <<< "$events"
done

# O dispatcher so acha o script de um evento pelo profile_hook do perfil.
for profile_sh in "$PLUGIN"/profiles/*/profile.sh; do
  pname=$(basename "$(dirname "$profile_sh")")
  for event in $EVENTS; do
    rel=$( . "$profile_sh" && profile_hook "$event" )
    [ -z "$rel" ] && continue
    if [ -f "$PLUGIN/profiles/$pname/$rel" ]; then ok "perfil $pname: $event -> $rel"; else bad "perfil $pname: $event -> $rel (nao existe)"; fi
  done
done

# ---------------------------------------------------------------------------
# 2. Todo references/*.md citado numa skill existe ao lado dela
# ---------------------------------------------------------------------------
header "2. references citadas pelas skills"
# A referencia mora ao lado da skill que a cita. Unica excecao: o roteador
# `plan` cita o template do brief "ao lado daquela skill" (plan-feature-brief).
ref_owner() { if [ "$1" = plan ]; then echo plan-feature-brief; else echo "$1"; fi; }

for skill in "$PLUGIN"/skills/*/SKILL.md; do
  name=$(basename "$(dirname "$skill")")
  refs=$(grep -oE 'references/[A-Za-z0-9._-]+\.md' "$skill" | sort -u)
  [ -z "$refs" ] && continue
  owner=$(ref_owner "$name")
  while IFS= read -r r; do
    if [ -f "$PLUGIN/skills/$owner/$r" ]; then
      ok "$name -> $owner/$r"
    else
      bad "$name -> $owner/$r (nao existe)"
    fi
  done <<< "$refs"
done

# Agents (so Claude) leem arquivos do plugin por ${CLAUDE_PLUGIN_ROOT}. Caminho
# com variavel ($p = perfil) e resolvido em runtime; o fixo tem que existir.
for agent in "$PLUGIN"/agents/*.md; do
  aname=$(basename "$agent" .md)
  paths=$(grep -oE '\$\{CLAUDE_PLUGIN_ROOT\}/[A-Za-z0-9._/$-]+' "$agent" | sed 's#^\${CLAUDE_PLUGIN_ROOT}/##' | grep -v '\$' | sort -u)
  [ -z "$paths" ] && continue
  while IFS= read -r p; do
    if [ -f "$PLUGIN/$p" ]; then ok "agent $aname -> $p"; else bad "agent $aname -> $p (nao existe)"; fi
  done <<< "$paths"
done

# ---------------------------------------------------------------------------
# 3. Nenhuma referencia aos caminhos antigos dos hooks Laravel
# ---------------------------------------------------------------------------
header "3. sem caminho antigo de hook Laravel"
# O caminho novo (profiles/laravel/hooks/...) contem o antigo como sufixo: so
# conta como antigo o `hooks/` que nao vem logo depois de `laravel/`. O
# profile.sh cita os scripts relativos ao proprio perfil — esse e o caminho novo.
old='(shared/sail-guard|claude/pint-and-test|codex/pint-and-test)'
stale=$(grep -rnE "(^|[^l])/hooks/$old|(^|[^/])hooks/$old" "$PLUGIN" \
          --exclude="$(basename "$0")" --exclude=profile.sh || true)
if [ -z "$stale" ]; then
  ok "nenhum caminho antigo"
else
  bad "caminho antigo ainda citado:"
  printf '%s\n' "$stale" | sed 's/^/         /'
fi

# ---------------------------------------------------------------------------
# 4. Hooks pelo dispatcher de perfil (o caminho real: hooks.json -> dispatcher)
# ---------------------------------------------------------------------------
header "4. hooks pelo dispatcher de perfil"
DISPATCH="$PLUGIN/hooks/shared/profile-hook.sh"
if ! command -v jq > /dev/null 2>&1; then
  echo "  (sem jq: smoke dos hooks pulado — os hooks dependem dele)"
else
  # Laravel com Sail, Laravel sem Sail de pe, projeto sem perfil, e Laravel numa
  # subpasta de monorepo.
  sail_proj="$TMP/sail-proj"
  mkdir -p "$sail_proj/vendor/bin" && touch "$sail_proj/artisan" "$sail_proj/vendor/bin/sail"
  laravel_proj="$TMP/laravel-proj"
  mkdir -p "$laravel_proj" && touch "$laravel_proj/artisan" && git -C "$laravel_proj" init -q
  plain_proj="$TMP/plain-proj"
  mkdir -p "$plain_proj" && git -C "$plain_proj" init -q
  mono="$TMP/mono"
  mkdir -p "$mono/backend/vendor/bin" "$mono/backend/app" && touch "$mono/backend/artisan" "$mono/backend/vendor/bin/sail"

  guard_in() { jq -nc --arg cwd "$1" --arg cmd "$2" '{cwd: $cwd, tool_input: {command: $cmd}}'; }
  pre_bash() { # pre_bash <cwd> <cmd> -> exit code; stderr em $TMP/guard.err
    local rc=0
    guard_in "$1" "$2" | bash "$DISPATCH" pre-bash 2> "$TMP/guard.err" > /dev/null || rc=$?
    echo "$rc"
  }

  # pre-bash -> sail-guard
  assert_eq 2 "$(pre_bash "$sail_proj" "php artisan migrate")" "pre-bash: php artisan no host de projeto Sail -> bloqueia"
  assert_contains "$TMP/guard.err" "./vendor/bin/sail artisan migrate" "pre-bash: sugere a forma via Sail"
  assert_eq 0 "$(pre_bash "$sail_proj" "./vendor/bin/sail artisan migrate")" "pre-bash: comando ja via Sail -> passa"
  assert_eq 0 "$(pre_bash "$plain_proj" "php artisan migrate")" "pre-bash: projeto sem perfil -> passa"
  assert_eq 2 "$(pre_bash "$mono/backend/app" "php artisan migrate")" "pre-bash: Laravel em subpasta de monorepo -> bloqueia"
  assert_eq 0 "$(pre_bash "$mono" "php artisan migrate")" "pre-bash: raiz do monorepo, fora do Laravel -> passa"
  # Corpo de heredoc e dado; o corpo que um shell le roda no host.
  nl=$'\n'
  assert_eq 0 "$(pre_bash "$sail_proj" "cat > /tmp/x.sh <<'EOF'${nl}php -r 'echo 1;'${nl}php artisan migrate${nl}EOF")" "pre-bash: heredoc que grava script -> passa"
  assert_eq 0 "$(pre_bash "$sail_proj" "git commit -m \"\$(cat <<'EOF'${nl}php artisan migrate no texto${nl}EOF${nl})\"")" "pre-bash: heredoc em substituicao de comando -> passa"
  assert_eq 0 "$(pre_bash "$sail_proj" "cat <<-EOF > x${nl}	php artisan migrate${nl}	EOF")" "pre-bash: heredoc <<- com tab -> passa"
  assert_eq 2 "$(pre_bash "$sail_proj" "cat > x <<'EOF'${nl}echo oi${nl}EOF${nl}php artisan migrate")" "pre-bash: comando depois do heredoc -> bloqueia"
  assert_eq 2 "$(pre_bash "$sail_proj" "bash <<'EOF'${nl}php artisan migrate${nl}EOF")" "pre-bash: heredoc lido por shell -> bloqueia"
  assert_eq 2 "$(pre_bash "$sail_proj" "sudo FOO=1 /bin/sh -s <<EOF${nl}composer install${nl}EOF")" "pre-bash: heredoc lido por shell com prefixos -> bloqueia"
  assert_eq 2 "$(pre_bash "$sail_proj" "cat <<< \"x\"${nl}php artisan migrate")" "pre-bash: here-string nao abre heredoc -> bloqueia"
  assert_eq 2 "$(pre_bash "$sail_proj" "echo \"a << b\"${nl}php artisan migrate")" "pre-bash: << dentro de aspas, fora de \$( -> bloqueia"

  # claude-post-edit -> pint-and-test (Claude): fora de .php ou sem Sail de pe, nunca bloqueia
  edit_in() { jq -nc --arg f "$1" '{tool_input: {file_path: $f}}'; }
  post_edit() { # post_edit <projeto> <arquivo> -> exit code
    local rc=0
    edit_in "$1/$2" | CLAUDE_PROJECT_DIR="$1" bash "$DISPATCH" claude-post-edit > /dev/null 2>&1 || rc=$?
    echo "$rc"
  }
  assert_eq 0 "$(post_edit "$laravel_proj" src/app.ts)" "claude-post-edit: arquivo nao-PHP -> passa"
  assert_eq 0 "$(post_edit "$laravel_proj" app/Foo.php)" "claude-post-edit: PHP sem Sail de pe -> passa"
  assert_eq 0 "$(post_edit "$plain_proj" app/Foo.php)" "claude-post-edit: projeto sem perfil -> passa"

  # codex-stop -> pint-and-test (Codex): o Codex le JSON do stdout do Stop
  codex_stop() { # codex_stop <projeto> -> stdout (exit code em $TMP/stop.rc)
    local rc=0 out
    out=$(cd "$1" && echo '{"stop_hook_active": false}' | env -u CLAUDE_PROJECT_DIR bash "$DISPATCH" codex-stop 2> /dev/null) || rc=$?
    echo "$rc" > "$TMP/stop.rc"
    printf '%s' "$out"
  }
  assert_eq '{"continue": true}' "$(codex_stop "$laravel_proj")" "codex-stop: Laravel sem Sail de pe -> continue, sem block"
  assert_eq 0 "$(cat "$TMP/stop.rc")" "codex-stop: exit 0"
  assert_eq "" "$(codex_stop "$plain_proj")" "codex-stop: projeto sem perfil -> sem saida"
  assert_eq 0 "$(cat "$TMP/stop.rc")" "codex-stop sem perfil: exit 0"

  # Dispatcher dos manifests e chamadas diretas: verificacao nao pode formatar,
  # testar ou pedir continuacao, mesmo com Sail disponivel e teste alterado.
  hook_proj="$TMP/hook-mode"
  mkdir -p "$hook_proj/vendor/bin" "$hook_proj/tests"
  touch "$hook_proj/artisan" "$hook_proj/tests/ExampleTest.php"
  git -C "$hook_proj" init -q
  cat > "$hook_proj/vendor/bin/sail" <<'SAIL'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOOK_CALLS"
if [ "${1:-}" = ps ]; then echo Up; fi
if [ "${1:-}" = artisan ]; then exit 1; fi
SAIL
  chmod +x "$hook_proj/vendor/bin/sail"
  for mode in verify judge audit audit-verify; do
    calls="$TMP/hook-$mode.calls"
    : > "$calls"
    out=$(cd "$hook_proj" && echo '{"stop_hook_active":false}' |
      RALPH_SESSION_MODE="$mode" HOOK_CALLS="$calls" bash "$DISPATCH" codex-stop)
    assert_eq "" "$out" "$mode: codex dispatcher nao bloqueia"
    edit_in "$hook_proj/tests/ExampleTest.php" |
      RALPH_SESSION_MODE="$mode" HOOK_CALLS="$calls" CLAUDE_PROJECT_DIR="$hook_proj" \
      bash "$DISPATCH" claude-post-edit > /dev/null 2>&1
    (cd "$hook_proj" && echo '{"stop_hook_active":false}' |
      RALPH_SESSION_MODE="$mode" HOOK_CALLS="$calls" \
      bash "$PLUGIN/profiles/laravel/hooks/codex/pint-and-test.sh") > /dev/null
    edit_in "$hook_proj/tests/ExampleTest.php" |
      RALPH_SESSION_MODE="$mode" HOOK_CALLS="$calls" CLAUDE_PROJECT_DIR="$hook_proj" \
      bash "$PLUGIN/profiles/laravel/hooks/claude/pint-and-test.sh" > /dev/null 2>&1
    assert_eq 0 "$(wc -l < "$calls" | tr -d ' ')" "$mode: nenhum formatter ou teste por dispatcher ou direto"
    assert_eq 2 "$(RALPH_SESSION_MODE="$mode" pre_bash "$sail_proj" 'php artisan migrate')" "$mode: guarda de seguranca segue ativa"
  done
  # Sessao da auditoria: o guard bloqueia sem mandar o comando para o Sail (a
  # analise nao roda nada no ambiente de dev; quem roda PoC e o ralph).
  RALPH_SESSION_MODE=audit pre_bash "$sail_proj" 'php artisan migrate' > /dev/null
  assert_contains "$TMP/guard.err" "sessao de auditoria" "audit: guard explica que a sessao e de auditoria"
  assert_not_contains "$TMP/guard.err" "sail artisan" "audit: guard nao sugere rodar pelo Sail"
  calls="$TMP/hook-impl.calls"; : > "$calls"
  (cd "$hook_proj" && echo '{"stop_hook_active":false}' |
    RALPH_SESSION_MODE=impl HOOK_CALLS="$calls" bash "$DISPATCH" codex-stop) > /dev/null
  assert_contains "$calls" "bin pint" "impl: hook codex continua executando"
  : > "$calls"
  edit_in "$hook_proj/tests/ExampleTest.php" |
    HOOK_CALLS="$calls" CLAUDE_PROJECT_DIR="$hook_proj" \
    bash "$DISPATCH" claude-post-edit > /dev/null 2>&1 || true
  assert_contains "$calls" "bin pint" "sem modo: hook claude continua executando"

  # reread-guard: so com RALPH_LOADED_DOCS (sessao do ralph). Bloqueia leitura
  # de instrucao que a engine ja carregou; nao mexe em busca, edicao nem escrita.
  rr="$TMP/reread-proj"
  mkdir -p "$rr/.ai/guidelines" "$rr/src/sub" && git -C "$rr" init -q
  touch "$rr/AGENTS.md" "$rr/.ai/guidelines/app.md" "$rr/src/a.txt"
  RR_DOCS=$'AGENTS.md\t\n.ai/guidelines/app.md\tAGENTS.md'
  rr_bash() { # rr_bash <cmd> [cwd] -> exit code do dispatcher (pre-bash)
    RALPH_LOADED_DOCS="$RR_DOCS" RALPH_REREAD_LOG="$TMP/reread.log" RALPH_PHASE_NUM=3 \
      RALPH_PHASE_ATTEMPT=2 RALPH_SESSION_MODE=impl pre_bash "${2:-$rr}" "$1"
  }
  rr_read() { # rr_read <file_path> [cwd] -> exit code do hook Read do Claude
    local rc=0
    jq -nc --arg f "$1" --arg cwd "${2:-$rr}" '{cwd: $cwd, tool_input: {file_path: $f}}' \
      | RALPH_LOADED_DOCS="$RR_DOCS" bash "$PLUGIN/hooks/shared/reread-guard.sh" 2> "$TMP/guard.err" || rc=$?
    echo "$rc"
  }
  : > "$TMP/reread.log"
  assert_eq 0 "$(pre_bash "$rr" 'cat AGENTS.md')" "reread: fora do ralph -> passa"
  assert_eq 2 "$(rr_bash 'cat AGENTS.md')" "reread: cat AGENTS.md -> bloqueia"
  assert_contains "$TMP/guard.err" "BLOQUEADO pelo reread-guard do ralph: AGENTS.md ja esta no seu contexto" "reread: diz o motivo"
  assert_contains "$TMP/guard.err" "rg -n '<termo>' AGENTS.md" "reread: sugere a busca pontual"
  assert_eq 2 "$(rr_bash 'sed -n 1,120p ./AGENTS.md')" "reread: sed -n com ./ -> bloqueia"
  assert_eq 2 "$(rr_bash "head -80 $rr/AGENTS.md")" "reread: caminho absoluto -> bloqueia"
  assert_eq 2 "$(rr_bash $'git status --short\ncat src/a.txt .ai/guidelines/app.md')" "reread: leitura no meio de um script de varias linhas -> bloqueia"
  assert_contains "$TMP/guard.err" "espelhado dentro de AGENTS.md" "reread: arquivo espelhado cita onde ja esta"
  assert_eq 2 "$(rr_bash "bash -lc 'cat AGENTS.md'")" "reread: dentro de bash -lc -> bloqueia"
  assert_eq 2 "$(rr_bash 'cat ../../AGENTS.md' "$rr/src/sub")" "reread: relativo a subpasta -> bloqueia"
  assert_eq 0 "$(rr_bash 'cat ../../AGENTS.md.bak' "$rr/src/sub")" "reread: outro arquivo -> passa"
  assert_eq 0 "$(rr_bash 'rg -n "regra" AGENTS.md')" "reread: rg pontual -> passa"
  assert_eq 0 "$(rr_bash 'grep -n "cat AGENTS.md" notes.txt')" "reread: nome entre aspas de outro comando -> passa"
  assert_eq 0 "$(rr_bash "sed -i 's/a/b/' AGENTS.md")" "reread: sed -i edita -> passa"
  assert_eq 0 "$(rr_bash 'cat > AGENTS.md <<EOF')" "reread: escrita com cat > -> passa"
  assert_eq 0 "$(rr_bash 'cat src/a.txt')" "reread: arquivo do codigo -> passa"
  assert_eq "3	2	impl	AGENTS.md" "$(head -n 1 "$TMP/reread.log")" "reread: bloqueio vai para o log do ralph"
  assert_eq 6 "$(wc -l < "$TMP/reread.log" | tr -d ' ')" "reread: um registro por bloqueio"
  arr=$(jq -nc --arg cwd "$rr" '{cwd: $cwd, tool_input: {command: ["bash", "-lc", "cat AGENTS.md"]}}' \
    | RALPH_LOADED_DOCS="$RR_DOCS" bash "$DISPATCH" pre-bash > /dev/null 2>&1; echo $?)
  assert_eq 2 "$arr" "reread: comando em array (bash -lc) -> bloqueia"
  assert_eq 2 "$(rr_read "$rr/AGENTS.md")" "reread: Read do Claude no AGENTS.md -> bloqueia"
  assert_eq 2 "$(rr_read ".ai/guidelines/app.md")" "reread: Read relativo do arquivo espelhado -> bloqueia"
  assert_eq 0 "$(rr_read "$rr/src/a.txt")" "reread: Read de codigo -> passa"
  assert_eq 2 "$(RALPH_LOADED_DOCS="$RR_DOCS" pre_bash "$sail_proj" 'php artisan migrate')" "reread: guard do perfil segue depois da trava"
fi

# ---------------------------------------------------------------------------
# 5. mktux-profile.sh: o que os agents perguntam sobre o projeto
# ---------------------------------------------------------------------------
header "5. mktux-profile.sh"
MP="$PLUGIN/scripts/mktux-profile.sh"
fx="$TMP/fx"
mkdir -p "$fx/sail/vendor/bin" "$fx/sail/app/Http" "$fx/comp" "$fx/bare" "$fx/node" "$fx/node-check" "$fx/none" \
         "$fx/node-version/node_modules" "$fx/node-nested" "$fx/node-pytool" \
         "$fx/mono repo/backend/vendor/bin" "$fx/mono repo/backend/app"
touch "$fx/sail/artisan" "$fx/comp/artisan" "$fx/bare/artisan" "$fx/mono repo/backend/artisan"
printf '#!/bin/sh\n' > "$fx/sail/vendor/bin/sail"
chmod +x "$fx/sail/vendor/bin/sail"
cp "$fx/sail/vendor/bin/sail" "$fx/mono repo/backend/vendor/bin/sail"
printf '{ "scripts": { "test": "phpunit" } }\n' > "$fx/comp/composer.json"
printf '{ "scripts": { "test": "vitest" } }\n' > "$fx/node/package.json"
printf '{ "scripts": { "check": "tsc && vitest" }, "devDependencies": { "vitest": "1" } }\n' > "$fx/node-check/package.json"
printf '{ "scripts": { "test": "vitest" }, "devDependencies": { "check": "1" } }\n' > "$fx/node-nested/package.json"
printf '{ "scripts": { "test": "vitest" } }\n' > "$fx/node-pytool/package.json"
printf '[tool.ruff]\nline-length = 100\n' > "$fx/node-pytool/pyproject.toml"
touch "$fx/node-check/package-lock.json"
cp "$fx/node-check/package.json" "$fx/node-version/package.json"
printf '24.21.0\n' > "$fx/node-version/.node-version"
# Python: pytest.ini, ou pyproject.toml com [tool.pytest...]. pyproject sem
# config de pytest nao basta (pode ser so empacotamento).
mkdir -p "$fx/py-ini" "$fx/py-proj" "$fx/py-pytestonly" "$fx/py-noconf" "$fx/py-uv" "$fx/py-poetry"
printf '[pytest]\ntestpaths = tests\n' > "$fx/py-ini/pytest.ini"
printf '[project]\nname = "x"\n\n[tool.pytest.ini_options]\ntestpaths = ["tests"]\n' > "$fx/py-proj/pyproject.toml"
printf '[tool.pytest.ini_options]\ntestpaths = ["tests"]\n' > "$fx/py-pytestonly/pyproject.toml"
printf '[project]\nname = "x"\n\n[tool.ruff]\nline-length = 100\n' > "$fx/py-noconf/pyproject.toml"
# Com lock do uv/poetry o pytest mora no virtualenv do projeto, nao no host.
cat > "$fx/py-uv/pyproject.toml" <<'EOF'
[project]
name = "x"

[project.optional-dependencies]
"dev" = [
  "pytest>=8",
]

[tool.pytest.ini_options]
testpaths = ["tests"]
EOF
touch "$fx/py-uv/uv.lock"
cp "$fx/py-ini/pytest.ini" "$fx/py-poetry/pytest.ini" && touch "$fx/py-poetry/poetry.lock"

mp() { env -u RALPH_TEST_CMD bash "$MP" --dir "$fx/$1" "${@:2}" 2> /dev/null; }

assert_eq "laravel" "$(mp sail name)" "name: artisan -> laravel"
assert_eq "vendor/bin/sail artisan test --compact" "$(mp sail test-cmd)" "test-cmd: Laravel com Sail"
assert_eq "composer test" "$(mp comp test-cmd)" "test-cmd: Laravel sem Sail, com composer test"
assert_eq "php artisan test" "$(mp bare test-cmd)" "test-cmd: Laravel sem Sail nem composer test"
assert_eq "node" "$(mp node name)" "name: package.json -> node"
assert_eq "npm test" "$(mp node test-cmd)" "test-cmd: Node com scripts.test"
assert_eq "npm run check" "$(mp node-check test-cmd)" "test-cmd: Node prefere o gate scripts.check"
assert_eq "npm test" "$(mp node-nested test-cmd)" "test-cmd: chave check fora de scripts nao engana o perfil"
assert_eq "node" "$(mp node-pytool name)" "name: pyproject apenas de ferramenta nao toma projeto Node"
assert_eq "pytest" "$(mp py-ini test-cmd)" "test-cmd: Python com pytest.ini -> pytest"
assert_eq "python" "$(mp py-proj name)" "name: pyproject.toml -> python"
assert_eq "pytest" "$(mp py-proj test-cmd)" "test-cmd: Python com [tool.pytest] no pyproject -> pytest"
assert_eq "python" "$(mp py-pytestonly name)" "name: pyproject apenas com config pytest -> python"
rc=0; mp py-noconf test-cmd > /dev/null || rc=$?
assert_eq 1 "$rc" "test-cmd: pyproject sem config de pytest -> nada resolvido"
assert_eq "uv run pytest" "$(mp py-uv test-cmd)" "test-cmd: Python com uv.lock -> uv run pytest"
assert_eq "poetry run pytest" "$(mp py-poetry test-cmd)" "test-cmd: Python com poetry.lock -> poetry run pytest"
rc=0; mp none test-cmd > /dev/null || rc=$?
assert_eq 1 "$rc" "test-cmd: nada resolvido -> exit 1"
assert_eq "cd $(printf '%q' "$fx/sail") && vendor/bin/sail artisan test --compact" "$(mp sail/app/Http test-cmd)" \
  "test-cmd: de uma subpasta, roda na raiz do perfil"
assert_eq "laravel" "$(mp "mono repo/backend/app" name)" "name: Laravel em subpasta de monorepo (com espaco)"
rc=0; mp "mono repo" name > /dev/null || rc=$?
assert_eq 1 "$rc" "name: raiz do monorepo nao herda o perfil da subpasta"
assert_eq "make t" "$(RALPH_TEST_CMD="make t" bash "$MP" --dir "$fx/sail" test-cmd)" "test-cmd: RALPH_TEST_CMD (sessao do ralph) vence"
assert_eq "$PLUGIN/profiles/laravel/hooks/shared/sail-guard.sh" "$(mp sail hook pre-bash)" "hook: evento -> script do perfil"
rc=0; mp sail hook evento-inexistente > /dev/null || rc=$?
assert_eq 1 "$rc" "hook: evento sem script -> exit 1"
mp sail notes test-runner > "$TMP/notes.out"
assert_contains "$TMP/notes.out" "Sail is not running" "notes: perfil com notas para o agent -> conteudo"
mp node notes test-runner > "$TMP/notes.out"
assert_contains "$TMP/notes.out" "separator" "notes: Node ensina passagem de argumentos do npm"
mp py-proj notes test-runner > "$TMP/notes.out"
assert_contains "$TMP/notes.out" "pytest syntax" "notes: Python ensina arquivo e filtro do pytest"

# Preflight nao prepara ambiente: para antes da 1a sessao e diz qual setup falta.
preflight() { # preflight <perfil> <projeto> <comando> -> exit code; stderr em $TMP/preflight.err
  local rc=0
  (
    cd "$2" || exit 1
    # shellcheck disable=SC1090
    . "$PLUGIN/profiles/$1/profile.sh"
    fail() { echo "$*" >&2; }
    profile_preflight "$3"
  ) 2> "$TMP/preflight.err" || rc=$?
  echo "$rc"
}

# node e npm falsos, e um PATH so com o que o preflight chama: o resultado nao
# depende de a maquina ter Node (o Linux desta suite nao tem; o apt poe npm em
# /usr/bin, e ai "npm ausente" nunca reprovava).
mkdir -p "$TMP/node-bin" "$TMP/npm-bin" "$TMP/core-bin"
cat > "$TMP/node-bin/node" <<'EOF'
#!/bin/sh
echo "${NODE_FAKE_MAJOR:-22}"
EOF
printf '#!/bin/sh\nexit 0\n' > "$TMP/npm-bin/npm"
chmod +x "$TMP/node-bin/node" "$TMP/npm-bin/npm"
for t in basename sed grep; do ln -s "$(command -v "$t")" "$TMP/core-bin/$t"; done
NODE_PATH_OK="$TMP/node-bin:$TMP/npm-bin:$TMP/core-bin"

assert_eq 1 "$(PATH="$NODE_PATH_OK" preflight node "$fx/node-check" "npm run check")" "preflight Node: dependencias ausentes -> aborta"
assert_contains "$TMP/preflight.err" "npm ci" "preflight Node: lockfile -> sugere npm ci"
mkdir -p "$fx/node-check/node_modules"
assert_eq 0 "$(PATH="$NODE_PATH_OK" preflight node "$fx/node-check" "npm run check")" "preflight Node: dependencias presentes -> passa"

assert_eq 1 "$(PATH="$TMP/core-bin" preflight node "$fx/node" "npm test")" \
  "preflight Node: node ausente -> aborta"
assert_contains "$TMP/preflight.err" "node nao esta no PATH" "preflight Node: explica node ausente"
assert_eq 1 "$(PATH="$TMP/node-bin:$TMP/core-bin" preflight node "$fx/node" "npm test")" \
  "preflight Node: npm ausente -> aborta"
assert_contains "$TMP/preflight.err" "npm nao esta no PATH" "preflight Node: explica npm ausente"
assert_eq 1 "$(PATH="$NODE_PATH_OK" NODE_FAKE_MAJOR=22 preflight node "$fx/node-version" "npm run check")" \
  "preflight Node: major diferente do .node-version -> aborta"
assert_contains "$TMP/preflight.err" "pede Node 24" "preflight Node: informa o major exigido"
assert_eq 0 "$(PATH="$NODE_PATH_OK" NODE_FAKE_MAJOR=24 preflight node "$fx/node-version" "npm run check")" \
  "preflight Node: major do projeto -> passa"

mkdir -p "$TMP/bin"
cat > "$TMP/bin/uv" <<'EOF'
#!/bin/sh
[ "${UV_OK:-0}" = 1 ]
EOF
chmod +x "$TMP/bin/uv"
PATH="$TMP/bin:$PATH" assert_eq 1 "$(PATH="$TMP/bin:$PATH" preflight python "$fx/py-uv" "uv run pytest")" \
  "preflight Python: pytest fora do ambiente uv -> aborta"
assert_contains "$TMP/preflight.err" "uv sync --extra dev" "preflight Python: extra dev -> instrucao exata"
PATH="$TMP/bin:$PATH" UV_OK=1 assert_eq 0 "$(PATH="$TMP/bin:$PATH" UV_OK=1 preflight python "$fx/py-uv" "uv run pytest")" \
  "preflight Python: ambiente uv pronto -> passa"
assert_eq 0 "$(PATH="$TMP/bin:$PATH" preflight python "$fx/py-uv" "uv run unittest")" \
  "preflight Python: override sem pytest nao exige o extra dev"
assert_eq 1 "$(PATH="/usr/bin:/bin" preflight python "$fx/py-poetry" "poetry run pytest")" \
  "preflight Python: poetry ausente -> aborta"
assert_contains "$TMP/preflight.err" "poetry nao esta no PATH" "preflight Python: explica poetry ausente"

# ---------------------------------------------------------------------------
# 6. Core sem nome de stack
# ---------------------------------------------------------------------------
header "6. core sem nome de stack"
# Convencao de stack mora em profiles/<nome>/ e em skills/*/references/<nome>.md.
# Citada no core, vaza para projeto de outro stack (o Laravel vazava no plano
# de um projeto Node). Unica excecao: o registro de perfis, num .md, entre
# <!-- perfis --> e <!-- /perfis -->. `composer` fica de fora de proposito: e
# manifest, par de npm e cargo nas listas que cobrem varios stacks.
STACK_TERMS='laravel|artisan|sail|php[a-z]*|pint|pest|eloquent|blade|livewire|inertia|horizon'
CORE_SKIP=''

# core_stack_leaks <raiz do plugin> -> "arquivo:linha:texto" de cada nome de
# stack fora do bloco de perfis, e "arquivo: bloco ... sem fechamento" (bloco
# aberto liberaria o resto do arquivo).
core_stack_leaks() {
  local root="$1" f rel
  while IFS= read -r f; do
    rel="${f#"$root/"}"
    case " $CORE_SKIP " in *" $rel "*) continue ;; esac
    if [[ "$rel" =~ ^skills/[^/]+/references/([^/]+)\.md$ ]] && [ -d "$root/profiles/${BASH_REMATCH[1]}" ]; then
      continue
    fi
    if awk '/^<!-- perfis -->$/{f=1} /^<!-- \/perfis -->$/{f=0} END{exit !f}' "$f"; then
      echo "$rel: bloco <!-- perfis --> sem fechamento"
    fi
    awk '/^<!-- perfis -->$/{f=1} {print (f ? "" : $0)} /^<!-- \/perfis -->$/{f=0}' "$f" \
      | grep -nwiE "$STACK_TERMS" | awk -v f="$rel" '{print f ":" $0}'
  done < <(find "$root/skills" "$root/agents" "$root/hooks" "$root/scripts" \
             -type f ! -name '.*' ! -name 'test-*.sh' 2> /dev/null | LC_ALL=C sort)
}

leaks=$(core_stack_leaks "$PLUGIN")
if [ -z "$leaks" ]; then
  ok "nenhum nome de stack fora de profiles/, references de perfil e bloco de perfis"
else
  bad "nome de stack no core:"
  printf '%s\n' "$leaks" | sed 's/^/         /'
fi

# Todo reference citado num bloco de perfis leva o nome de um perfil existente:
# sem profiles/<nome>/ nao ha deteccao, e a linha do registro nunca casa.
while IFS= read -r skill; do
  name=$(basename "$(dirname "$skill")")
  refs=$(awk '/^<!-- perfis -->$/{f=1} f{print} /^<!-- \/perfis -->$/{f=0}' "$skill" \
           | grep -oE 'references/[A-Za-z0-9._-]+\.md' | sort -u)
  [ -z "$refs" ] && continue
  while IFS= read -r r; do
    pname=$(basename "$r" .md)
    if [ -d "$PLUGIN/profiles/$pname" ]; then ok "$name: bloco de perfis -> profiles/$pname"; else bad "$name: bloco de perfis cita $r, sem profiles/$pname/"; fi
  done <<< "$refs"
done < <(find "$PLUGIN/skills" -name SKILL.md | sort)

for skill in ai-context plan-database-schema plan-project-phases review-phases security-recon security-sandbox security-triage; do
  assert_contains "$PLUGIN/skills/$skill/SKILL.md" \
    '**nao leia nenhum' \
    "$skill: sem marcador nao abre reference de perfil"
done

# O proprio guard: pega o vazamento, poupa o bloco de perfis, o reference de
# perfil e a fixture de teste, e acusa bloco sem fechamento.
gx="$TMP/guard"
mkdir -p "$gx/skills/a/references" "$gx/profiles/laravel" "$gx/agents" "$gx/scripts"
printf 'linha neutra\nRode php artisan test.\n<!-- perfis -->\n| Laravel | `artisan` |\n<!-- /perfis -->\n' > "$gx/skills/a/SKILL.md"
printf 'Sail no reference do perfil\n' > "$gx/skills/a/references/laravel.md"
printf 'Sail num template\n' > "$gx/skills/a/references/template.md"
printf '<!-- perfis -->\nLaravel\n' > "$gx/agents/aberto.md"
printf '# Laravel na fixture\n' > "$gx/scripts/test-x.sh"
assert_eq "agents/aberto.md: bloco <!-- perfis --> sem fechamento
skills/a/SKILL.md:2:Rode php artisan test.
skills/a/references/template.md:1:Sail num template" "$(core_stack_leaks "$gx")" "guard: acha vazamento, poupa o permitido, acusa bloco aberto"

# ---------------------------------------------------------------------------
# 7. log-tokens conta os subagents
# ---------------------------------------------------------------------------
# Subagent grava transcript/rollout proprio; o do pai nao inclui o consumo dele.
# Num run real eram 28 subagents, +26% de input fora do tokens.jsonl.
header "7. log-tokens conta os subagents"

# Codex: pai, filho, neto, um filho de outra sessao e um rollout anterior ao pai.
cx="$TMP/codex" && mkdir -p "$cx/sessions/2026/09/19" "$cx/repo"
git -C "$cx/repo" init -q
rollout() { # <hora> <id> <parent|-> <input>
  local src='"exec"'
  [ "$3" != "-" ] && src="{\"subagent\":{\"thread_spawn\":{\"parent_thread_id\":\"$3\",\"depth\":1}}}"
  printf '%s\n' \
    "{\"timestamp\":\"t\",\"type\":\"session_meta\",\"payload\":{\"id\":\"$2\",\"source\":$src}}" \
    '{"type":"turn_context","payload":{"model":"gpt-x"}}' \
    "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":1,\"cached_input_tokens\":0,\"output_tokens\":1,\"total_tokens\":2}}}}" \
    "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":$4,\"cached_input_tokens\":0,\"output_tokens\":1,\"total_tokens\":$(($4 + 1))}}}}" \
    > "$cx/sessions/2026/09/19/rollout-2026-09-19T$1-$2.jsonl"
}
rollout 20-00-00 old-kid    pai -   5
rollout 21-00-00 pai        -       100
rollout 21-01-00 filho      pai     20
rollout 21-02-00 neto       filho   3
rollout 21-03-00 outro      -       7
rollout 21-04-00 alheio     outro   9
printf '%s\n' '{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":1,"total_tokens":101}}}}' \
  >> "$cx/sessions/2026/09/19/rollout-2026-09-19T21-00-00-pai.jsonl"
(cd "$cx/repo" && echo '{"session_id":"pai"}' | CODEX_HOME="$cx" bash "$PLUGIN/hooks/codex/log-tokens.sh")
assert_eq "pai - 100
filho pai 20
neto filho 3" "$(jq -r '"\(.session_id) \(.parent // "-") \(.input)"' "$cx/repo/.harness/tokens.jsonl")" \
  "codex: pai, filho e neto com o ultimo token_count; ignora outra arvore e rollout anterior"

# Claude: transcript principal + <transcript>/subagents/agent-*.jsonl
cl="$TMP/claude" && mkdir -p "$cl/proj" "$cl/t/sess/subagents"
msg() { printf '{"type":"assistant","message":{"model":"%s","usage":{"input_tokens":%s,"output_tokens":1}}}\n' "$1" "$2"; }
{ msg opus 10; msg opus 5; } > "$cl/t/sess.jsonl"
{ msg haiku 3; msg haiku 4; } > "$cl/t/sess/subagents/agent-abc.jsonl"
echo "{\"transcript_path\":\"$cl/t/sess.jsonl\",\"session_id\":\"sess\"}" \
  | CLAUDE_PROJECT_DIR="$cl/proj" bash "$PLUGIN/hooks/claude/log-tokens.sh"
assert_eq "sess - opus 15
abc sess haiku 7" "$(jq -r '"\(.session_id) \(.parent // "-") \(.model) \(.input)"' "$cl/proj/.harness/tokens.jsonl")" \
  "claude: sessao e subagent, cada um com a propria soma"

# Sessao do ralph: fase, ciclo e modo em cada linha, subagent incluido. Fora do
# ralph, nenhum campo a mais.
assert_eq "- - -" "$(jq -r '"\(.ralph_phase // "-") \(.ralph_cycle // "-") \(.ralph_mode // "-")"' "$cl/proj/.harness/tokens.jsonl" | sort -u)" \
  "fora do ralph: sem campos do ralph"
rm -f "$cl/proj/.harness/tokens.jsonl" "$cx/repo/.harness/tokens.jsonl"
echo "{\"transcript_path\":\"$cl/t/sess.jsonl\",\"session_id\":\"sess\"}" \
  | RALPH_PHASE_NUM=3 RALPH_PHASE_ATTEMPT=2 RALPH_SESSION_MODE=impl CLAUDE_PROJECT_DIR="$cl/proj" \
    bash "$PLUGIN/hooks/claude/log-tokens.sh"
assert_eq "sess 3 2 impl
abc 3 2 impl" "$(jq -r '"\(.session_id) \(.ralph_phase) \(.ralph_cycle) \(.ralph_mode)"' "$cl/proj/.harness/tokens.jsonl")" \
  "claude: linha do ralph leva fase, ciclo e modo (subagent incluido)"
(cd "$cx/repo" && echo '{"session_id":"pai"}' | RALPH_PHASE_NUM=11 RALPH_PHASE_ATTEMPT=0 RALPH_SESSION_MODE=verify \
  CODEX_HOME="$cx" bash "$PLUGIN/hooks/codex/log-tokens.sh")
assert_eq "11 0 verify number" "$(jq -r '"\(.ralph_phase) \(.ralph_cycle) \(.ralph_mode) \(.ralph_phase | type)"' "$cx/repo/.harness/tokens.jsonl" | sort -u)" \
  "codex: fase e ciclo numericos, modo do gate 3"

# A mesma fase em dois runs tem identidades distintas. Stop repetido nao
# duplica snapshots; a finalizacao recupera um transcript mesmo sem Stop.
header "7b. telemetria por run e reconciliacao"
tel="$PLUGIN/scripts/telemetry.py"
printf '# plano\n' > "$cx/repo/plan.md"
for rid in run-a run-b; do
  python3 "$tel" init --root "$cx/repo" --run-id "$rid" --plan "$cx/repo/plan.md" \
    --version 0.12.0 --engine codex --model requested --effort low \
    --verify-model verifier --verify-effort low
  assert_eq partial "$(jq -r '.summary.status' "$cx/repo/.harness/runs/$rid.json")" \
    "$rid: run iniciado ja sinaliza consumo incompleto"
  (cd "$cx/repo" && echo '{"session_id":"pai"}' | RALPH_RUN_ID="$rid" \
    RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl CODEX_HOME="$cx" \
    bash "$PLUGIN/hooks/codex/log-tokens.sh")
done
(cd "$cx/repo" && echo '{"session_id":"pai"}' | RALPH_RUN_ID=run-a \
  RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl CODEX_HOME="$cx" \
  bash "$PLUGIN/hooks/codex/log-tokens.sh")
assert_eq 3 "$(jq -r 'select(.ralph_run_id == "run-a") | .session_id' "$cx/repo/.harness/tokens.jsonl" | wc -l | tr -d ' ')" \
  "Stop repetido: pai e dois filhos uma vez cada"
assert_eq 3 "$(jq -r 'select(.ralph_run_id == "run-b") | .session_id' "$cx/repo/.harness/tokens.jsonl" | wc -l | tr -d ' ')" \
  "mesma fase e ciclo em outro run separados"
printf '%s\n' '{"type":"session_meta","payload":{"id":"pai"}}' \
  '{"type":"assistant","session_id":"absence"}' > "$cx/repo/engine.log"
RALPH_RUN_ID=run-a RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl CODEX_HOME="$cx" \
  python3 "$tel" record --root "$cx/repo" --run-id run-a --engine codex --log "$cx/repo/engine.log" --rc 124
printf '%s\n' '{"type":"session_meta","payload":{"id":"outro"}}' \
  '{"type":"assistant","session_id":"absence"}' > "$cx/repo/engine-2.log"
RALPH_RUN_ID=run-a RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl CODEX_HOME="$cx" \
  python3 "$tel" record --root "$cx/repo" --run-id run-a --engine codex --log "$cx/repo/engine-2.log" --rc 0
RALPH_RUN_ID=run-a RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl CODEX_HOME="$cx" \
  python3 "$tel" record --root "$cx/repo" --run-id run-a --engine codex --log "$cx/repo/engine-2.log" --rc 0
python3 "$tel" summary --root "$cx/repo" --run-id run-a --finished
python3 "$tel" summary --root "$cx/repo" --run-id run-a --finished
printf '%s\n' '{"ralph_run_id":"run-a","session_id":"pai","vendor":"codex","model":"gpt-x","input":1,"output":1,"cache_read":0}' \
  >> "$cx/repo/.harness/tokens.jsonl"
python3 "$tel" summary --root "$cx/repo" --run-id run-a --finished
assert_eq "complete 139 20 3 0 2 124" "$(jq -r '"\(.summary.status) \(.summary.vendors.codex.input) \(.summary.vendors.codex.cache_read) \(.summary.subagents) \(.summary.missing_attempts) \(.attempts | length) \(.attempts[0].exit_code)"' "$cx/repo/.harness/runs/run-a.json")" \
  "Codex: acumulado resiste a Stop tardio, cache, retries, filhos e timeout"
assert_eq "$(printf 'pai\noutro')" "$(jq -r '.attempts[].session_id' "$cx/repo/.harness/runs/run-a.json")" \
  "tentativas do Codex preservam identidades distintas"
assert_eq "$(jq -r '.plan_sha256' "$cx/repo/.harness/runs/run-a.json")" \
  "$(jq -r '.plan_sha256' "$cx/repo/.harness/runs/run-b.json")" "mesmo plano preservado em dois resumos"
assert_eq 2 "$(find "$cx/repo/.harness/runs" -name 'run-*.json' | wc -l | tr -d ' ')" "resumo anterior sobrevive"

clhome="$TMP/claude-home"; mkdir -p "$clhome/projects/example"
cp "$cl/t/sess.jsonl" "$clhome/projects/example/sess.jsonl"
mkdir -p "$clhome/projects/example/sess/subagents"
cp "$cl/t/sess/subagents/agent-abc.jsonl" "$clhome/projects/example/sess/subagents/"
msg haiku 2 >> "$clhome/projects/example/sess.jsonl"
printf '%s\n' '{"type":"assistant","message":{"model":"opus","usage":{"input_tokens":3,"output_tokens":1,"cache_creation_input_tokens":4,"cache_read_input_tokens":2}}}' >> "$clhome/projects/example/sess.jsonl"
printf '{"type":"assistant","message":' >> "$clhome/projects/example/sess.jsonl"
printf '# plano\n' > "$cl/proj/plan.md"
python3 "$tel" init --root "$cl/proj" --run-id claude-a --plan "$cl/proj/plan.md" \
  --version 0.12.0 --engine claude
printf '{"type":"result","session_id":"sess"}\n' > "$cl/proj/engine.log"
RALPH_RUN_ID=claude-a RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl \
  CLAUDE_CONFIG_DIR="$clhome" python3 "$tel" record --root "$cl/proj" --run-id claude-a \
  --engine claude --log "$cl/proj/engine.log" --rc 1
python3 "$tel" summary --root "$cl/proj" --run-id claude-a --finished
assert_eq "complete 27 4 2 1 1 0" "$(jq -r '"\(.summary.status) \(.summary.vendors.claude.input) \(.summary.vendors.claude.cache_creation) \(.summary.vendors.claude.cache_read) \(.summary.subagents) \(.attempts[0].exit_code) \(.summary.missing_attempts)"' "$cl/proj/.harness/runs/claude-a.json")" \
  "Claude: Stop ausente, dois modelos, cache separado e JSONL truncado"
python3 "$tel" init --root "$cl/proj" --run-id claude-b --plan "$cl/proj/plan.md" --engine claude
echo "{\"transcript_path\":\"$cl/t/sess.jsonl\",\"session_id\":\"sess\"}" |
  RALPH_RUN_ID=claude-b RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl \
  CLAUDE_PROJECT_DIR="$cl/proj" bash "$PLUGIN/hooks/claude/log-tokens.sh"
RALPH_RUN_ID=claude-b RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl \
  CLAUDE_CONFIG_DIR="$TMP/no-claude-home" python3 "$tel" record --root "$cl/proj" --run-id claude-b \
  --engine claude --log "$cl/proj/engine.log" --rc 0
python3 "$tel" summary --root "$cl/proj" --run-id claude-b --finished
assert_eq "complete 0 $cl/t/sess.jsonl" "$(jq -r '"\(.summary.status) \(.summary.missing_attempts) \(.sources.sess)"' "$cl/proj/.harness/runs/claude-b.json")" \
  "Claude: caminho conhecido pelo Stop evita busca global na finalizacao"
python3 "$tel" init --root "$cl/proj" --run-id unknown --plan "$cl/proj/plan.md" --engine claude
: > "$cl/proj/unknown.log"
RALPH_RUN_ID=unknown RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl \
  python3 "$tel" record --root "$cl/proj" --run-id unknown --engine claude --log "$cl/proj/unknown.log" --rc 130
python3 "$tel" summary --root "$cl/proj" --run-id unknown --finished
assert_eq "partial 1 130" "$(jq -r '"\(.summary.status) \(.summary.missing_attempts) \(.attempts[0].exit_code)"' "$cl/proj/.harness/runs/unknown.json")" \
  "interrupcao sem usage aparece parcial, nao zero confirmado"

# A associação por texto aceita apenas um cabeçalho completo com UUID. Prosa
# posterior pode mencionar "session ID absence" sem substituir a sessão real.
codex_header_id=123e4567-e89b-42d3-a456-426614174000
python3 "$tel" init --root "$cx/repo" --run-id codex-header --plan "$cx/repo/plan.md" --engine codex
printf 'OpenAI Codex v0.160.0\n--------\nworkdir: /tmp\nmodel: gpt-x\nSession ID: %s\n--------\nO relatório menciona session ID absence como texto comum.\nSession ID: 123e4567-e89b-42d3-a456-426614174009\n{"type":"assistant","session_id":"absence"}\n' "$codex_header_id" \
  > "$cx/repo/codex-header.log"
RALPH_RUN_ID=codex-header RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl \
  python3 "$tel" record --root "$cx/repo" --run-id codex-header --engine codex \
  --log "$cx/repo/codex-header.log" --rc 1
assert_eq "$codex_header_id" "$(jq -r '.attempts[0].session_id' "$cx/repo/.harness/runs/codex-header.json")" \
  "Codex: cabeçalho do CLI vence prosa, outro cabeçalho e JSON do corpo"

python3 "$tel" init --root "$cx/repo" --run-id body-only --plan "$cx/repo/plan.md" --engine codex
printf 'O log começa com saída da sessão.\nSession ID: 123e4567-e89b-42d3-a456-426614174008\n{"type":"assistant","session_id":"absence"}\n' \
  > "$cx/repo/body-only.log"
RALPH_RUN_ID=body-only RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl \
  python3 "$tel" record --root "$cx/repo" --run-id body-only --engine codex \
  --log "$cx/repo/body-only.log" --rc 1
assert_eq "null partial 1" "$(jq -r '"\(.attempts[0].session_id // "null") \(.summary.status) \(.summary.missing_attempts)"' "$cx/repo/.harness/runs/body-only.json")" \
  "sem cabeçalho do CLI, IDs vistos no corpo não viram identidade"

# Duas identidades válidas no mesmo log tornam a associação ambígua. Mesmo com
# um snapshot candidato único, a tentativa fica sem ID e o resumo, parcial.
python3 "$tel" init --root "$cx/repo" --run-id ambiguous --plan "$cx/repo/plan.md" --engine codex
printf '%s\n' \
  '{"ralph_run_id":"ambiguous","ralph_phase":1,"ralph_cycle":1,"ralph_mode":"impl","session_id":"123e4567-e89b-42d3-a456-426614174001","vendor":"codex","model":"gpt-x","input":9,"output":1,"cache_read":0}' \
  >> "$cx/repo/.harness/tokens.jsonl"
printf 'Session ID: 123e4567-e89b-42d3-a456-426614174001\nSession ID: 123e4567-e89b-42d3-a456-426614174002\n' \
  > "$cx/repo/ambiguous.log"
RALPH_RUN_ID=ambiguous RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl \
  python3 "$tel" record --root "$cx/repo" --run-id ambiguous --engine codex \
  --log "$cx/repo/ambiguous.log" --rc 1
python3 "$tel" summary --root "$cx/repo" --run-id ambiguous
assert_eq "null partial 1" "$(jq -r '"\(.attempts[0].session_id // "null") \(.summary.status) \(.summary.missing_attempts)"' "$cx/repo/.harness/runs/ambiguous.json")" \
  "identidade ambígua não é inferida do único snapshot candidato"

# Claude usa resultado JSON na implementação e no verify; no judge, a saída
# textual é a resposta do modelo e não fornece um cabeçalho de identidade confiável.
claude_header_id=123e4567-e89b-42d3-a456-426614174003
python3 "$tel" init --root "$cl/proj" --run-id claude-structured --plan "$cl/proj/plan.md" --engine claude
printf '{"type":"result","session_id":"%s"}\n{"type":"assistant","session_id":"absence"}\n' "$claude_header_id" \
  > "$cl/proj/claude-structured.log"
RALPH_RUN_ID=claude-structured RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=impl \
  python3 "$tel" record --root "$cl/proj" --run-id claude-structured --engine claude \
  --log "$cl/proj/claude-structured.log" --rc 1
assert_eq "$claude_header_id" "$(jq -r '.attempts[0].session_id' "$cl/proj/.harness/runs/claude-structured.json")" \
  "Claude: evento JSON usa a identidade estruturada"
python3 "$tel" init --root "$cl/proj" --run-id claude-text --plan "$cl/proj/plan.md" --engine claude
printf 'Session ID: %s\nO log cita session ID absence em prosa.\n{"type":"assistant","session_id":"absence"}\n' "$claude_header_id" \
  > "$cl/proj/claude-text.log"
RALPH_RUN_ID=claude-text RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=verify \
  python3 "$tel" record --root "$cl/proj" --run-id claude-text --engine claude \
  --log "$cl/proj/claude-text.log" --rc 0
assert_eq "null partial 1" "$(jq -r '"\(.attempts[0].session_id // "null") \(.summary.status) \(.summary.missing_attempts)"' "$cl/proj/.harness/runs/claude-text.json")" \
  "Claude verify: resposta textual com Session ID não vira metadado"
python3 "$tel" init --root "$cl/proj" --run-id claude-verify-json --plan "$cl/proj/plan.md" --engine claude
printf '{"type":"result","num_turns":3,"session_id":"%s","result":"TASK 1: DONE"}\n' "$claude_header_id" \
  > "$cl/proj/claude-verify-json.log"
RALPH_RUN_ID=claude-verify-json RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=verify \
  python3 "$tel" record --root "$cl/proj" --run-id claude-verify-json --engine claude \
  --log "$cl/proj/claude-verify-json.log" --rc 0
assert_eq "$claude_header_id" "$(jq -r '.attempts[0].session_id' "$cl/proj/.harness/runs/claude-verify-json.json")" \
  "Claude verify: resultado JSON usa a identidade estruturada"
python3 "$tel" init --root "$cl/proj" --run-id claude-judge-json --plan "$cl/proj/plan.md" --engine claude
printf '{"type":"result","session_id":"%s"}\n' "$claude_header_id" > "$cl/proj/claude-judge-json.log"
RALPH_RUN_ID=claude-judge-json RALPH_PHASE_NUM=1 RALPH_PHASE_ATTEMPT=1 RALPH_SESSION_MODE=judge \
  python3 "$tel" record --root "$cl/proj" --run-id claude-judge-json --engine claude \
  --log "$cl/proj/claude-judge-json.log" --rc 0
assert_eq "null" "$(jq -r '.attempts[0].session_id // "null"' "$cl/proj/.harness/runs/claude-judge-json.json")" \
  "Claude judge: resposta textual com cara de JSON nao vira identidade"

# ---------------------------------------------------------------------------
# 8. Auto-checagem de BR do plan-project-phases (Parte 7)
# ---------------------------------------------------------------------------
# O script mora no SKILL.md; roda ele como esta escrito. Com 10+ fases a
# comparacao virava texto ("2" <= "11" falso) e so a fase 1 aparecia. O texto
# da regra sai embaixo: numa faixa, "fases 7" escondia que a BR tambem nomeava
# artefatos de outras fases.
header "8. auto-checagem de BR do plan-project-phases"
br="$TMP/br" && mkdir -p "$br"
awk '/^# Fases que citam/,/^done$/' "$PLUGIN/skills/plan-project-phases/SKILL.md" > "$br/check.sh"
printf '%s\n' '## Business Rules' '' '1. **BR-01 — a:** applies to X' '   and to Y.' '2. **BR-02 — b**' \
  '   - nested detail' '3. **BR-03 — c**, unlike BR-01' '4. **BR-10 — d**' '' 'Prose citing BR-02 again.' \
  > "$br/feature-description.md"
{
  echo "Preambulo cita BR-03, e nao conta."
  for i in $(seq 1 11); do
    echo "## Phase $i: fase $i"
    case $i in
      2) echo "Rules BR-01 through BR-02." ;;
      11) echo "Rules BR-01 and BR-10." ;;
    esac
  done
} > "$br/project-phases.md"
assert_eq "BR-01   fases 2 11
        a: applies to X and to Y.
BR-02   fases 2
        b - nested detail
BR-03   -- nenhuma fase
        c, unlike BR-01
BR-10   fases 11
        d" "$(f="$br/project-phases.md" bash "$br/check.sh")" \
  "fases em ordem numerica com 10+ fases, faixa expandida, preambulo ignorado, texto da regra embaixo"

# ---------------------------------------------------------------------------
# 9. Revisao de consistencia e suite sem duplicacao na skill de project phases
# ---------------------------------------------------------------------------
# Este contrato protege as instrucoes e os exemplos documentados; nao avalia
# semanticamente planos gerados por um modelo (isso pertence a etapa 5).
header "9. contrato de consistencia de project phases"
phase_skill="$PLUGIN/skills/plan-project-phases/SKILL.md"
consistency="$TMP/consistency-review.md"
sed -n '/<!-- consistency-review-start -->/,/<!-- consistency-review-end -->/p' \
  "$phase_skill" > "$consistency"
assert_contains "$consistency" "Nao abra outra sessao nem delegue uma revisao separada" \
  "revisao integrada na geracao, sem sessao extra"
assert_contains "$consistency" "consumidores e testes existentes" \
  "remocoes mapeiam consumidores e testes"
assert_contains "$consistency" "assertions negativas nos testes" \
  "ausencia de uso ativo preserva assertions negativas"
assert_contains "$consistency" "mesmo comando" \
  "fechamento nao repete o comando do Gate 2"
assert_contains "$consistency" "v1_summary" \
  "exemplo sintetico cobre a remocao de payload"
assert_contains "$consistency" "## Phase 5: Remove deprecated digest fields" \
  "exemplo sintetico inclui fase de remocao com teste negativo"
assert_contains "$consistency" 'inclusive `tests/`' \
  "exemplo sintetico distingue busca global de teste negativo"
assert_contains "$consistency" 'Runtime files under `src/` and `lib/`' \
  "exemplo sintetico delimita a busca de ausencia ao codigo ativo"
assert_contains "$consistency" 'pelo `test-runner` o mesmo comando' \
  "exemplo sintetico elimina a suite duplicada"
assert_contains "$phase_skill" "Toda remocao ou renomeacao mapeia consumidores e testes" \
  "checklist final exige revisar consumidores, testes e transicao"
assert_contains "$PLUGIN/skills/plan-project-phases/references/laravel.md" \
  "nao a duplique como task do" \
  "perfil Laravel segue o contrato de suite unica"

assert_contains "$consistency" "### Revisao de planos existentes" \
  "procedimento tambem cobre planos existentes"
assert_contains "$consistency" "Nunca altere automaticamente o plano durante um run" \
  "revisao de plano existente nao modifica o plano durante o run"

# Confira a recomendacao da tabela inteira, nao apenas a regra nova acima: um
# exemplo antigo nao pode mandar eliminar identificadores de testes negativos.
absence_row="$TMP/absence-row.md"
awk '/^\| .*old_key.*DONE \/ INCOMPLETE/ { print }' "$phase_skill" > "$absence_row"
assert_contains "$absence_row" 'negative assertions in `tests/` may name it' \
  "exemplo de task de estado permite testes negativos"
assert_eq 0 "$(grep -cE 'No file.*tests/.*contains the identifier' "$absence_row" || true)" \
  "tabela nao recomenda a busca global contraditoria"

# Use o detector do proprio ralph contra as fases do exemplo. Procurar o
# marcador na skill inteira deixaria passar uma fase de fechamento sem marca.
awk '/^phase_is_check_only\(\) \{/ { on=1 } on { print } on && /^\}/ { exit }' \
  "$PLUGIN/scripts/ralph.sh" > "$TMP/check-only-detector.sh"
for phase in 5 8; do
  awk -v heading="  ## Phase $phase:" '
    index($0, heading)==1 { on=1 }
    on && /^  ```/ { exit }
    on && /^  ## Phase / && index($0, heading)!=1 { exit }
    on { sub(/^  /, ""); print }
  ' "$consistency" > "$TMP/example-phase-$phase.md"
done
if ( . "$TMP/check-only-detector.sh"; PHASES_DIR="$TMP"; phase_is_check_only example-phase-8.md ); then
  ok "ralph reconhece o fechamento sintetico como check-only"
else
  bad "ralph reconhece o fechamento sintetico como check-only"
fi
if ( . "$TMP/check-only-detector.sh"; PHASES_DIR="$TMP"; phase_is_check_only example-phase-5.md ); then
  bad "fase sintetica que altera codigo nao e check-only"
else
  ok "fase sintetica que altera codigo nao e check-only"
fi

# ---------------------------------------------------------------------------
# 10. log-event grava o evento enxuto e gira o arquivo
# ---------------------------------------------------------------------------
# Inteiro, o tool_response de cada Read e de cada suite levou o events.jsonl de
# um projeto real a 146 MB, com linhas de 500 KB que ninguem le.
header "10. log-event enxuto e com rotacao"
ev="$TMP/events" && mkdir -p "$ev"
git -C "$ev" init -q
# A saida grande vai por arquivo (--rawfile), nunca por --arg: no Linux um
# argumento acima de 128 KiB derruba o exec do jq antes do hook rodar.
head -c 300000 /dev/zero | tr '\0' 'x' > "$TMP/big-out.txt"
cmd=$(head -c 5000 /dev/zero | tr '\0' 'y')
jq -nc --rawfile out "$TMP/big-out.txt" --arg cmd "$cmd" \
  '{hook_event_name: "PostToolUse", tool_name: "Bash", tool_input: {command: $cmd}, tool_response: {stdout: $out, exit_code: 0}}' \
  | CLAUDE_PROJECT_DIR="$ev" bash "$PLUGIN/hooks/shared/log-event.sh"
line="$ev/.harness/events.jsonl"
assert_eq 1 "$(wc -l < "$line" | tr -d ' ')" "um evento, uma linha"
[ "$(wc -c < "$line")" -lt 3000 ] && ok "linha enxuta ($(wc -c < "$line" | tr -d ' ') bytes)" || bad "linha enxuta ($(wc -c < "$line" | tr -d ' ') bytes)"
assert_eq "false $(jq -nc --rawfile out "$TMP/big-out.txt" '{stdout: $out, exit_code: 0} | tojson | length') PostToolUse" "$(jq -r '"\(has("tool_response")) \(.tool_response_chars) \(.hook_event_name)"' "$line")" \
  "saida da ferramenta vira so o tamanho"
assert_eq "2000 …(+3000 chars)" "$(jq -r '.tool_input.command | "\(.[0:2000] | length) \(.[2000:])"' "$line")" \
  "string longa cortada com a conta do que saiu"

head -c 21000000 /dev/zero | tr '\0' 'x' > "$line"
echo '{"hook_event_name":"Stop"}' | CLAUDE_PROJECT_DIR="$ev" bash "$PLUGIN/hooks/shared/log-event.sh"
test -f "$line.1" && ok "passou de 20 MB: gira para events.jsonl.1" || bad "passou de 20 MB: gira para events.jsonl.1"
assert_eq "Stop" "$(jq -r '.hook_event_name' "$line")" "arquivo novo so com o evento atual"

echo 'nao e json' | CLAUDE_PROJECT_DIR="$ev" bash "$PLUGIN/hooks/shared/log-event.sh"
assert_eq 0 "$?" "payload invalido nao derruba o hook"

# ---------------------------------------------------------------------------
# 11. Sem nome de projeto real
# ---------------------------------------------------------------------------
header "11. sem nome de projeto real"
# O repo e publico. Incidente de run real entra como "num run real", sem nome de
# projeto, slug de feature, classe ou caminho copiado: em tres meses o repo
# juntou 59 mencoes assim, nomes de SaaS no ar e uma classe com a assinatura
# real, metade escrita por sessoes de agente. A lista de termos fica FORA do
# que vai para o GitHub (.git/info/private-terms, um por linha, # comenta),
# senao ela mesma publicaria os nomes. Sem a lista (clone novo, CI), pula.

# private_term_leaks <raiz do repo> <lista> [base] -> "arquivo:linha:texto" de
# cada termo nos arquivos do repo (rastreados e novos fora do .gitignore),
# "commit <sha>: texto" nas mensagens depois de <base> (default: o upstream da
# branch, senao origin/main) e "branch: <nome>". Palavra inteira, sem caixa:
# "acme" pega "Acme's" e "projects/acme/", nao "acmeville".
private_term_leaks() {
  local root="$1" list="$2" base="${3:-}" pf sha branch
  pf=$(mktemp)
  grep -vE '^[[:space:]]*(#|$)' "$list" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' > "$pf"
  if [ -s "$pf" ]; then
    (cd "$root" && { git ls-files -z; git ls-files -z --others --exclude-standard; } \
      | xargs -0 grep -snIiwF -f "$pf" -- 2> /dev/null) || true
    if [ -z "$base" ]; then
      base=$(git -C "$root" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2> /dev/null) || base=origin/main
    fi
    if git -C "$root" rev-parse -q --verify "$base^{commit}" > /dev/null 2>&1; then
      while IFS= read -r sha; do
        git -C "$root" log -1 --format=%B "$sha" | grep -iwF -f "$pf" | sed "s/^/commit ${sha:0:7}: /"
      done < <(git -C "$root" rev-list "$base..HEAD")
    fi
    branch=$(git -C "$root" branch --show-current 2> /dev/null)
    [ -n "$branch" ] && printf '%s\n' "$branch" | tr '/_' '  ' | grep -qiwF -f "$pf" && echo "branch: $branch"
  fi
  rm -f "$pf"
  return 0
}

# O proprio guard, numa fixture: arquivo rastreado, arquivo novo, ignorado
# (fica de fora), palavra maior que o termo (fica de fora), commit e branch.
px="$TMP/private-terms-fixture"
mkdir -p "$px" && git -C "$px" init -q && git -C "$px" config user.email t@t && git -C "$px" config user.name t
printf 'ignorado.md\n' > "$px/.gitignore"
printf 'linha neutra\nnum run real\n' > "$px/a.md"
git -C "$px" add -A && git -C "$px" commit -qm "chore: base"
pbase=$(git -C "$px" rev-parse HEAD)
git -C "$px" checkout -qb feat/acme-export
printf 'linha neutra\nrodou no Acme ontem\nacmeville e outra coisa\n' > "$px/a.md"
git -C "$px" add -A && git -C "$px" commit -qm "fix: medido no projeto widgetco"
printf 'um WIDGETCO aqui\n' > "$px/novo.md"
printf 'acme no ignorado\n' > "$px/ignorado.md"
printf '# comentario\n\nacme\n  widgetco  \n' > "$TMP/private-terms"
assert_eq "a.md:2:rodou no Acme ontem
novo.md:1:um WIDGETCO aqui
commit $(git -C "$px" rev-parse --short=7 HEAD): fix: medido no projeto widgetco
branch: feat/acme-export" "$(private_term_leaks "$px" "$TMP/private-terms" "$pbase")" \
  "guard: acha termo em arquivo, arquivo novo, commit e branch; poupa ignorado e palavra maior"

repo_root=$(git -C "$PLUGIN" rev-parse --show-toplevel 2> /dev/null || true)
if [ -z "$repo_root" ]; then
  echo "  (plugin fora de um clone git: checagem de nome de projeto pulada)"
else
  terms="${MKTUX_PRIVATE_TERMS:-$(cd "$repo_root" && cd "$(git rev-parse --git-common-dir)" && pwd)/info/private-terms}"
  if [ ! -f "$terms" ]; then
    echo "  (sem $terms: checagem de nome de projeto pulada — ver AGENTS.md)"
  else
    leaks=$(private_term_leaks "$repo_root" "$terms")
    if [ -z "$leaks" ]; then
      ok "nenhum termo de $terms no repo, nos commits novos ou na branch"
    else
      bad "termo da lista de projetos privados no que vai para o GitHub:"
      printf '%s\n' "$leaks" | sed 's/^/         /'
    fi
  fi
fi

# ---------------------------------------------------------------------------
# 12. Auditoria de seguranca: skills, agents e gates no mesmo contrato
# ---------------------------------------------------------------------------
header "12. auditoria de seguranca"
# Skill que cita <plugin>/scripts/x.sh ou mktux:<nome> segue um caminho que
# precisa existir: script renomeado ou agent apagado so aparecem no meio de uma
# auditoria, depois de o dev ja ter respondido o CP1.
while IFS= read -r skill; do
  sname=$(basename "$(dirname "$skill")")
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if [ -f "$PLUGIN/$p" ]; then ok "$sname -> $p"; else bad "$sname -> $p (nao existe)"; fi
  done < <(grep -oE '<plugin>/[A-Za-z0-9._/-]+\.(sh|py|md)' "$skill" | sed 's#^<plugin>/##' | sort -u)
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    if [ -f "$PLUGIN/skills/$n/SKILL.md" ] || [ -f "$PLUGIN/agents/$n.md" ]; then
      ok "$sname -> mktux:$n"
    else
      bad "$sname -> mktux:$n (nem skill nem agent)"
    fi
  done < <(grep -oE 'mktux:[a-z0-9-]+' "$skill" | sed 's/^mktux://' | sort -u)
done < <(find "$PLUGIN/skills" -name SKILL.md | LC_ALL=C sort)

# Skill de auditoria so entra a pedido do dev. Sem as duas travas ela aparece na
# lista de skills de toda sessao, inclusive nas fases do ralph. O roteador le a
# etapa pelo caminho, ja que a engine barra a chamada por nome.
for skill in "$PLUGIN"/skills/*/SKILL.md; do
  sname=$(basename "$(dirname "$skill")")
  yaml="$(dirname "$skill")/agents/openai.yaml"
  front=$(awk 'NR > 1 && /^---$/ { exit } { print }' "$skill")
  claude_off=0; codex_off=0
  grep -qx 'disable-model-invocation: true' <<< "$front" && claude_off=1
  grep -qxE '[[:space:]]+allow_implicit_invocation: false' "$yaml" 2> /dev/null && codex_off=1
  case "$sname" in
    security*)
      assert_eq "1 1" "$claude_off $codex_off" "$sname: so a pedido do dev (Claude Code e Codex)"
      [ "$sname" = "security" ] \
        || assert_contains "$PLUGIN/skills/security/SKILL.md" "<plugin>/skills/$sname/SKILL.md" "roteador le $sname pelo caminho" ;;
    *) assert_eq "0 0" "$claude_off $codex_off" "$sname: continua na lista de skills" ;;
  esac
done

# Vocabulario de tags: o gate recalcula o tier a partir dele, o agent escreve as
# tags. Tag nova num lado so = inventario que o gate reprova sem o agent saber
# por que (ou tag que o agent nunca usa).
gate_tags=$(sed -n 's/.*n = split("\(unauth[a-z -]*\)", v, " ").*/\1/p' "$PLUGIN/scripts/check-surface.sh" | tr ' ' '\n' | grep -v '^$' | LC_ALL=C sort)
agent_tags=$(awk '/^### Tags/{f=1; next} f && /^### /{exit} f && /^\| `[a-z-]+` \|/{print}' "$PLUGIN/agents/security-surface.md" \
  | sed -E 's/^\| `([a-z-]+)`.*/\1/' | LC_ALL=C sort)
if [ -n "$gate_tags" ] && [ "$gate_tags" = "$agent_tags" ]; then
  ok "tags: check-surface.sh e security-surface.md com o mesmo vocabulario ($(wc -l <<< "$gate_tags" | tr -d ' '))"
else
  bad "tags: vocabulario do check-surface.sh difere da tabela do security-surface.md"
  diff <(printf '%s\n' "$gate_tags") <(printf '%s\n' "$agent_tags") | sed 's/^/         /'
fi

# O ralph --audit monta o checklist do prompt por tag: tag do gate sem entrada
# no SEC_TAG_VOCAB ou no sec_tag_checklist chega a sessao sem orientacao.
prompt_vocab=$(sed -n 's/^SEC_TAG_VOCAB="\(.*\)"$/\1/p' "$PLUGIN/scripts/lib/security-prompts.sh" | tr ' ' '\n' | grep -v '^$')
if [ -n "$prompt_vocab" ] && [ "$(printf '%s\n' "$gate_tags" | tr '\n' ' ')" = "$(printf '%s\n' "$(LC_ALL=C sort <<< "$prompt_vocab")" | tr '\n' ' ')" ]; then
  ok "tags: SEC_TAG_VOCAB do ralph --audit igual ao do check-surface.sh"
else
  bad "tags: SEC_TAG_VOCAB (security-prompts.sh) difere do check-surface.sh"
fi
gate_order=$(sed -n 's/.*n = split("\(unauth[a-z -]*\)", v, " ").*/\1/p' "$PLUGIN/scripts/check-surface.sh")
assert_eq "$gate_order" "$(tr '\n' ' ' <<< "$prompt_vocab" | sed 's/ $//')" "tags: SEC_TAG_VOCAB na mesma ordem do gate"
checklist_tags=$(awk '/^sec_tag_checklist\(\)/{f=1; next} f && /^}/{exit} f && /^    [a-z-]+\)/{sub(/^    /, ""); sub(/\).*/, ""); print}' \
  "$PLUGIN/scripts/lib/security-prompts.sh" | LC_ALL=C sort)
if [ -n "$checklist_tags" ] && [ "$checklist_tags" = "$gate_tags" ]; then
  ok "tags: sec_tag_checklist cobre exatamente o vocabulario"
else
  bad "tags: sec_tag_checklist difere do vocabulario"
  diff <(printf '%s\n' "$gate_tags") <(printf '%s\n' "$checklist_tags") | sed 's/^/         /'
fi
# Notas de seguranca dos perfis: so linhas "- ", so para tag do vocabulario.
for profile_sh in "$PLUGIN"/profiles/*/profile.sh; do
  pname=$(basename "$(dirname "$profile_sh")")
  ( . "$profile_sh" > /dev/null 2>&1 && declare -F profile_security_notes > /dev/null ) || continue
  notes_bad=$(
    . "$profile_sh" > /dev/null 2>&1
    for t in $gate_tags; do profile_security_notes "$t" | grep -v '^- ' | sed "s/^/$t: /"; done
    profile_security_notes nao-existe | sed 's/^/nao-existe: /'
  )
  if [ -z "$notes_bad" ]; then
    ok "perfil $pname: profile_security_notes so emite linhas \"- \" de tags do vocabulario"
  else
    bad "perfil $pname: profile_security_notes fora do formato:"
    printf '%s\n' "$notes_bad" | head -5 | sed 's/^/         /'
  fi
done

# Hash de aprovacao do sandbox: o ralph --audit recalcula com a MESMA receita
# do check-sandbox.sh (o test-ralph-audit.sh compara os dois numa arvore real).
for f in "$PLUGIN/scripts/check-sandbox.sh" "$PLUGIN/scripts/lib/security-preflight.sh"; do
  if grep -qF -- '-path "$SB/.gate" -o -path "$SB/.state" \) -prune -o -type f ! -path "$SB/APPROVED" -print0' "$f" \
    || grep -qF -- '-path "$sb/.gate" -o -path "$sb/.state" \) -prune -o -type f ! -path "$sb/APPROVED" -print0' "$f"; then
    ok "hash de aprovacao: $(basename "$f") exclui .gate, .state e APPROVED"
  else
    bad "hash de aprovacao: $(basename "$f") mudou a selecao de arquivos"
  fi
done

# Item de advisories: o gate, o agent que o escreve e a skill que o ralph vai
# ler reconhecem o item pelo mesmo caminho entre crases.
deps_mark=$(sed -n 's/^  DEPS_MARK = "\(.*\)"$/\1/p' "$PLUGIN/scripts/check-surface.sh")
assert_eq ".spec/security/audit/deps/" "$deps_mark" "check-surface.sh: marca do item de advisories"
assert_contains "$PLUGIN/agents/security-surface.md" "em \`$deps_mark\`" "security-surface.md: texto fixo do item de advisories usa a mesma marca"

# Helper dc() do sandbox.sh: o gate exige a linha exata que o agent manda
# escrever. Um lado so mudado = todo sandbox reprovado no S6.
gate_helper=$(sed -n 's/^    HELPER = "\(.*\)"$/\1/p' "$PLUGIN/scripts/check-sandbox.sh" | sed 's/\\"/"/g')
agent_helper=$(grep -m1 -E '^  dc\(\) \{ docker compose' "$PLUGIN/agents/security-sandbox.md" | sed 's/^  //')
if [ -n "$gate_helper" ] && [ "$gate_helper" = "$agent_helper" ]; then
  ok "sandbox: helper dc() igual no check-sandbox.sh e no security-sandbox.md"
else
  bad "sandbox: helper dc() do gate ($gate_helper) difere do agent ($agent_helper)"
fi

# Wrappers de dev que um perfil declara: o gate do sandbox so aceita palavra
# simples e descarta o resto calado — "vendor/bin/x" nunca seria barrado.
for profile_sh in "$PLUGIN"/profiles/*/profile.sh; do
  pname=$(basename "$(dirname "$profile_sh")")
  words=$( . "$profile_sh" > /dev/null 2>&1 && declare -F profile_dev_wrappers > /dev/null && profile_dev_wrappers ) || continue
  for w in $words; do
    if [[ "$w" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
      ok "perfil $pname: wrapper de dev \"$w\" e palavra que o gate barra"
    else
      bad "perfil $pname: wrapper de dev \"$w\" nao e palavra simples (o check-sandbox.sh descarta)"
    fi
  done
done

# Triagem: o gate parseia o que os agents escrevem. Carimbo, secoes do
# REPORT.md e campos de causa raiz mudados num lado so = todo relatorio
# reprovado sem o agent saber por que.
TRIAGE_GATE="$PLUGIN/scripts/check-triage.sh"
for pair in "inventory:security-triage" "decisions:security-fixplan"; do
  kind="${pair%%:*}"; agent="${pair#*:}"
  # Toda ocorrencia conta: regex e mensagem no gate, exemplo e regra no agent.
  stamps=$(grep -ohE "Generated by [^ ]+ — $kind:sha256:" "$TRIAGE_GATE" "$PLUGIN/agents/$agent.md" \
    | sed 's#\\/#/#g' | sort | uniq -c)
  if [ "$(wc -l <<< "$stamps" | tr -d ' ')" = 1 ] \
    && grep -qF "Generated by /mktux:security-triage — $kind:" <<< "$stamps" \
    && [ "$(awk '{ print $1 }' <<< "$stamps")" -ge 4 ]; then
    ok "triagem: carimbo $kind igual no check-triage.sh e no $agent.md"
  else
    bad "triagem: carimbo $kind difere entre o check-triage.sh e o $agent.md"
  fi
done
gate_secs=$(sed -n 's/.*split("\(Resumo|[^"]*\)", SECN.*/\1/p' "$TRIAGE_GATE" | tr '|' '\n')
agent_secs=$(awk '/^```markdown$/{f=1; next} f && /^```$/{exit} f && /^## /{sub(/^## /, ""); print}' "$PLUGIN/agents/security-triage.md")
if [ -n "$gate_secs" ] && [ "$gate_secs" = "$agent_secs" ]; then
  ok "triagem: secoes do REPORT.md iguais no gate e no exemplo do agent ($(wc -l <<< "$gate_secs" | tr -d ' '))"
else
  bad "triagem: secoes do REPORT.md diferem entre o gate e o exemplo do security-triage.md"
fi
gate_fields=$(sed -n 's/.*split("\(Achados|[^"]*\)", FN.*/\1/p' "$TRIAGE_GATE" | tr '|' '\n')
agent_fields=$(awk '/^### RC01: /{f=1; next} f && /^$/{exit} f && /^- [^:]+:/{sub(/^- /, ""); sub(/:.*/, ""); print}' "$PLUGIN/agents/security-triage.md")
if [ -n "$gate_fields" ] && [ "$gate_fields" = "$agent_fields" ]; then
  ok "triagem: campos de causa raiz iguais no gate e no exemplo do agent ($(wc -l <<< "$gate_fields" | tr -d ' '))"
else
  bad "triagem: campos de causa raiz diferem entre o gate e o exemplo do security-triage.md"
fi
# **Read first:** — o gate do fixes exige a linha que o phase-context do ralph le.
if grep -qF '/^\*\*Read first:\*\*/' "$PLUGIN/scripts/lib/phase-context.sh" \
  && grep -qF '/^\*\*Read first:\*\*/' "$TRIAGE_GATE" \
  && grep -qE '^\*\*Read first:\*\* `REPORT\.md` `RC01: ' "$PLUGIN/agents/security-fixplan.md"; then
  ok "triagem: **Read first:** do FIXES.md no gate, no exemplo do fixplan e no phase-context do ralph"
else
  bad "triagem: **Read first:** diverge entre check-triage.sh, security-fixplan.md e phase-context.sh"
fi

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [ "$FAIL" -eq 0 ]; then
  echo -e "${GREEN}TODOS VERDES: $PASS asserts${NC}"
else
  echo -e "${RED}FALHAS: $FAIL${NC} / verdes: $PASS"
fi
exit $((FAIL > 0 ? 1 : 0))
