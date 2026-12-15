# profiles/laravel/profile.sh — perfil Laravel (Sail).
#
# Contrato em scripts/lib/profile.sh. Sourced: so define funcoes. Roda sob o
# `set -euo pipefail` do ralph.sh.

profile_detect() { [ -f "$1/artisan" ]; }

# Laravel Sail: a suite roda DENTRO do container. Rodar `composer test` /
# `php artisan test` no host falha (sem PHP, sem banco, sem rede do compose).
# Ecoa o caminho do binario sail quando o projeto usa Sail.
laravel_sail_bin() {
  [ -f artisan ] || return 1
  if [ -x vendor/bin/sail ]; then
    echo "vendor/bin/sail"
    return 0
  fi
  # Sail declarado no composer.json mas vendor/ ainda nao instalado.
  if [ -f composer.json ] && grep -qF 'laravel/sail' composer.json; then
    echo "vendor/bin/sail"
    return 0
  fi
  return 1
}

# Containers de pe? O wrapper do sail imprime "Sail is not running." e sai != 0.
laravel_sail_running() {
  local sail="$1" out rc=0
  out=$("$sail" ps 2>&1) || rc=$?
  grep -qiF 'is not running' <<< "$out" && return 1
  [ "$rc" -ne 0 ] && return 1
  grep -qiE '(^|[[:space:]])(Up|running)([[:space:]]|$)' <<< "$out"
}

profile_test_cmd() {
  local sail
  # Sail vem ANTES de composer: num projeto Laravel dockerizado o host nao tem
  # PHP nem acesso ao banco, e `composer test` mentiria como gate.
  if sail="$(laravel_sail_bin)"; then
    # --compact: a saida do gate 2 vira prompt de correcao (tail -200). O formato
    # verboso do PHPUnit enche esse orcamento com ruido em vez de falhas.
    echo "$sail artisan test --compact"
  elif [ -f composer.json ] && grep -qE '"test"[[:space:]]*:' composer.json; then
    echo "composer test"
  else
    echo "php artisan test"
  fi
}

# Gate 2 so tem valor se rodar de verdade. Sail com containers parados falha
# toda fase e queima ciclos de correcao inuteis — aborta antes da 1a sessao.
profile_preflight() {
  local cmd="$1" sail first
  sail="$(laravel_sail_bin)" || return 0
  # O comando invoca o sail? Olha o executavel (1o token), nao a string
  # inteira: um caminho como /tmp/sail-fixture/test.sh nao usa sail.
  first="${cmd%% *}"
  [ "$(basename -- "$first")" = "sail" ] || return 0

  if [ ! -x "$sail" ]; then
    fail "Laravel Sail detectado, mas $sail nao existe."
    fail "Rode a instalacao de dependencias do projeto (ex: composer install) antes."
    exit 1
  fi

  if ! laravel_sail_running "$sail"; then
    fail "Laravel Sail detectado, mas os containers nao estao de pe."
    fail "A suite de testes (gate 2) roda dentro do container e falharia em toda fase."
    fail "Suba o ambiente antes de rodar o ralph:"
    fail "    $sail up -d"
    exit 1
  fi

  log "Sail: containers de pe"
}

# Sem isto o agente roda `php artisan test` no host de um projeto Sail: ele ve
# verde e o gate 2 ve vermelho. O filtro e o teste focado que o prompt pede
# durante o trabalho: a suite inteira fica para o fim.
profile_prompt_notes() {
  local sail
  if sail="$(laravel_sail_bin)"; then
    echo "O projeto usa Laravel Sail: artisan, composer, php e testes rodam DENTRO"
    echo "do container, via '$sail <cmd>'. Nunca rode essas ferramentas no host."
    echo "Teste focado: '$sail artisan test --compact --filter=<NomeDoTeste>'."
  else
    echo "Teste focado: 'php artisan test --compact --filter=<NomeDoTeste>'."
  fi
}

profile_hook() {
  case "$1" in
    pre-bash)         echo "hooks/shared/sail-guard.sh" ;;
    claude-post-edit) echo "hooks/claude/pint-and-test.sh" ;;
    codex-stop)       echo "hooks/codex/pint-and-test.sh" ;;
  esac
}

# Wrapper do ambiente de dev. O sandbox da auditoria de seguranca nunca o chama:
# ele aponta para os containers do dev, nao para o projeto Compose isolado. O
# check-sandbox.sh reprova o sandbox.sh que o cita.
profile_dev_wrappers() { echo sail; }

# Auditoria de seguranca (ralph --audit): o que conferir NESTE stack para cada
# tag do SURFACE.md. O checklist generico vem do core; isto so acrescenta os
# nomes concretos do framework. Uma linha "- " por ponto; tag sem nota = nada.
profile_security_notes() {
  case "$1" in
    unauth) cat << 'EOT'
