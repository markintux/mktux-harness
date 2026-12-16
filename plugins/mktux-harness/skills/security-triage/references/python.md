# Perfil Python — security triage

Carregado pela skill `security-triage` quando o perfil Python casa na raiz do
projeto e repassado verbatim ao agent `security-fixplan` como
`profile_guidance`. Sao pistas deste stack para o `FIXES.md`: o teste existente
do projeto e o `AGENTS.md` decidem quando discordam.

## Teste de regressao

- `pytest` (ou o runner do projeto), em `tests/` com o padrao de nome dos
  testes existentes (`test_<nome>.py`).
- HTTP pelo cliente de teste do framework: `client` do Django
  (`self.client.force_login(user)` ou a fixture `client` do `pytest-django`),
  `TestClient` do FastAPI/Starlette (com `app.dependency_overrides` para o ator
  autenticado), `app.test_client()` do Flask.
- Atores pelas factories ou fixtures do projeto (`factory_boy`, fixtures do
  pytest, `baker`), com o papel e a posse do PoC; nunca valores do
  `personas.env`.
- Banco isolado como os testes existentes fazem (`@pytest.mark.django_db`,
  transacao por teste, banco de teste).

## Correcao

- Controle no lugar onde o framework o centraliza: permission class ou
  `get_queryset` filtrado pelo dono (Django REST Framework), decorator ou mixin
  de view (Django), dependencia (`Depends`) de autorizacao (FastAPI), validacao
  na borda (`serializer`, `pydantic`).
- Migration so quando inevitavel; diga na task (o sandbox da auditoria precisa
  ser refeito).

## Dependencia

- Atualizar so o pacote, pelo gerenciador do lockfile: `uv lock
  --upgrade-package <pacote>`, `poetry update <pacote>`, ou o pin novo no
  `requirements*.txt` (recompilado com `pip-compile
  --upgrade-package <pacote>` quando o projeto usa `pip-tools`).
  `**Arquivos:**`: o manifest quando a restricao muda, e o lockfile.
- Guarda de versao no teste: `importlib.metadata.version("<pacote>")`
  comparada com a primeira versao corrigida (`packaging.version.Version`).
