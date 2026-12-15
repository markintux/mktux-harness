#!/usr/bin/env bash
# profiles/node/profile.sh — perfil Node.js com npm.
#
# Contrato em scripts/lib/profile.sh. Sourced: so define funcoes. Roda sob o
# `set -euo pipefail` do ralph.sh.

profile_detect() {
  [ -f "$1/package.json" ] && [ ! -f "$1/artisan" ] &&
    ! grep -qE '^\[(project|tool\.poetry|tool\.pytest[^]]*|build-system)\]' "$1/pyproject.toml" 2> /dev/null
}

node_has_script() {
  local script="$1"
  if command -v node > /dev/null 2>&1; then
    node -e '
      const fs = require("fs");
      try {
        const pkg = JSON.parse(fs.readFileSync("package.json", "utf8"));
        const owns = Object.prototype.hasOwnProperty.call(pkg.scripts || {}, process.argv[1]);
        process.exit(owns ? 0 : 1);
      } catch { process.exit(1); }
    ' "$script"
    return
  fi

  # Sem Node, ainda resolva um comando para que o preflight possa explicar que
  # o runtime falta. O jq le o JSON de verdade; o awk abaixo le linha a linha e,
  # num package.json de uma linha so, achava a chave em devDependencies.
  if command -v jq > /dev/null 2>&1; then
    jq -e --arg s "$script" '(.scripts // {}) | has($s)' package.json > /dev/null 2>&1
    return
  fi

  # Ultimo recurso: limite o fallback ao objeto scripts, em vez do JSON todo.
  awk -v wanted="$script" '
    /"scripts"[[:space:]]*:/ { scripts=1 }
    scripts && $0 ~ "\\\"" wanted "\\\"[[:space:]]*:" { found=1 }
    scripts && /}/ { exit }
    END { exit !found }
  ' package.json
}

node_required_major() {
  local f value
  for f in .node-version .nvmrc; do
    [ -f "$f" ] || continue
    value="$(sed -n '1{s/^[[:space:]]*v//;s/[[:space:]].*$//;p;}' "$f")"
    if [[ "$value" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
      echo "${value%%.*}"
      return 0
    fi
  done
  return 1
}

profile_test_cmd() {
  # Um script `check` e o gate mecanico completo do projeto real usado para
  # fundar este perfil (typecheck + lint + formato + testes + build).
  if node_has_script check; then
    echo "npm run check"
  elif node_has_script test; then
    echo "npm test"
  fi
}

profile_preflight() {
  local cmd="$1" first required_major current_major
  first="${cmd%% *}"
  [ "$(basename -- "$first")" = "npm" ] || return 0

  if ! command -v node > /dev/null 2>&1; then
    fail "Perfil Node.js detectado, mas node nao esta no PATH."
    fail "Ative a versao declarada pelo projeto antes de rodar o ralph."
    exit 1
  fi
  if ! command -v npm > /dev/null 2>&1; then
    fail "Perfil Node.js detectado, mas npm nao esta no PATH."
    exit 1
  fi

  if required_major="$(node_required_major)"; then
    current_major="$(node -p 'process.versions.node.split(".")[0]' 2> /dev/null || true)"
    if [ "$current_major" != "$required_major" ]; then
      fail "Perfil Node.js detectado, mas o projeto pede Node $required_major e o PATH fornece Node ${current_major:-desconhecido}."
      fail "Ative a versao declarada em .node-version/.nvmrc antes de rodar o ralph."
      exit 1
    fi
  fi

  if [ ! -d node_modules ] && grep -qE '"(dependencies|devDependencies)"[[:space:]]*:' package.json; then
    fail "Perfil Node.js detectado, mas node_modules nao existe."
    if [ -f package-lock.json ]; then
      fail "Rode 'npm ci' antes de iniciar o ralph."
    else
      fail "Rode 'npm install' antes de iniciar o ralph."
    fi
    exit 1
  fi
}

profile_prompt_notes() {
  echo "O projeto usa Node.js com npm: execute build, lint, formato e testes pelos"
  echo "scripts declarados em package.json; nao invoque binarios de node_modules direto."
  # Um `check` completo (typecheck + lint + testes + build) a cada item foi o
  # que um run real fez 14 vezes numa sessao. O script de teste aceita arquivo.
  if node_has_script test; then
    echo "Teste focado: 'npm test -- <caminho-do-arquivo-de-teste>'."
  fi
}

profile_hook() { return 0; }

# Auditoria de seguranca (ralph --audit): o que conferir NESTE stack para cada
# tag do SURFACE.md. O checklist generico vem do core; isto so acrescenta os
# nomes concretos do ecossistema. Uma linha "- " por ponto; tag sem nota = nada.
profile_security_notes() {
  case "$1" in
    unauth) cat << 'EOT'
- ordem do middleware: rota registrada ANTES do `app.use(auth)`; guard (Nest `@UseGuards`) so no controller vizinho; route handler ou server action (Next.js) sem checar a sessao; `matcher` do middleware.ts que nao cobre a rota
EOT
      ;;
    takes-id) cat << 'EOT'
- `findById(req.params.id)`, `findUnique({ where: { id } })` sem o dono no filtro (`userId`, tenant)
EOT
      ;;
    mutates) cat << 'EOT'
