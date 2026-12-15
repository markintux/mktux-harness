#!/usr/bin/env bash
# profiles/python/profile.sh — perfil Python com pytest.
#
# Contrato em scripts/lib/profile.sh. Sourced: so define funcoes. Roda sob o
# `set -euo pipefail` do ralph.sh.

profile_detect() {
  [ -f "$1/pyproject.toml" ] &&
    grep -qE '^\[(project|tool\.poetry|tool\.pytest[^]]*|build-system)\]' "$1/pyproject.toml"
}

python_has_pytest_config() {
  [ -f pytest.ini ] || grep -qF '[tool.pytest' pyproject.toml
}

python_pytest_in_dev_extra() {
  awk '
    /^\[project\.optional-dependencies\]$/ { optional=1; next }
    optional && /^\[/ { exit }
    optional && /^[[:space:]]*("[^"]+"|[A-Za-z0-9_-]+)[[:space:]]*=/ {
      key=$0
      sub(/=.*/, "", key)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
      gsub(/^"|"$/, "", key)
      dev=(key == "dev")
    }
    dev && /pytest/ { found=1 }
    END { exit !found }
  ' pyproject.toml
}

profile_test_cmd() {
  python_has_pytest_config || return 0
  if [ -f uv.lock ]; then
    echo "uv run pytest"
  elif [ -f poetry.lock ]; then
    echo "poetry run pytest"
  else
    echo "pytest"
  fi
}

profile_preflight() {
  local cmd="$1" first runner
  first="${cmd%% *}"
  runner="$(basename -- "$first")"

  case "$runner" in
    uv)
      if ! command -v uv > /dev/null 2>&1; then
        fail "Perfil Python detectado com uv.lock, mas uv nao esta no PATH."
        exit 1
      fi
      [[ "$cmd" == *pytest* ]] || return 0
      if ! uv run --no-sync pytest --version > /dev/null 2>&1; then
        fail "Perfil Python detectado, mas pytest nao esta instalado no ambiente uv."
        if python_pytest_in_dev_extra; then
          fail "Rode 'uv sync --extra dev' antes de iniciar o ralph."
        else
          fail "Sincronize as dependencias de desenvolvimento antes de iniciar o ralph."
        fi
        exit 1
      fi
      ;;
    poetry)
      if ! command -v poetry > /dev/null 2>&1; then
        fail "Perfil Python detectado com poetry.lock, mas poetry nao esta no PATH."
        exit 1
      fi
      [[ "$cmd" == *pytest* ]] || return 0
      if ! poetry run pytest --version > /dev/null 2>&1; then
        fail "Perfil Python detectado, mas pytest nao esta instalado no ambiente Poetry."
        fail "Instale as dependencias de desenvolvimento antes de iniciar o ralph."
        exit 1
      fi
      ;;
    pytest)
      if ! command -v pytest > /dev/null 2>&1; then
        fail "Perfil Python detectado, mas pytest nao esta no PATH."
        fail "Ative ou prepare o ambiente de desenvolvimento antes de iniciar o ralph."
        exit 1
      fi
      ;;
  esac
}

profile_prompt_notes() {
  if [ -f uv.lock ]; then
    echo "O projeto usa uv: rode ferramentas Python no ambiente do projeto via 'uv run'."
  elif [ -f poetry.lock ]; then
    echo "O projeto usa Poetry: rode ferramentas Python via 'poetry run'."
  else
    echo "O projeto usa Python: respeite o ambiente virtual e os comandos documentados."
  fi
  if grep -qF '[tool.ruff' pyproject.toml; then
    echo "Ruff esta configurado no pyproject.toml; use o comando documentado pelo projeto."
  fi
  local runner
  runner="$(profile_test_cmd)"
  if [ -n "$runner" ]; then
    echo "Teste focado: '$runner <caminho/test_arquivo.py>::<test_nome>'."
  fi
}

profile_hook() { return 0; }

# Auditoria de seguranca (ralph --audit): o que conferir NESTE stack para cada
# tag do SURFACE.md. O checklist generico vem do core; isto so acrescenta os
# nomes concretos do ecossistema. Uma linha "- " por ponto; tag sem nota = nada.
profile_security_notes() {
  case "$1" in
    unauth) cat << 'EOT'
