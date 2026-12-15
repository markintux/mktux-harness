# Perfil Node.js — security sandbox

Carregado pela skill `security-sandbox` quando o perfil Node casa na raiz do
projeto e repassado verbatim ao agent `security-sandbox` como
`profile_guidance`. Sao pistas deste stack: versao, comando e driver vem do
`package.json`, do lockfile, do `.env.example` e do `AGENTS.md` do projeto
antes de entrar num arquivo do sandbox. Identifique o framework pelo
`package.json` (`express`, `@nestjs/core`, `fastify`, `next`, `koa`, `hono`).

## Wrapper de dev

Nao ha wrapper padrao. O compose de dev do projeto so informa versoes (Node,
banco, Redis). Comando documentado como `docker compose exec <svc> npm run <x>`
vira `dc exec -T app npm run <x>`.

## Imagem da app

- Base `node:<major>` (de `.nvmrc`, `.node-version`, `engines.node` ou do
  Dockerfile de dev).
- `package.json` e o lockfile copiados para o contexto de build em `sandbox/`;
  instalacao congelada na imagem: `npm ci`, `pnpm install --frozen-lockfile`
  (com `corepack enable`) ou `yarn install --immutable`. `node_modules/` mora na
  imagem.
- ORM com cliente gerado (Prisma): copie o `schema.prisma` para o contexto e
  rode `prisma generate` na imagem — o engine e baixado ali, nao no boot.
- Fontes montadas `:ro` entrada por entrada (`src`, `public`, `prisma`,
  arquivos de config do topo).

## Build

TypeScript, Next.js (`next build`) e NestJS (`nest build`) precisam do codigo
para compilar, e o codigo so chega montado. Rode o build no `up`, na primeira
provisao, com a saida (`dist/`, `.next/`) num volume nomeado. O fingerprint
pode ignorar esse volume — diga em `## Reset`, como todo ponto cego. Build que
precisa de rede (ex.: `next/font/google`) falha sem internet: registre em
`## Limits` e use o que o projeto tiver de alternativa local.
`NEXT_TELEMETRY_DISABLED=1`.

## Ambiente

- `NODE_ENV=production`; nenhum flag de debug.
- Segredos gerados para o sandbox: `JWT_SECRET`, `SESSION_SECRET`,
  `AUTH_SECRET`/`NEXTAUTH_SECRET` (32+ caracteres), no formato que a lib exige.
- URL publica da app (`NEXTAUTH_URL`, `APP_URL`, `BASE_URL`) =
  `SANDBOX_BASE_URL`.

## Servicos e comandos

- HTTP: o comando de producao do projeto (`npm start`, `node dist/main.js`,
  `next start -p 8080`), escutando em `0.0.0.0`. Health: rota que passe pela
  app, nao arquivo estatico.
- Migrations: o comando do ORM do projeto — `prisma migrate deploy`,
  `typeorm migration:run`, `knex migrate:latest`, `sequelize db:migrate`,
  `drizzle-kit migrate`. Seeds: `prisma db seed`, `knex seed:run` ou o script
  do `package.json`.
- Worker (entradas `job`/`consumer`): o processo do projeto (BullMQ, Agenda) com
  o broker dentro da rede.
- Personas: script em `sandbox/seed/` que importa o servico de usuario ou o ORM
  do projeto e cria as contas com o hash de verdade (bcrypt/argon2) e o papel de
  verdade. Roda com `dc exec -T app node /sandbox/seed/<arquivo>`.

## Reset e fingerprint

Sessao em memoria (`express-session` sem store) e estado: o reset reinicia o
processo da app. Store em Redis → `FLUSHALL`. Tabela de sessao no banco
(`connect-pg-simple`: `session`) e tabelas de fila ficam fora do fingerprint.

## Fakes comuns

SMTP → mailpit na rede; S3 → emulador de object storage; API de terceiro →
stub HTTP que registra as requisicoes, com a base URL do SDK apontada para ele.

## Autenticacao no self-test

Sessao por cookie: login pela rota do projeto, cookie no jar. CSRF
(`csrf-csrf`, `csurf`): token do formulario ou do endpoint do projeto, no
header ou no corpo que a lib espera. Next.js Server Actions comparam o
`Origin` com o `Host`: mande `Origin: $SANDBOX_BASE_URL`. JWT: login pela API e
`Authorization: Bearer`.
