# Perfil Node.js — security triage

Carregado pela skill `security-triage` quando o perfil Node casa na raiz do
projeto e repassado verbatim ao agent `security-fixplan` como
`profile_guidance`. Sao pistas deste stack para o `FIXES.md`: o teste existente
do projeto e o `AGENTS.md` decidem quando discordam.

## Teste de regressao

- Runner do projeto (`vitest`, `jest`, `node:test`, `mocha`), no diretorio e
  com o sufixo que os testes existentes usam (`*.test.ts`, `__tests__/`,
  `test/`).
- HTTP pelo cliente que o projeto ja usa: `supertest` sobre o `app` exportado
  (Express, Koa), `app.inject` (Fastify), `Test.createTestingModule` +
  `supertest` (NestJS), ou a funcao de rota chamada direto (Next.js route
  handler).
- Atores pelas fixtures ou factories do projeto, com o papel e a posse do PoC;
  autenticacao pelo helper de login dos testes existentes (cookie de sessao ou
  token assinado com o segredo de teste) — nunca valores do `personas.env`.
- Banco isolado como os testes existentes fazem (transacao por teste, banco de
  teste, container de teste).

## Correcao

- Controle no lugar onde o framework o centraliza: middleware na rota ou no
  router, guard (NestJS), hook `preHandler` (Fastify), validacao de schema
  (`zod`, `joi`, `class-validator`) na borda, filtro por dono na camada de
  acesso a dados.
- Migration so quando inevitavel; diga na task (o sandbox da auditoria precisa
  ser refeito).

## Dependencia

- Atualizar so o pacote, pelo gerenciador do lockfile: `npm install
  <pacote>@<versao>`, `pnpm update <pacote>@<versao>`, `yarn up
  <pacote>@<versao>`. Dependencia transitiva: `overrides` (npm),
  `pnpm.overrides` ou `resolutions` (yarn) no `package.json`.
  `**Arquivos:**`: `package.json` e o lockfile.
- Guarda de versao no teste: `version` de `node_modules/<pacote>/package.json`
  (ou `require('<pacote>/package.json').version`) comparada com a primeira
  versao corrigida.
