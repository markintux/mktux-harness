# Perfil Laravel — security sandbox

Carregado pela skill `security-sandbox` quando existe `artisan` na raiz do
projeto e repassado verbatim ao agent `security-sandbox` como
`profile_guidance`. Sao pistas deste stack: versao, comando e driver vem do
`composer.json`, do `composer.lock`, do `.env.example` e do `AGENTS.md` do
projeto antes de entrar num arquivo do sandbox.

## Wrapper de dev

Sail (`vendor/bin/sail`, `laravel/sail` no `composer.json`) e o wrapper do
ambiente de dev: o `sandbox.sh` nunca o chama nem o cita, e o gate reprova a
palavra. O `docker-compose.yml`/`compose.yaml` do Sail so informa versoes (PHP
do runtime, motor e versao do banco, Redis). Comando documentado como
`sail artisan <x>` vira `dc exec -T app php artisan <x>`.

## Imagem da app

- Base `php:<versao>-cli` (versao do runtime do Sail ou de `require.php`), com
  as extensoes que o `composer.lock` e o banco exigem (`pdo_mysql` ou
  `pdo_pgsql`, `mbstring`, `intl`, `zip`, `bcmath`, `gd` quando usados).
- `composer.json` e `composer.lock` copiados para o contexto de build em
  `sandbox/`; `composer install --no-scripts --no-interaction` na imagem (os
  scripts chamam o `artisan`, que so chega montado no runtime). Sem
  `--optimize-autoloader`: ele varre `app/`, que ainda nao esta na imagem. Os
  seeders usam factories → nao use `--no-dev` (o Faker e dependencia de dev).
- `vendor/` mora na imagem. Fontes montadas `:ro` entrada por entrada: `app`,
  `bootstrap` (fora `bootstrap/cache`), `config`, `database`, `resources`,
  `routes`, `artisan`, `composer.json` e o que mais o `git ls-files` mostrar no
  topo e a app ler.
- Assets do Vite: view com `@vite` sem `public/build/manifest.json` responde
  500. O build precisa de `resources/` e do `vite.config.*`, que so chegam
  montados: no `up`, um servico Node de uso unico (`dc run --rm <servico>`, com
  `package.json` e lockfile instalados na imagem dele e as fontes `:ro`) grava o
  `npm run build` num volume nomeado montado em `public/build` da app. Monte os
  filhos de `public/` um a um, para o volume ter onde entrar.

## Caminhos gravaveis

`storage/` e `bootstrap/cache/` viram volumes nomeados, com o esqueleto criado
na imagem: `storage/app/public`, `storage/framework/{cache/data,sessions,views}`,
`storage/logs`. O manifest de pacotes (`bootstrap/cache/packages.php`) e gerado
ali no primeiro boot.

## Ambiente

- `APP_ENV=production`, `APP_DEBUG=false`. Em producao, `migrate` e `db:seed`
  exigem `--force`.
- `APP_KEY`: `base64:` + base64 de 32 bytes aleatorios, gerado para o sandbox.
- `APP_URL=http://app:8080` (o `SANDBOX_BASE_URL`): URL assinada e redirect
  apontam para dentro da rede.
- O Laravel le as variaveis do ambiente; o `env_file: .env.sandbox` basta. Se o
  projeto exigir o arquivo, monte `./.env.sandbox:<raiz>/.env:ro`.

## Servicos e comandos

- HTTP: `php artisan serve --host=0.0.0.0 --port=8080` (ou Octane, se o projeto
  usa). O servidor embutido atende uma requisicao por vez;
  `PHP_CLI_SERVER_WORKERS` aumenta, e so vale com `--no-reload`. Health: `/up`
  quando o `bootstrap/app.php` declara `health:`; senao uma rota que suba o
  framework.
- Banco: `php artisan migrate --force`, depois `php artisan db:seed --force`
  (pule seeder que chama rede ou que grava dado pessoal real, e diga em
  `## Limits`).
- Worker (entradas `job`): `php artisan queue:work --tries=1`, ou
  `php artisan horizon` quando o projeto usa Horizon. Agendamento: nada de
  `schedule:work`; `php artisan schedule:run` sob demanda por `exec --in app`.
- Personas: script PHP em `sandbox/seed/`, montado `:ro` fora da raiz, que sobe
  a app (`require <raiz>/vendor/autoload.php`; `$app = require
  <raiz>/bootstrap/app.php`; bootstrap do kernel de console) e cria usuarios pelo
  model ou pela action do projeto — hash e papel de verdade. Roda com
  `dc exec -T app php /sandbox/seed/<arquivo>.php`.

## Reset e fingerprint

Drivers default do Laravel 11+: `SESSION_DRIVER=database`,
`CACHE_STORE=database`, `QUEUE_CONNECTION=database`. Restaurar o banco ja limpa
os tres; o fingerprint ignora `sessions`, `cache`, `cache_locks`, `jobs`,
`job_batches` e `failed_jobs`. Com Redis, um servico `cache` e `FLUSHALL` no
reset. Volume de `storage/app` esvaziado e restaurado; `storage/logs` e
`storage/framework` ficam fora do fingerprint.

## Fakes comuns

`MAIL_MAILER=smtp` apontando para um mailpit na rede (ou `log`); disco S3 → um
emulador de object storage na rede, ou `FILESYSTEM_DISK=local`;
`BROADCAST_CONNECTION=log`; chave de servico de terceiro → stub HTTP que
registra as requisicoes.

## Autenticacao no self-test

Login por formulario: `GET /login`, extrair o `_token` do HTML (cookie de
sessao no jar), `POST /login` com `_token`, e-mail e senha da persona, depois a
requisicao que muda estado com o mesmo `_token`. Sanctum em modo SPA:
`GET /sanctum/csrf-cookie` e o header `X-XSRF-TOKEN`. API com token:
`Authorization: Bearer`.
