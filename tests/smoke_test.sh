#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Подключаем тестируемые модули (функции загружаются в текущую оболочку)
# shellcheck source=../scripts/sanitize.sh
source "${ROOT_DIR}/scripts/sanitize.sh"
# shellcheck source=../scripts/github.sh
source "${ROOT_DIR}/scripts/github.sh"
# shellcheck source=../scripts/providers.sh
source "${ROOT_DIR}/scripts/providers.sh"

PASS_COUNT=0
FAIL_COUNT=0

# Временная папка для захвата моков; автоматически удаляется при выходе
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf '  [PASS] %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf '  [FAIL] %s\n' "$1" >&2
}

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$name"
  else
    fail "$name (expected: '${expected}', got: '${actual}')"
  fi
}

assert_contains() {
  local name="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$name"
  else
    fail "$name (expected substring '${needle}' not found)"
  fi
}

assert_not_contains() {
  local name="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    pass "$name"
  else
    fail "$name (unexpected substring '${needle}' found)"
  fi
}

assert_rc() {
  local name="$1" expected_rc="$2"
  shift 2
  local actual_rc
  if "$@" >/dev/null 2>&1; then
    actual_rc=0
  else
    actual_rc=$?
  fi
  assert_eq "$name" "$expected_rc" "$actual_rc"
}

# --- тесты под безопасный тег '?ai' + проверка граничных случаев ---
echo "=== 1. Тесты детектора тега ?ai (has_trigger_tag) ==="
assert_rc "тег ?ai в тексте" 0 has_trigger_tag "Привет, ?ai! Проверь задачу." "?ai"
assert_rc "тег ?AI без учёта регистра" 0 has_trigger_tag "?AI помоги с декомпозицией" "?ai"
assert_rc "тег (?ai) в скобках" 0 has_trigger_tag "Нужен (?ai) для анализа" "?ai"
assert_rc "дефолтный тег без 2-го аргумента" 0 has_trigger_tag "Посмотри ?ai"
assert_rc "игнорирует URL-параметр ?ai=1" 1 has_trigger_tag "Смотри https://site.com/?ai=1" "?ai"
assert_rc "игнорирует URL с /?ai" 1 has_trigger_tag "Смотри https://site.com/?ai" "?ai"
assert_rc "игнорирует слитное foo?ai" 1 has_trigger_tag "Странный токен foo?ai" "?ai"
assert_rc "игнорирует ?air" 1 has_trigger_tag "Нужен ?air для проветривания" "?ai"
assert_rc "игнорирует ?ai-bot" 1 has_trigger_tag "Это сделал ?ai-bot" "?ai"
assert_rc "игнорирует my_?ai" 1 has_trigger_tag "Проверка my_?ai" "?ai"
assert_rc "игнорирует ?ai в бэктиках" 1 has_trigger_tag 'Упомянул `?ai` в коде' "?ai"
assert_rc "молчит при пустом описании (тег удалён)" 1 has_trigger_tag "" "?ai"
assert_rc "отказ при пустом trigger_tag" 1 has_trigger_tag "Любой текст" ""
assert_rc "отказ при пробельном trigger_tag" 1 has_trigger_tag "Любой текст" "   "
assert_rc "кастомный тег со скобками [ai]" 0 has_trigger_tag "Задача для [ai] тут" "[ai]"
assert_rc "кастомный [ai] не срабатывает на ai" 1 has_trigger_tag "Просто ai тут" "[ai]"

big_issue="?ai $(printf 'x%.0s' {1..200000})"
assert_rc "длинный текст 200КБ с ?ai в начале (без SIGPIPE)" 0 has_trigger_tag "$big_issue" "?ai"

echo "=== 2. Тесты сканера секретов и усечения (sanitize.sh) ==="
AI_SECRET_HITS=0
raw_secret_text="Токен ghp_1234567890abcdefghij123456 и sk-proj-abcdef1234567890 и AWS AKIA1234567890ABCDEF"
masked_secret_text="$(sanitize_text "$raw_secret_text")"
assert_contains "маскирует GitHub token" "[REDACTED_GH_TOKEN]" "$masked_secret_text"
assert_contains "маскирует API key sk-..." "[REDACTED_API_KEY]" "$masked_secret_text"
assert_contains "маскирует AWS key" "[REDACTED_AWS_KEY]" "$masked_secret_text"
assert_not_contains "удаляет исходный ghp_" "ghp_123456" "$masked_secret_text"
assert_not_contains "удаляет исходный sk-" "sk-proj-abcdef" "$masked_secret_text"

