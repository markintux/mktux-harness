# Perfil Laravel — security recon

Carregado pela skill `security-recon` quando existe `artisan` na raiz do
projeto e repassado verbatim aos agents `security-recon` e `security-surface`
como `profile_guidance`. Sao pistas deste stack: todo comando abaixo e
conferido contra o `AGENTS.md` e os arquivos do projeto antes de entrar num
script. Versao do framework muda caminho (Laravel 11+ concentra middleware e
excecoes em `bootstrap/app.php`; ate o 10 eles moram em `app/Http/Kernel.php` e
`app/Exceptions/Handler.php`).

## Wrapper de dev

Projeto com Sail (`vendor/bin/sail` ou `laravel/sail` no `composer.json`):
comando de listagem roda como `vendor/bin/sail artisan <comando>`, e so com os
containers de pe (`vendor/bin/sail ps`). Sem Sail, `php artisan <comando>` no
host. Containers parados e sem PHP no host = runtime indisponivel: enumeracao
estatica, com o ponto cego declarado.

## Entradas por kind

| Kind | Runtime (preferido) | Estatico (fallback) |
|---|---|---|
| `http` | `artisan route:list --json` — inclui rotas registradas por pacote (nunca `--except-vendor`: esconderia justamente elas) | `routes/*.php` + `Route::` em service providers de pacote |
| `action` | — | metodos publicos dos componentes Livewire (`app/Livewire/`, `app/Http/Livewire/` no v2) e dos componentes Volt (`resources/views/livewire/`, `resources/views/pages/`), fora os hooks de ciclo de vida (`mount`, `boot`, `hydrate*`, `dehydrate*`, `updating*`, `updated*`, `render*`, `exception`) |
| `graphql` | `artisan lighthouse:print-schema` (Lighthouse) — campos de `type Query` e `type Mutation` | `graphql/*.graphql` |
| `ws` | — | `Broadcast::channel('<nome>'` em `routes/channels.php` |
| `job` | — | classes com `implements ShouldQueue` em `app/` (jobs, listeners, notifications e mailables enfileirados) |
| `schedule` | `artisan schedule:list` | `Schedule::` em `routes/console.php` (11+) ou `schedule()` em `app/Console/Kernel.php` |
| `cli` | — | `$signature` (primeira palavra) em `app/Console/Commands/` e `Artisan::command('<nome>'` em `routes/console.php` |
| `consumer` | — | pacote de broker (Kafka, RabbitMQ, SQS) declarado no `composer.json` e os handlers que ele registra |

`route:list --json` devolve `method` como `GET|HEAD` e `uri` sem barra inicial.
Uma linha por metodo, sem `HEAD`, com a barra:

```bash
vendor/bin/sail artisan route:list --json \
  | jq -r '.[] | (.method | split("|")[] | select(. != "HEAD" and . != "OPTIONS")) + " /" + (.uri | ltrimstr("/"))'
```

Sem `jq` no host, o mesmo filtro com `python3 -c`. A rota `/livewire/update`
(endpoint que multiplexa as acoes) e uma entrada `http` **e** cada acao vira
uma entrada `action`. Rotas do Filament, Horizon, Telescope, Pulse e afins sao
de pacote: entram no inventario com a tag `third-party`.

## Mecanismos globais — onde olhar

| Mecanismo | Onde |
|---|---|
| Autenticacao | `config/auth.php` (guards, providers), Fortify/Breeze/Jetstream, `config/sanctum.php`, `config/session.php` |
| Autorizacao | `app/Policies/`, `Gate::define` e `Gate::before` (bypass de superusuario) em providers, `spatie/laravel-permission`, global scopes de tenancy |
| Request hardening | CSRF e suas excecoes (`validateCsrfTokens(except:)` em `bootstrap/app.php`; `$except` em `VerifyCsrfToken`), `config/cors.php`, `TrustProxies`/`trustProxies(at:)`, flags de cookie em `config/session.php` |
| Ambiente e exposicao | `APP_DEBUG` no `.env.example`, Telescope/Horizon/Pulse/Debugbar e o gate de acesso de cada um |
| Segredos e criptografia | `APP_KEY`, `config/hashing.php`, uso de `Crypt`/`encrypt`, `Str::random` vs `random_bytes` |
| Entrada e persistencia | FormRequests, `$fillable`/`$guarded` dos models, `DB::raw`/`whereRaw`/`orderByRaw`, `{!! !!}` nas views Blade, `Process`/`exec` |
| Integridade | `unserialize`, URLs assinadas (`hasValidSignature`, middleware `signed`), verificacao de assinatura de webhook |
| Arquivos | `config/filesystems.php` (disco `public` e o link `storage:link`), rotas de download |
| Rate limiting | `RateLimiter::for` em providers, middleware `throttle:` nas rotas |
| Erros | `withExceptions` em `bootstrap/app.php` (11+) ou `app/Exceptions/Handler.php` |

## Papeis

Guards de `config/auth.php`, roles e permissions (`HasRoles`), abilities do
Sanctum, colunas de papel no model `User`, e o `Gate::before` que libera tudo
para um papel. Tenancy: pacote de tenancy ou global scope por `tenant_id`.

## Lockfiles e auditoria de dependencias

- `composer.lock` → `composer audit --locked --format=json`. Com Sail:
  `vendor/bin/sail composer audit --locked --format=json` (containers de pe).
- `package-lock.json` → `npm audit --json --package-lock-only` no host, ou
  `vendor/bin/sail npm audit --json --package-lock-only`.

## Pontos cegos da enumeracao estatica

Rotas registradas por pacote sem arquivo de rotas no projeto, rotas montadas
em loop, componentes Livewire registrados por pacote e acoes herdadas de trait.
