# Perfil Node.js — security recon

Carregado pela skill `security-recon` quando o perfil Node casa na raiz do
projeto (`package.json`, sem marcador de outro perfil) e repassado verbatim aos
agents `security-recon` e `security-surface` como `profile_guidance`. Sao pistas
deste stack: todo comando abaixo e conferido contra o `AGENTS.md` e os arquivos
do projeto antes de entrar num script. Identifique o framework pelo
`package.json` (`express`, `@nestjs/core`, `fastify`, `next`, `koa`, `hono`)
antes de escolher a linha.

## Wrapper de dev

Nao ha wrapper padrao. Quando o `AGENTS.md` manda rodar dentro de um container
(`docker compose exec <servico> ...`), o comando de listagem segue a mesma
forma. Nada que suba servidor, conecte em banco ou rode migration entra no
`enumerate.sh`.

## Entradas por kind

| Kind | Runtime | Estatico |
|---|---|---|
| `http` | Fastify: `printRoutes()` num script que so constroi a app, sem `listen` | Express/Koa/Hono: `app.<metodo>(`, `router.<metodo>(` e `app.use('<prefixo>', router)` para compor o caminho. NestJS: `@Controller('<prefixo>')` + `@Get(`/`@Post(`/... e o `setGlobalPrefix`. Next.js: `app/**/route.(ts\|js)` (cada funcao exportada `GET`/`POST`/... e um metodo) e `pages/api/**` |
| `action` | — | Next.js Server Actions: funcoes de arquivos ou blocos com `'use server'` — `<arquivo>::<funcao>` |
| `graphql` | — | `*.graphql`/`typeDefs` (campos de `Query` e `Mutation`); NestJS `@Resolver` com `@Query`/`@Mutation` |
| `ws` | — | socket.io `socket.on('<evento>'`; NestJS `@SubscribeMessage('<evento>')`; `ws` `on('message'` |
| `job` | — | BullMQ `new Worker('<fila>'`, NestJS `@Processor('<fila>')`, Agenda `define('<nome>'` |
| `consumer` | — | Kafka `consumer.subscribe`, `amqplib` `consume(`, SQS `ReceiveMessage` — um por topico/fila |
| `schedule` | — | `node-cron` `schedule(`, NestJS `@Cron(`, `setInterval` em processo de worker |
| `cli` | — | `bin` do `package.json`, comandos `commander`/`yargs` |

Next.js: `middleware.ts` e um estagio do pipeline, nao uma entrada.

## Mecanismos globais — onde olhar

| Mecanismo | Onde |
|---|---|
| Autenticacao | `passport` e estrategias, `express-session`/`cookie-session`, `jsonwebtoken.verify` (algoritmos aceitos, segredo), NextAuth/Auth.js, guards do NestJS |
| Autorizacao | middleware de papel, guards e `@Roles`, CASL, filtros por dono nas queries |
| Request hardening | `helmet`, `cors` (origem `*` com credenciais), protecao CSRF em app com cookie de sessao, `app.set('trust proxy')`, flags de cookie |
| Ambiente e exposicao | `NODE_ENV`, stack trace na resposta, rotas de debug/health com detalhe, painel de fila (Bull Board) |
| Entrada e persistencia | validacao (`zod`, `joi`, `class-validator` com `ValidationPipe({ whitelist: true })`), Prisma `$queryRawUnsafe`, TypeORM `query(`, Sequelize `literal(`, Mongo com objeto do request no filtro (injecao de operador), templates sem escape (EJS `<%-`, Handlebars `{{{`), `dangerouslySetInnerHTML`, `child_process` |
| Integridade | `eval`/`new Function`/`vm`, desserializacao, verificacao de assinatura de webhook |
| Arquivos | `multer` e o destino, `express.static`, `res.sendFile` com caminho do request |
| Requisicoes de saida | `fetch`/`axios`/`got` com URL derivada do request |
| Rate limiting | `express-rate-limit`, `@nestjs/throttler` |
| Erros | middleware de erro de 4 argumentos, exception filters do NestJS, `unhandledRejection` |

## Papeis

Campo de papel no usuario/JWT, guards e decorators de papel, escopos de API
key. Tenancy: coluna de tenant aplicada por middleware ou extensao do ORM.

## Lockfiles e auditoria de dependencias

- `package-lock.json` → `npm audit --json --package-lock-only`
- `pnpm-lock.yaml` → `pnpm audit --json`
- `yarn.lock` → `yarn npm audit --json` (berry) / `yarn audit --json` (classic)

## Pontos cegos da enumeracao estatica

Rotas montadas em loop ou a partir de config, prefixo composto em varios
`app.use`, rotas de plugin, e handlers registrados por pacote.