# Для проверки счётчика AI_SECRET_HITS вызываем sanitize_text не в subshell $(),
# а проверяем на чистом тексте без секретов, что счётчик не растёт (в subshell переменная не возвращается в родителя)
AI_SECRET_HITS=0
clean_text="$(sanitize_text "Сервис auth-service общается с PostgreSQL по gRPC")"
assert_eq "не портит обычный текст" "Сервис auth-service общается с PostgreSQL по gRPC" "$clean_text"

truncated="$(truncate_text "abcdefghij" 5)"
assert_contains "truncate_text обрезает до лимита" "abcde" "$truncated"
assert_contains "truncate_text добавляет пометку" "текст усечён" "$truncated"

echo "=== 3. Тесты провайдеров и прав доступа ==="
assert_eq "алиас deepseak -> deepseek" "deepseek" "$(normalize_provider "deepseak")"
assert_eq "алиас ChatGPT -> openai" "openai" "$(normalize_provider "ChatGPT")"
assert_eq "алиас cloud -> claude" "claude" "$(normalize_provider "cloud")"
assert_eq "алиас openapi -> openai_compatible" "openai_compatible" "$(normalize_provider "openapi")"
assert_rc "ошибка на неизвестном провайдере" 1 normalize_provider "unknown_llm"
assert_rc "разрешён COLLABORATOR" 0 is_allowed_association "COLLABORATOR" "OWNER,MEMBER,COLLABORATOR"
assert_rc "запрещён NONE" 1 is_allowed_association "NONE" "OWNER,MEMBER,COLLABORATOR"

echo "=== 4. Тесты load_architecture_context (mock gh) ==="
MOCK_GH_LOG="${TMP_DIR}/gh_calls.log"
gh() {
  printf '%s\n' "$*" >>"$MOCK_GH_LOG"
  if [[ "${1:-}" == "api" && "${2:-}" == "graphql" ]]; then
    cat <<'JSON'
{"data":{"repository":{"discussion":{"title":"Arch v2","url":"https://github.com/Val-d-emar/demo/discussions/42","body":"Core design","comments":{"nodes":[{"author":{"login":"Val-d-emar"},"body":"Use gRPC"}]}}}}}
JSON
  else
    printf '# Architecture Doc\nLayer A -> Layer B'
  fi
}

disc_out="$(load_architecture_context "https://github.com/Val-d-emar/demo/discussions/42" "Val-d-emar/demo")"
assert_contains "Discussion: вытянут заголовок" "Arch v2" "$disc_out"
assert_contains "Discussion: вытянут комментарий" "Use gRPC" "$disc_out"
assert_contains "Discussion: вызван graphql" "api graphql" "$(cat "$MOCK_GH_LOG")"

: >"$MOCK_GH_LOG"
file_out="$(load_architecture_context "docs/ARCHITECTURE.md" "Val-d-emar/demo")"
assert_contains "Repo file: получен контент" "Layer A -> Layer B" "$file_out"
assert_contains "Repo file: верный REST endpoint" "repos/Val-d-emar/demo/contents/docs/ARCHITECTURE.md" "$(cat "$MOCK_GH_LOG")"
unset -f gh

echo "=== 5. Тесты call_llm_provider (mock curl) ==="
MOCK_CURL_REQ="${TMP_DIR}/curl_req.json"
MOCK_CURL_HEADERS="${TMP_DIR}/curl_headers.txt"
MOCK_CURL_URL="${TMP_DIR}/curl_url.txt"
MOCK_HTTP_CODE="200"
MOCK_EMPTY_WITH_USAGE="false"

