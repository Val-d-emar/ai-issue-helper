#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ROOT_DIR}/.env"

# Запоминаем возможные переопределения из командной строки, чтобы .env их не перетёр
CLI_ISSUE_URL="${ISSUE_URL:-}"
CLI_LOCAL_MODE="${LOCAL_MODE:-}"
CLI_AI_DRY_RUN="${AI_DRY_RUN:-}"
CLI_AI_PROVIDER="${AI_PROVIDER:-}"
CLI_AI_MODEL="${AI_MODEL:-}"
CLI_AI_ARCH_REF="${AI_ARCH_REF:-}"

if [[ -f "$ENV_FILE" ]]; then
  if command -v git >/dev/null 2>&1 && git -C "$ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if ! git -C "$ROOT_DIR" check-ignore -q "$ENV_FILE"; then
      echo "ERROR: '${ENV_FILE}' НЕ игнорируется в .gitignore! Репо публичный — добавь '.env' в .gitignore." >&2
      exit 1
    fi
  fi
  set -a
  # shellcheck disable=SC1091
  source "$ENV_FILE"
  set +a
fi

if [[ -n "$CLI_ISSUE_URL" ]]; then ISSUE_URL="$CLI_ISSUE_URL"; fi
if [[ -n "$CLI_LOCAL_MODE" ]]; then LOCAL_MODE="$CLI_LOCAL_MODE"; fi
if [[ -n "$CLI_AI_DRY_RUN" ]]; then AI_DRY_RUN="$CLI_AI_DRY_RUN"; fi
if [[ -n "$CLI_AI_PROVIDER" ]]; then AI_PROVIDER="$CLI_AI_PROVIDER"; fi
if [[ -n "$CLI_AI_MODEL" ]]; then AI_MODEL="$CLI_AI_MODEL"; fi
if [[ -n "$CLI_AI_ARCH_REF" ]]; then AI_ARCH_REF="$CLI_AI_ARCH_REF"; fi

: "${ISSUE_URL:?Укажи ISSUE_URL (например, https://github.com/Val-d-emar/repo/issues/1) в .env}"
LOCAL_MODE="${LOCAL_MODE:-initial}"

if [[ ! "$ISSUE_URL" =~ ^https?://github\.com/([^/]+)/([^/]+)/issues/([0-9]+)([/?#].*)?$ ]]; then
  echo "ERROR: Неверный формат ISSUE_URL: '${ISSUE_URL}'. Ожидается https://github.com/OWNER/REPO/issues/NUMBER" >&2
  exit 1
fi

export GITHUB_REPOSITORY="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
ISSUE_NUMBER="${BASH_REMATCH[3]}"

EVENT_FILE="$(mktemp)"
OUTPUT_FILE="$(mktemp)"
trap 'rm -f "$EVENT_FILE" "$OUTPUT_FILE"' EXIT

if [[ "$LOCAL_MODE" == "initial" ]]; then
  export GITHUB_EVENT_NAME="issues"
  jq -n --argjson num "$ISSUE_NUMBER" '{action: "opened", issue: {number: $num}}' > "$EVENT_FILE"
elif [[ "$LOCAL_MODE" == "discussion" ]]; then
  export GITHUB_EVENT_NAME="issue_comment"
  jq -n --argjson num "$ISSUE_NUMBER" '{
    action: "created",
    issue: {number: $num},
    comment: {
      user: {type: "User", login: "Val-d-emar"},
      author_association: "OWNER",
      body: "local test comment"
    }
  }' > "$EVENT_FILE"
else
  echo "ERROR: LOCAL_MODE должен быть 'initial' или 'discussion' (получено: '${LOCAL_MODE}')" >&2
  exit 1
fi

export GITHUB_EVENT_PATH="$EVENT_FILE"
export GITHUB_OUTPUT="$OUTPUT_FILE"
# Берём токен GitHub из активной сессии gh (Val-d-emar), хранить PAT в .env не нужно
export GH_TOKEN="${GH_TOKEN:-$(gh auth token)}"

export AI_PROVIDER="${AI_PROVIDER:-deepseek}"
export AI_API_KEY="${AI_API_KEY:-${DEEPSEEK_API_KEY:-}}"
export AI_MODEL="${AI_MODEL:-}"
export AI_API_BASE_URL="${AI_API_BASE_URL:-}"
export AI_ARCH_REF="${AI_ARCH_REF:-}"
export AI_TRIGGER_TAG="${AI_TRIGGER_TAG:-?ai}"
export AI_ALLOWED_ASSOCIATIONS="${AI_ALLOWED_ASSOCIATIONS:-OWNER,MEMBER,COLLABORATOR}"
export AI_REASONING_EFFORT="${AI_REASONING_EFFORT:-high}"
export AI_MAX_TOKENS="${AI_MAX_TOKENS:-4096}"
export AI_MAX_ARCH_CHARS="${AI_MAX_ARCH_CHARS:-24000}"
export AI_MAX_COMMENTS="${AI_MAX_COMMENTS:-25}"
export AI_LANGUAGE="${AI_LANGUAGE:-Russian}"
# Локально по умолчанию true, чтобы ошибка API сразу была видна кодом возврата
export AI_BLOCKING="${AI_BLOCKING:-true}"
export AI_DRY_RUN="${AI_DRY_RUN:-true}"

echo "[local_run] repo=${GITHUB_REPOSITORY} issue=#${ISSUE_NUMBER} mode=${LOCAL_MODE} provider=${AI_PROVIDER} dry_run=${AI_DRY_RUN}"
bash "${ROOT_DIR}/scripts/main.sh"

if [[ -s "$OUTPUT_FILE" ]]; then
  echo "--- GITHUB_OUTPUT ---"
  cat "$OUTPUT_FILE"
fi