- grupo de rotas e middleware: `auth`/`auth:sanctum` cobre a rota de fato? `withoutMiddleware`, rota registrada fora do grupo, componente Livewire montado em pagina publica
EOT
      ;;
    takes-id) cat << 'EOT'
- `findOrFail($id)` ou route model binding sem escopo do dono (`scopeBindings()`, `where('user_id', ...)`, relacao do usuario) nem `$this->authorize`/`Gate::authorize`/policy
EOT
      ;;
    mutates) cat << 'EOT'
- `authorize()` de FormRequest que so retorna `true`; validacao (`$request->validate`/`rules()`) de todo campo gravado
- excecoes de CSRF (`validateCsrfTokens(except: ...)` ou `$except` do VerifyCsrfToken) cobrindo rota que muta
EOT
      ;;
    mass-assign) cat << 'EOT'
- `create($request->all())`, `fill`/`update` com o request inteiro, `$guarded = []`, `Model::unguard()`; `$fillable` com role, is_admin, owner_id, preco, status
- propriedade publica de componente Livewire gravavel pelo cliente sem `#[Locked]` (id, preco, dono)
EOT
      ;;
    raw-query) cat << 'EOT'
- `DB::raw`, `whereRaw`, `selectRaw`, `orderByRaw`, `havingRaw`, `DB::select`/`DB::statement` com interpolacao em vez de binding (`?`)
- `orderBy($request->input(...))` ou nome de coluna do request sem allowlist
EOT
      ;;
    upload) cat << 'EOT'
- regra `mimes`/`mimetypes` (pelo conteudo) x `extensions` ou nada (nome do cliente); `max:` presente
- `storeAs(..., getClientOriginalName())`, disco `public`, arquivo servido de volta como HTML/SVG
EOT
      ;;
    file-path) cat << 'EOT'
- `response()->download`/`file`, `Storage::get`/`path`, `storage_path`/`base_path` com caminho vindo do request
EOT
      ;;
    outbound-http) cat << 'EOT'
- `Http::get($url)`/`Http::post` com URL do usuario; `Http::timeout`/`connectTimeout` ausente; redirects seguidos
EOT
      ;;
    redirect) cat << 'EOT'
- `redirect($request->input(...))`, `redirect()->to`/`away`, `intended()` com valor gravado a partir do request
EOT
      ;;
    renders-html) cat << 'EOT'
- Blade `{!! !!}`, `Str::markdown`/`markdown()` sem `html_input => 'strip'`, `@php echo`, HTML montado em componente
EOT
      ;;
    exec) cat << 'EOT'
- `exec`, `shell_exec`, `system`, `passthru`, `proc_open`, `Process::run("... $x")` em string (shell) x array; `Artisan::call` com parametro do request
EOT
      ;;
    deserialize) cat << 'EOT'
- `unserialize`, `decrypt()`/`Crypt::decrypt` (desserializa por padrao; `decryptString` nao) sobre dado do cliente; APP_KEY exposta = cookie forjado
EOT
      ;;
    auth-flow) cat << 'EOT'
- `RateLimiter`/`throttle` no login e no reset; `session()->regenerate()` depois de autenticar; `auth.passwords.*.expire`; middleware `verified` nas rotas que exigem e-mail confirmado
EOT
      ;;
    token) cat << 'EOT'
- `Str::random` (criptografico) x `rand`/`uniqid`/`md5(time())`; `hash_equals`; Sanctum: `abilities` e `sanctum.expiration`
EOT
      ;;
    privileged) cat << 'EOT'
- `@can`/`@role` so na view x `can:` middleware, `Gate::authorize` ou policy na acao; acesso a painel administrativo (`canAccessPanel` e afins)
EOT
      ;;
    money) cat << 'EOT'
- `DB::transaction` + `lockForUpdate()` no saldo/estoque; cast `decimal` (nao float) e centavos inteiros
EOT
      ;;
    pii) cat << 'EOT'
- model devolvido inteiro (`toArray`/`toJson`, resposta JSON) sem `$hidden` ou API Resource; `Log::` com o request inteiro
EOT
      ;;
    webhook-in) cat << 'EOT'
- rota do webhook fora do CSRF (necessario) mas sem verificar assinatura (`hash_equals(hash_hmac(...))`) sobre o corpo cru (`$request->getContent()`)
- job do webhook idempotente (`ShouldBeUnique`, chave do evento gravada)
EOT
      ;;
    rate-sensitive) cat << 'EOT'
- `throttle:` na rota ou `RateLimiter::for`; a chave (`$request->ip()`, usuario, e-mail) atras de proxy (`TrustProxies`) e contornavel?
EOT
      ;;
    third-party) cat << 'EOT'
- credencial em `config/services.php` lendo `env()` (nunca literal); `Http::timeout`/`retry` e excecao tratada sem liberar o fluxo
EOT
      ;;
  esac
  return 0
}