curl() {
  local out_file="" req_src="" url=""
  : >"$MOCK_CURL_HEADERS"
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -o)
      out_file="$2"
      shift 2
      ;;
    -H)
      printf '%s\n' "$2" >>"$MOCK_CURL_HEADERS"
      shift 2
      ;;
    -d)
      req_src="${2#@}"
      shift 2
      ;;
    -X | -w | --max-time) shift 2 ;;
    -sS) shift ;;
    http*)
      url="$1"
      shift
      ;;
    *) shift ;;
    esac
  done

  printf '%s' "$url" >"$MOCK_CURL_URL"
  if [[ -n "$req_src" && -f "$req_src" ]]; then
    cp "$req_src" "$MOCK_CURL_REQ"
  fi

  if [[ "${MOCK_EMPTY_WITH_USAGE}" == "true" ]]; then
    printf '{"choices":[{"finish_reason":"length","message":{"content":""}}],"usage":{"prompt_tokens":10,"completion_tokens":4096,"completion_tokens_details":{"reasoning_tokens":4096}}}' >"$out_file"
  elif [[ "$url" == *"/v1/messages"* ]]; then
    printf '{"stop_reason":"end_turn","content":[{"type":"text","text":"Ответ Claude"}]}' >"$out_file"
  else
    printf '{"choices":[{"finish_reason":"stop","message":{"content":"Ответ OpenAI/DeepSeek"}}]}' >"$out_file"
  fi
  printf '%s' "$MOCK_HTTP_CODE"
}

claude_resp="$(call_llm_provider "claude" "fake-key" "" "" "sys" "usr" 1024 "")"
assert_eq "Claude: текст извлечён" "Ответ Claude" "$claude_resp"
assert_contains "Claude: заголовок anthropic-version 2026-10-21" "anthropic-version: 2026-10-21" "$(cat "$MOCK_CURL_HEADERS")"
assert_eq "Claude: temperature отсутствует в JSON" "null" "$(jq -r '.temperature // "null"' "$MOCK_CURL_REQ")"

openai_resp="$(call_llm_provider "openai" "fake-key" "" "" "sys" "usr" 2048 "high")"
assert_eq "OpenAI: текст извлечён" "Ответ OpenAI/DeepSeek" "$openai_resp"
assert_eq "OpenAI: используется max_completion_tokens" "2048" "$(jq -r '.max_completion_tokens' "$MOCK_CURL_REQ")"
assert_eq "OpenAI: temperature отсутствует в JSON" "null" "$(jq -r '.temperature // "null"' "$MOCK_CURL_REQ")"

MOCK_HTTP_CODE="500"
assert_rc "Ошибка HTTP 500 возвращает код 1" 1 call_llm_provider "deepseek" "fake-key" "" "" "sys" "usr" 1024 "high"

# --- тесты авторежима max_tokens="" и диагностики usage ---
MOCK_HTTP_CODE="200"
ds_auto_resp="$(call_llm_provider "deepseek" "fake-key" "" "" "sys" "usr" "" "high")"
assert_eq "DeepSeek (auto max_tokens): текст извлечён" "Ответ OpenAI/DeepSeek" "$ds_auto_resp"
assert_eq "DeepSeek (auto max_tokens): поле max_tokens не отправляется" "null" "$(jq -r '.max_tokens // "null"' "$MOCK_CURL_REQ")"
assert_eq "DeepSeek: thinking.type=enabled" "enabled" "$(jq -r '.thinking.type' "$MOCK_CURL_REQ")"

claude_auto_resp="$(call_llm_provider "claude" "fake-key" "" "" "sys" "usr" "" "")"
assert_eq "Claude (auto max_tokens): текст извлечён" "Ответ Claude" "$claude_auto_resp"
assert_eq "Claude (auto max_tokens): подставляется обязательный дефолт 8192" "8192" "$(jq -r '.max_tokens' "$MOCK_CURL_REQ")"

openai_auto_resp="$(call_llm_provider "openai" "fake-key" "" "" "sys" "usr" "" "high")"
assert_eq "OpenAI (auto max_tokens): текст извлечён" "Ответ OpenAI/DeepSeek" "$openai_auto_resp"
assert_eq "OpenAI (auto max_tokens): поле max_completion_tokens не отправляется" "null" "$(jq -r '.max_completion_tokens // "null"' "$MOCK_CURL_REQ")"