- validacao do corpo (zod, joi, class-validator com `whitelist`) antes de gravar; server action do Next.js e um POST publico chamavel direto
- cookie de sessao sem `SameSite` e sem token CSRF em rota que muta
EOT
      ;;
    mass-assign) cat << 'EOT'
- `Model.create(req.body)`, `Object.assign(entity, req.body)`, `data: req.body` (Prisma), spread do corpo no update
- merge recursivo (`lodash.merge`, deep-merge caseiro) do corpo = prototype pollution via `__proto__`/`constructor`
EOT
      ;;
    raw-query) cat << 'EOT'
- template string em `query()`, `$queryRawUnsafe`/`$executeRawUnsafe`, `sequelize.query`, `knex.raw` com interpolacao
- Mongo: objeto do JSON direto no filtro (`{ "$gt": "" }`, `$where`, `$regex`)
EOT
      ;;
    upload) cat << 'EOT'
- `fileFilter` do multer (ou similar) confiando em `mimetype`/extensao do cliente; `limits.fileSize`; `originalname` no caminho; destino dentro do diretorio estatico
EOT
      ;;
    file-path) cat << 'EOT'
- `path.join(base, input)` sem `path.resolve` + checagem de prefixo; `res.sendFile`/`fs.readFile` com input; `express.static` servindo dotfiles
EOT
      ;;
    outbound-http) cat << 'EOT'
- `fetch(url)`/axios com URL do usuario (segue redirect por padrao); `fetch` sem timeout (`AbortSignal.timeout`)
EOT
      ;;
    redirect) cat << 'EOT'
- `res.redirect(req.query.next)`, `redirect()` do framework com valor do request
EOT
      ;;
    renders-html) cat << 'EOT'
- `dangerouslySetInnerHTML`, `v-html`, `innerHTML`, EJS `<%-`, Handlebars `{{{ }}}`, Markdown renderizado sem sanitizer
- `href`/`src` do usuario aceitando `javascript:`
EOT
      ;;
    exec) cat << 'EOT'
- `child_process.exec`/`execSync` (string, passa pelo shell) x `execFile`/`spawn` com lista e `shell: false`; `eval`, `new Function`, `vm` com input
EOT
      ;;
    deserialize) cat << 'EOT'
- `node-serialize`, `js-yaml` `load` com schema inseguro (versoes antigas), `eval` de JSON, desserializador de classe a partir de payload
EOT
      ;;
    auth-flow) cat << 'EOT'
- `req.session.regenerate` depois do login; JWT: `verify` com `algorithms` explicito (nada de `none`), segredo fraco ou no codigo, expiracao
EOT
      ;;
    token) cat << 'EOT'
- `crypto.randomBytes`/`randomUUID` x `Math.random`; `crypto.timingSafeEqual` na comparacao
EOT
      ;;
    privileged) cat << 'EOT'
- checagem de papel no servidor (middleware/guard por rota) x so esconder botao/rota no front
EOT
      ;;
    money) cat << 'EOT'
- aritmetica em `Number` (float) para dinheiro; transacao do banco com lock no saldo/estoque; idempotencia
EOT
      ;;
    pii) cat << 'EOT'
- `res.json(user)` com hash de senha e campos internos; `select`/serializer explicito; corpo do request no log
EOT
      ;;
    webhook-in) cat << 'EOT'
- HMAC calculado sobre o corpo CRU (`express.raw` ou equivalente), nao sobre o JSON reparseado; `timingSafeEqual`; replay
EOT
      ;;
    rate-sensitive) cat << 'EOT'
- rate limit por `req.ip` atras de proxy: sem `trust proxy` todos viram um IP; com ele mal configurado o `X-Forwarded-For` e forjavel
EOT
      ;;
    third-party) cat << 'EOT'
- credencial lida de variavel de ambiente (nunca literal no codigo); timeout e erro da chamada tratados sem liberar o fluxo
EOT
      ;;
  esac
  return 0
}
