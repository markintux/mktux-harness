# Perfil Python — security sandbox

Carregado pela skill `security-sandbox` quando o perfil Python casa na raiz do
projeto e repassado verbatim ao agent `security-sandbox` como
`profile_guidance`. Sao pistas deste stack: versao, comando e driver vem do
`pyproject.toml`, do lockfile, do `.env.example` e do `AGENTS.md` do projeto
antes de entrar num arquivo do sandbox. Identifique o framework pelas
dependencias (`django`, `fastapi`, `flask`, `starlette`).

## Wrapper de dev

Nao ha wrapper padrao. `uv run` e `poetry run` sao a forma do projeto chamar o
proprio ambiente, nao um ambiente de dev: dentro da imagem eles continuam
validos. O compose de dev so informa versoes (Python, banco, Redis, broker).

## Imagem da app

- Base `python:<versao>-slim` (de `.python-version`, `requires-python` ou do
  Dockerfile de dev).
- `pyproject.toml` e o lockfile copiados para o contexto de build em
  `sandbox/`; instalacao congelada, sem o projeto em si: `uv sync --frozen
  --no-install-project` (com `UV_PROJECT_ENVIRONMENT` fora da raiz, ex.:
  `/opt/venv`), `poetry install --no-root` ou `pip install -r requirements.txt`
  com versoes fixas. O virtualenv mora na imagem, fora da raiz montada, e entra
  no `PATH`.
- Fontes montadas `:ro` entrada por entrada (o pacote da app, `manage.py`,
  `templates/`, `migrations/`, arquivos de config do topo).

## Ambiente

- Django: `DEBUG=False`; `SECRET_KEY` de 50 caracteres gerado para o sandbox;
  `ALLOWED_HOSTS` inclui `app` (o host que o runner usa — sem ele, toda
  requisicao volta 400); `CSRF_TRUSTED_ORIGINS` inclui o `SANDBOX_BASE_URL`.
- Flask/FastAPI: `SECRET_KEY`/`JWT_SECRET` gerados; nenhum modo debug.
- Settings por modulo (`DJANGO_SETTINGS_MODULE`): o de producao do projeto,
  com o banco e os servicos apontados para a rede do sandbox.

## Servicos e comandos

- HTTP: o comando de producao do projeto (gunicorn ou uvicorn sobre o modulo
  WSGI/ASGI, do `Procfile`, do Dockerfile ou do `AGENTS.md`), escutando em
  `0.0.0.0:8080`. `runserver` com `DEBUG=False` nao serve estaticos: rode
  `collectstatic --noinput` no `up` para um volume, ou use o WhiteNoise do
  projeto.
- Migrations: `python manage.py migrate --noinput`, `alembic upgrade head` ou
  `flask db upgrade`. Fixtures e seeds: o comando do projeto (`loaddata`,
  command de management, script do `pyproject`).
- Worker (entradas `job`/`consumer`): `celery -A <app> worker` com o broker na
  rede; nada de `celery beat` como daemon — tarefa agendada roda sob demanda por
  `exec --in app`.
- Personas: script em `sandbox/seed/` que sobe a app (`django.setup()` ou a
  factory da app) e cria as contas pelo caminho do projeto
  (`User.objects.create_user`, o servico de usuario) — hash e papel de verdade.
  Roda com `dc exec -T app python /sandbox/seed/<arquivo>.py`.

## Reset e fingerprint

Django guarda sessao em `django_session` (backend de banco) — fora do
fingerprint; com cache em Redis, `FLUSHALL` no reset. Tabelas de resultado do
Celery (`django_celery_results_*`) e de lock tambem ficam fora. Volume de
`MEDIA_ROOT` esvaziado e restaurado.

## Fakes comuns

`EMAIL_BACKEND` SMTP apontando para um mailpit na rede (ou o backend de
console); storage S3 → emulador de object storage; API de terceiro → stub HTTP
que registra as requisicoes.

## Autenticacao no self-test

Django: `GET` na pagina de login, `csrfmiddlewaretoken` do HTML e cookie
`csrftoken` no jar, `POST` com usuario e senha da persona, depois a requisicao
que muda estado com o mesmo token (header `X-CSRFToken` em API). Flask-WTF:
`csrf_token` do formulario. API com token (DRF, FastAPI OAuth2): login pela
rota do projeto e `Authorization: Bearer`.