assert_rc "Отказ при невалидном max_tokens=abc" 1 call_llm_provider "deepseek" "fake-key" "" "" "sys" "usr" "abc" "high"
assert_rc "Отказ при нулевом max_tokens=0" 1 call_llm_provider "deepseek" "fake-key" "" "" "sys" "usr" "0" "high"

MOCK_EMPTY_WITH_USAGE="true"
empty_err_file="${TMP_DIR}/empty_err.txt"
if call_llm_provider "deepseek" "fake-key" "" "" "sys" "usr" "4096" "high" >/dev/null 2>"$empty_err_file"; then
  fail "Пустой content с finish_reason=length должен падать"
else
  pass "Пустой content с finish_reason=length возвращает ошибку"
fi
empty_err_text="$(cat "$empty_err_file")"
assert_contains "В ошибке виден finish_reason=length" "finish_reason=length" "$empty_err_text"
assert_contains "В ошибке виден reasoning_tokens из usage" "reasoning_tokens" "$empty_err_text"
MOCK_EMPTY_WITH_USAGE="false"

# --- тесты пустого api_key и подсказок при HTTP 401/404 ---
assert_rc "Пустой api_key возвращает ошибку" 1 call_llm_provider "deepseek" "   " "" "" "sys" "usr" "" "high"

MOCK_HTTP_CODE="401"
err_401_file="${TMP_DIR}/err_401.txt"
if call_llm_provider "deepseek" "bad-key" "" "" "sys" "usr" "" "high" >/dev/null 2>"$err_401_file"; then
  fail "HTTP 401 должен возвращать ошибку"
else
  pass "HTTP 401 возвращает ошибку"
fi
assert_contains "HTTP 401: подсказка про api_key" "Ошибка авторизации" "$(cat "$err_401_file")"

MOCK_HTTP_CODE="404"
err_404_file="${TMP_DIR}/err_404.txt"
if call_llm_provider "openai_compatible" "fake-key" "bad-model" "https://api.example.com/v1" "sys" "usr" "" "" >/dev/null 2>"$err_404_file"; then
  fail "HTTP 404 должен возвращать ошибку"
else
  pass "HTTP 404 возвращает ошибку"
fi
assert_contains "HTTP 404: подсказка про model и api_base_url" "Endpoint или модель не найдены" "$(cat "$err_404_file")"
MOCK_HTTP_CODE="200"

unset -f curl

# --- тесты post_issue_comment и сквозного GITHUB_OUTPUT (многострочный response) ---
echo "=== 6. Тесты post_issue_comment и outputs в main.sh ==="
AI_DRY_RUN="true"
post_issue_comment "Val-d-emar/demo" "7" "Тест dry-run" >/dev/null
assert_eq "Dry-run: POSTED_COMMENT_ID=0" "0" "$POSTED_COMMENT_ID"
assert_contains "Dry-run: POSTED_COMMENT_URL содержит #dry-run-comment" "#dry-run-comment" "$POSTED_COMMENT_URL"
AI_DRY_RUN="false"

gh() {
  printf '{"id":987654,"html_url":"https://github.com/Val-d-emar/demo/issues/7#issuecomment-987654"}\n'
}
post_issue_comment "Val-d-emar/demo" "7" "Тест real" >/dev/null
assert_eq "Live mock: POSTED_COMMENT_ID извлечён" "987654" "$POSTED_COMMENT_ID"
assert_eq "Live mock: POSTED_COMMENT_URL извлечён" "https://github.com/Val-d-emar/demo/issues/7#issuecomment-987654" "$POSTED_COMMENT_URL"
unset -f gh

# Поднимаем временные исполняемые заглушки gh/curl в PATH для сквозного теста main.sh
mkdir -p "${TMP_DIR}/bin"
cat <<'EOF' >"${TMP_DIR}/bin/gh"
#!/usr/bin/env bash
case "$*" in
  *"--method POST"*)
    printf '{"id":555,"html_url":"https://github.com/Val-d-emar/demo/issues/1#issuecomment-555"}\n'
    ;;
  *"/issues/1/comments"*)
    printf '[]\n'
    ;;
  *"/issues/1"*)
    printf '{"title":"T1","body":"Need ?ai help","author_association":"OWNER","state":"open"}\n'
    ;;