- Django: view sem `login_required`/`LoginRequiredMixin`; DRF: `permission_classes` da view e `DEFAULT_PERMISSION_CLASSES` (o default e AllowAny); FastAPI: rota sem `Depends` de usuario; Flask: sem `login_required`
EOT
      ;;
    takes-id) cat << 'EOT'
- `get_object_or_404(Model, pk=pk)` sem o dono no filtro; DRF `get_queryset` devolvendo `objects.all()`; `session.get(Model, id)` sem checar o dono
EOT
      ;;
    mutates) cat << 'EOT'
- `@csrf_exempt` em view que muta; FastAPI/Flask com sessao em cookie nao tem CSRF embutido (Flask-WTF `CSRFProtect`?)
- validacao (Form, serializer, modelo pydantic) de todo campo gravado
EOT
      ;;
    mass-assign) cat << 'EOT'
- `ModelSerializer`/`ModelForm` com `fields = '__all__'` ou sem `read_only_fields`; `Model(**request.json)`; laco de `setattr` com o corpo; pydantic com `extra = 'allow'`
EOT
      ;;
    raw-query) cat << 'EOT'
- `cursor.execute(f"...")`, `.raw()`, `.extra()`, `RawSQL`, SQLAlchemy `text()` com f-string/format em vez de parametro
- `order_by(request.GET[...])` ou nome de coluna do request sem allowlist
EOT
      ;;
    upload) cat << 'EOT'
- `content_type` do upload e declarado pelo cliente; `upload_to` com o nome original; `MEDIA_ROOT` servido direto pelo servidor web
EOT
      ;;
    file-path) cat << 'EOT'
- `os.path.join(base, entrada)` (entrada absoluta descarta a base); `send_file`/`FileResponse`/`open` com input; `safe_join`/`secure_filename` ausentes
EOT
      ;;
    outbound-http) cat << 'EOT'
- `requests`/`httpx` com URL do usuario; `requests` sem `timeout` espera para sempre; `allow_redirects`; `verify=False`
EOT
      ;;
    redirect) cat << 'EOT'
- `redirect(request.GET['next'])` sem `url_has_allowed_host_and_scheme` (Django) ou checagem de host
EOT
      ;;
    renders-html) cat << 'EOT'
- `mark_safe`, filtro `|safe`, `{% autoescape off %}`, `Markup()`; Jinja2 `Environment` sem `autoescape`; `render_template_string` com input (SSTI)
EOT
      ;;
    exec) cat << 'EOT'
- `subprocess` com `shell=True` ou string montada, `os.system`, `os.popen`; `eval`/`exec` com input
EOT
      ;;
    deserialize) cat << 'EOT'
- `pickle.loads`, `yaml.load` sem `SafeLoader`, `jsonpickle`, `shelve`, `marshal` sobre dado do cliente, do cache ou da fila
EOT
      ;;
    auth-flow) cat << 'EOT'
- sessao trocada depois do login (`login()` do Django faz; codigo proprio?); `SECRET_KEY` literal; `PASSWORD_RESET_TIMEOUT`; sessao do Flask e assinada, nao cifrada
EOT
      ;;
    token) cat << 'EOT'
- `secrets` x `random`; `hmac.compare_digest`; PyJWT `decode` com `algorithms` explicito e expiracao
EOT
      ;;
    privileged) cat << 'EOT'
- `is_staff`/`is_superuser`/`IsAdminUser` na view x so no template; admin do framework exposto sem restricao
EOT
      ;;
    money) cat << 'EOT'
- `float` para dinheiro (use `Decimal`); `select_for_update` dentro de `transaction.atomic` no saldo/estoque
EOT
      ;;
    pii) cat << 'EOT'
- serializer/schema de resposta com campos internos; `DEBUG=True` (pagina de erro com settings); request inteiro no log
EOT
      ;;
    webhook-in) cat << 'EOT'
- assinatura verificada sobre o corpo cru (`request.body`/`await request.body()`) com `hmac.compare_digest`; replay; `csrf_exempt` sem assinatura
EOT
      ;;
    rate-sensitive) cat << 'EOT'
- throttling (DRF, slowapi, extensoes) na acao; `REMOTE_ADDR` x `X-Forwarded-For` atras de proxy
EOT
      ;;
    third-party) cat << 'EOT'
- credencial lida do ambiente/settings (nunca literal); timeout e excecao da chamada tratados sem liberar o fluxo
EOT
      ;;
  esac
  return 0
}
