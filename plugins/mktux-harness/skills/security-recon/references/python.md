# Perfil Python — security recon

Carregado pela skill `security-recon` quando o perfil Python casa na raiz do
projeto (`pyproject.toml` com secao de projeto) e repassado verbatim aos agents
`security-recon` e `security-surface` como `profile_guidance`. Sao pistas deste
stack: todo comando abaixo e conferido contra o `AGENTS.md` e os arquivos do
projeto antes de entrar num script. Identifique o framework pelas dependencias
(`django`, `djangorestframework`, `fastapi`, `flask`, `starlette`) antes de
escolher a linha.

## Wrapper de dev

O comando roda pelo gerenciador do projeto, como o `AGENTS.md` documenta
(`uv run`, `poetry run`, o venv ativo, ou `docker compose exec <servico>`).
Importar a app para listar rotas e leitura; subir servidor, conectar em banco
ou rodar migration nao entra no `enumerate.sh`.

## Entradas por kind

| Kind | Runtime | Estatico |
|---|---|---|
| `http` | Django: percorrer `django.urls.get_resolver()` num `manage.py shell -c` (ve as rotas do admin e de pacotes), ou `manage.py show_urls` quando `django-extensions` esta instalado. FastAPI/Starlette: importar a app e listar `app.routes` (metodos + `path`). Flask: `flask routes` | Django: `path(`/`re_path(` e `include(` nos `urls.py`; DRF: `router.register` gera list/create/retrieve/update/partial_update/destroy e cada `@action`. FastAPI: `@app.<metodo>(`/`@router.<metodo>(` com o `prefix` do `APIRouter` e do `include_router` |
| `graphql` | — | Graphene/Strawberry/Ariadne: campos de `Query` e `Mutation` |
| `ws` | — | Django Channels: `websocket_urlpatterns` e os consumers; FastAPI `@app.websocket(` |
| `job` | — | Celery `@shared_task`/`@app.task`, RQ, Dramatiq `@actor` |
| `consumer` | — | consumidores de Kafka/RabbitMQ/SQS (um por topico/fila) |
| `schedule` | — | Celery beat (`beat_schedule`), APScheduler, `django-crontab` |
| `cli` | — | comandos Django em `*/management/commands/*.py`, Click/Typer, `[project.scripts]` do `pyproject.toml` |

## Mecanismos globais — onde olhar

| Mecanismo | Onde |
|---|---|
| Autenticacao | `AUTHENTICATION_BACKENDS`, `django-allauth`, `DEFAULT_AUTHENTICATION_CLASSES` do DRF, dependencias de auth do FastAPI (`Depends`, `OAuth2PasswordBearer`), verificacao de JWT |
| Autorizacao | `DEFAULT_PERMISSION_CLASSES` e `permission_classes`, `@permission_required`/`@login_required`, filtros por dono no `get_queryset` |
| Request hardening | `MIDDLEWARE` (`CsrfViewMiddleware`, `SecurityMiddleware`), `@csrf_exempt`, `CORS_*`, `ALLOWED_HOSTS`, `SECURE_*`, `SESSION_COOKIE_SECURE`, `CSRF_TRUSTED_ORIGINS` |
| Ambiente e exposicao | `DEBUG`, admin do Django exposto, `/docs` e `/openapi.json` do FastAPI em producao |
| Segredos e criptografia | `SECRET_KEY`, `PASSWORD_HASHERS`, `secrets` vs `random` |
| Entrada e persistencia | forms e serializers, `.raw(`, `.extra(`, `cursor.execute` com f-string, `text()` do SQLAlchemy com interpolacao, `mark_safe`, `\|safe`, `autoescape` do Jinja2, `subprocess` com `shell=True` |
| Integridade | `pickle.loads`, `yaml.load` sem `SafeLoader`, `signing`, verificacao de assinatura de webhook |
| Arquivos | `MEDIA_ROOT`/`MEDIA_URL`, `FileResponse` com caminho do request, `UploadFile` |
| Requisicoes de saida | `requests`/`httpx` com URL derivada do request |
| Rate limiting | `django-ratelimit`, throttles do DRF, `slowapi` |
| Erros | `handler500`, exception handlers do FastAPI, logging de excecao |

## Papeis

Grupos e permissions do Django, `is_staff`/`is_superuser` (bypass do admin),
claims do token. Tenancy: `django-tenants` ou filtro por tenant no queryset.

## Lockfiles e auditoria de dependencias

- `requirements*.txt` com versoes fixadas → `pip-audit -r <arquivo> -f json`
- `poetry.lock`, `uv.lock`, `Pipfile.lock` → `osv-scanner scan source -r --format json .`
  (le esses lockfiles direto); `pip-audit` so quando o projeto ja exporta um
  requirements fixado

## Pontos cegos da enumeracao estatica

`include()` encadeado, rotas de pacote (admin, allauth), routers do DRF com
`@action` herdada e rotas montadas a partir de config.