esac
EOF

cat <<'EOF' >"${TMP_DIR}/bin/curl"
#!/usr/bin/env bash
out_file=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out_file="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '{"choices":[{"finish_reason":"stop","message":{"content":"Строка 1\\nСтрока 2"}}]}' > "$out_file"
printf '200'
EOF
chmod +x "${TMP_DIR}/bin/gh" "${TMP_DIR}/bin/curl"

bot_event="${TMP_DIR}/bot_event.json"
bot_out="${TMP_DIR}/bot_out.txt"
printf '{"issue":{"number":1},"comment":{"user":{"type":"Bot","login":"github-actions[bot]"},"body":"hi","author_association":"NONE"}}' >"$bot_event"

GITHUB_EVENT_NAME="issue_comment" \
  GITHUB_REPOSITORY="Val-d-emar/demo" \
  GITHUB_EVENT_PATH="$bot_event" \
  GITHUB_OUTPUT="$bot_out" \
  AI_PROVIDER="deepseek" \
  AI_MODEL="" \
  AI_ALLOWED_ASSOCIATIONS="OWNER,MEMBER,COLLABORATOR" \
  AI_BLOCKING="false" \
  bash "${ROOT_DIR}/scripts/main.sh" >/dev/null

assert_contains "Bot skip: status=skipped" "status=skipped" "$(cat "$bot_out")"
assert_contains "Bot skip: executed=false" "executed=false" "$(cat "$bot_out")"

e2e_event="${TMP_DIR}/e2e_event.json"
e2e_out="${TMP_DIR}/e2e_out.txt"
printf '{"action":"opened","issue":{"number":1}}' >"$e2e_event"

PATH="${TMP_DIR}/bin:${PATH}" \
  GH_TOKEN="fake-gh-token" \
  GITHUB_EVENT_NAME="issues" \
  GITHUB_REPOSITORY="Val-d-emar/demo" \
  GITHUB_EVENT_PATH="$e2e_event" \
  GITHUB_OUTPUT="$e2e_out" \
  AI_PROVIDER="deepseek" \
  AI_API_KEY="fake-key" \
  AI_MODEL="" \
  AI_API_BASE_URL="" \
  AI_ARCH_REF="" \
  AI_TRIGGER_TAG="?ai" \
  AI_ALLOWED_ASSOCIATIONS="OWNER,MEMBER,COLLABORATOR" \
  AI_REASONING_EFFORT="high" \
  AI_MAX_TOKENS="" \
  AI_MAX_ARCH_CHARS="24000" \
  AI_MAX_COMMENTS="25" \
  AI_LANGUAGE="Russian" \
  AI_BLOCKING="true" \
  AI_DRY_RUN="false" \
  bash "${ROOT_DIR}/scripts/main.sh" >/dev/null

e2e_content="$(cat "$e2e_out")"
assert_contains "E2E outputs: executed=true" "executed=true" "$e2e_content"
assert_contains "E2E outputs: status=success" "status=success" "$e2e_content"
assert_contains "E2E outputs: provider=deepseek" "provider=deepseek" "$e2e_content"
assert_contains "E2E outputs: comment_id=555" "comment_id=555" "$e2e_content"
assert_contains "E2E outputs: comment_url задан" "comment_url=https://github.com/Val-d-emar/demo/issues/1#issuecomment-555" "$e2e_content"
assert_contains "E2E outputs: многострочный heredoc response" "response<<AI_HELPER_EOF_" "$e2e_content"
assert_contains "E2E outputs: отправитель в заголовке" "## AI Issue Helper (deepseek)" "$e2e_content"
assert_contains "E2E outputs: есть текст ответа" "Строка 2" "$e2e_content"
assert_contains "E2E outputs: провайдер вынесен в подвал" "| Провайдер:" "$e2e_content"
assert_not_contains "E2E outputs: без скрытого HTML-маркера" "<!-- ai-issue-helper:" "$e2e_content"

