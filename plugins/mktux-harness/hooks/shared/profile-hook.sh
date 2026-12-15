#!/usr/bin/env bash
#
# profile-hook.sh <evento> — encaminha um hook para o script do perfil de stack.
#
# hooks.json e codex-hooks.json chamam isto em vez de nomear um stack. O perfil
# e detectado subindo a partir do cwd do evento (perfil numa subpasta de
# monorepo tambem conta). O script do perfil recebe o mesmo stdin e decide
# saida e exit code (exit 2 bloqueia; o Stop do Codex le JSON do stdout).
# Sem perfil, ou perfil sem script para o evento: exit 0 sem saida.
#
# Eventos: pre-bash (PreToolUse Bash) | claude-post-edit (PostToolUse
# Edit|Write, Claude) | codex-stop (Stop, Codex).

set -u

event="${1:?uso: profile-hook.sh <evento>}"
# Estes eventos podem formatar arquivos, rodar testes e bloquear a conclusao.
# Gate 3 e juiz sao sessoes de leitura, e a auditoria (--audit) so escreve
# findings e PoCs: nenhuma tem codigo do projeto a formatar nem suite a rodar.
# Os demais hooks seguem ativos.
case "${RALPH_SESSION_MODE:-}" in
  verify|judge|audit|audit-verify)
    case "$event" in claude-post-edit|codex-stop) exit 0 ;; esac
    ;;
esac
plugin="$(cd "$(dirname "$0")/../.." && pwd)"
input="$(cat)"

# Trava do core, antes de qualquer perfil (projeto sem perfil tambem tem
# AGENTS.md). Vai por aqui, e nao por um handler proprio no codex-hooks.json:
# o Codex grava a confianca de cada handler no config.toml (hooks.state), e um
# handler novo sem trusted_hash nao roda no `codex exec` ate alguem revisar os
# hooks no codex interativo.
if [ "$event" = "pre-bash" ] && [ -n "${RALPH_LOADED_DOCS:-}" ]; then
  guard_rc=0
  printf '%s' "$input" | bash "$plugin/hooks/shared/reread-guard.sh" || guard_rc=$?
  [ "$guard_rc" -eq 2 ] && exit 2
fi

# shellcheck disable=SC1091
. "$plugin/scripts/lib/profile.sh" 2> /dev/null || exit 0

# cwd do evento: o Claude manda no payload; o Codex nao manda no PreToolUse.
dir=""
if command -v jq > /dev/null 2>&1; then
  dir=$(printf '%s' "$input" | jq -r '.cwd // empty' 2> /dev/null)
elif command -v python3 > /dev/null 2>&1; then
  dir=$(printf '%s' "$input" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("cwd", ""))
except Exception:
    pass' 2> /dev/null)
fi
[ -n "$dir" ] || dir="${CLAUDE_PROJECT_DIR:-$(git rev-parse --show-toplevel 2> /dev/null || pwd)}"

found="$(mktux_profile_for "$dir")" || exit 0
script="$(mktux_profile_hook "${found%%$'\t'*}" "$event")" || exit 0
[ -f "$script" ] || exit 0

printf '%s' "$input" | bash "$script"
