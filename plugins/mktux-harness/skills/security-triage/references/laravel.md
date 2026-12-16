# Perfil Laravel — security triage

Carregado pela skill `security-triage` quando o perfil Laravel casa na raiz do
projeto e repassado verbatim ao agent `security-fixplan` como
`profile_guidance`. Sao pistas deste stack para o `FIXES.md`: o teste existente
do projeto e o `AGENTS.md` decidem quando discordam.

## Teste de regressao

- Feature test em `tests/Feature/` (ex.: `tests/Feature/Security/<Nome>Test.php`),
  em Pest ou PHPUnit — o que o projeto ja usa (`tests/Pest.php` existe → Pest).
- Atores pelas factories (`User::factory()`), com o papel e a posse do PoC; o
  dono do recurso e outro usuario da factory. Autenticacao por
  `actingAs($user)`; nunca login com senha.
- Requisicao pelo cliente de teste: `$this->getJson`, `putJson`, `postJson`
  (ou `get`/`post` em rota web, com `withSession` quando a rota exige). Componente
  Livewire: `Livewire::actingAs($a)->test(Componente::class, [...])->set('id', $idDoB)->call('acao')`
  e a asserção de recusa (`assertForbidden`, `assertStatus(404)`) ou de estado
  inalterado (`assertDatabaseHas` com o valor antigo).
- Banco limpo por teste: `RefreshDatabase` (ou o trait que o projeto usa).
- Comando ou job sem HTTP: `$this->artisan('comando', [...])` ou o job
  despachado com `dispatchSync`.

## Correcao

- Controle no lugar onde o Laravel o centraliza: policy registrada e
  `authorize`/`can` no controller, middleware na rota ou no grupo, Form Request
  com `authorize()` e `rules()`, `$fillable`/`$guarded` no model, `#[Locked]`
  em propriedade publica de componente Livewire que guarda ID.
- Migration so quando inevitavel; diga na task (o sandbox da auditoria precisa
  ser refeito).

## Dependencia

- Atualizar so o pacote: `composer update <vendor/pacote> --with-dependencies`
  (pacote PHP) ou `npm install <pacote>@<versao>` (front). `**Arquivos:**`:
  `composer.json` quando a restricao muda, e `composer.lock`.
- Guarda de versao no teste, quando o caminho vulneravel nao e alcancavel pelo
  cliente de teste: `Composer\InstalledVersions::getVersion('<vendor/pacote>')`
  comparado com `version_compare`.