# --- тесты пустых GH_TOKEN, provider и api_key в main.sh ---
gh_err_stdout="${TMP_DIR}/gh_err_stdout.txt"
gh_err_out="${TMP_DIR}/gh_err_out.txt"
if PATH="${TMP_DIR}/bin:${PATH}" \
  GH_TOKEN="" \
  GITHUB_EVENT_NAME="issues" \
  GITHUB_REPOSITORY="Val-d-emar/demo" \
  GITHUB_EVENT_PATH="$e2e_event" \
  GITHUB_OUTPUT="$gh_err_out" \
  AI_PROVIDER="deepseek" \
  AI_MODEL="" \
  AI_ALLOWED_ASSOCIATIONS="OWNER,MEMBER,COLLABORATOR" \
  bash "${ROOT_DIR}/scripts/main.sh" >"$gh_err_stdout" 2>&1; then
  fail "Пустой GH_TOKEN должен завершаться с кодом 1"
else
  pass "Пустой GH_TOKEN возвращает ошибку"
fi
assert_contains "Пустой GH_TOKEN: аннотация ::error::" "::error::" "$(cat "$gh_err_stdout")"
assert_contains "Пустой GH_TOKEN: status=error в output" "status=error" "$(cat "$gh_err_out")"

prov_stdout="${TMP_DIR}/prov_stdout.txt"
prov_out="${TMP_DIR}/prov_out.txt"
PATH="${TMP_DIR}/bin:${PATH}" \
  GH_TOKEN="fake-gh-token" \
  GITHUB_EVENT_NAME="issues" \
  GITHUB_REPOSITORY="Val-d-emar/demo" \
  GITHUB_EVENT_PATH="$e2e_event" \
  GITHUB_OUTPUT="$prov_out" \
  AI_PROVIDER="" \
  AI_API_KEY="fake-key" \
  AI_MODEL="" \
  AI_TRIGGER_TAG="?ai" \
  AI_ALLOWED_ASSOCIATIONS="OWNER,MEMBER,COLLABORATOR" \
  AI_BLOCKING="false" \
  bash "${ROOT_DIR}/scripts/main.sh" >"$prov_stdout" 2>&1

assert_contains "Пустой provider: аннотация ::warning::" "::warning::" "$(cat "$prov_stdout")"
assert_contains "Пустой provider: понятный текст" "provider" "$(cat "$prov_stdout")"
assert_contains "Пустой provider: status=error в output" "status=error" "$(cat "$prov_out")"

key_stdout="${TMP_DIR}/key_stdout.txt"
key_out="${TMP_DIR}/key_out.txt"
PATH="${TMP_DIR}/bin:${PATH}" \
  GH_TOKEN="fake-gh-token" \
  GITHUB_EVENT_NAME="issues" \
  GITHUB_REPOSITORY="Val-d-emar/demo" \
  GITHUB_EVENT_PATH="$e2e_event" \
  GITHUB_OUTPUT="$key_out" \
  AI_PROVIDER="deepseek" \
  AI_API_KEY="" \
  AI_MODEL="" \
  AI_TRIGGER_TAG="?ai" \
  AI_ALLOWED_ASSOCIATIONS="OWNER,MEMBER,COLLABORATOR" \
  AI_BLOCKING="false" \
  bash "${ROOT_DIR}/scripts/main.sh" >"$key_stdout" 2>&1

assert_contains "Пустой api_key: аннотация ::warning::" "::warning::" "$(cat "$key_stdout")"
assert_contains "Пустой api_key: подсказка про secrets.*" "secrets." "$(cat "$key_stdout")"
assert_contains "Пустой api_key: status=error в output" "status=error" "$(cat "$key_out")"
assert_contains "Пустой api_key: executed=false" "executed=false" "$(cat "$key_out")"

echo "=== ИТОГ: PASS=${PASS_COUNT}, FAIL=${FAIL_COUNT} ==="
if ((FAIL_COUNT > 0)); then
  exit 1
fi
