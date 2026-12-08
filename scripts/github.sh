#!/usr/bin/env bash
set -euo pipefail

# Константы маркеров используются в scripts/main.sh после source
# shellcheck disable=SC2034
readonly AI_MARKER_PREFIX="<!-- ai-issue-helper:"
# shellcheck disable=SC2034
readonly AI_MARKER_INITIAL="<!-- ai-issue-helper:kind=initial -->"
# shellcheck disable=SC2034
readonly AI_MARKER_DISCUSSION="<!-- ai-issue-helper:kind=discussion -->"

has_trigger_tag() {
  local body="$1"
  local tag="${2:-?ai}"

  # Обрезаем пробелы по краям; пустой тег никогда не должен срабатывать (защита от сжигания токенов)
  tag="${tag#"${tag%%[![:space:]]*}"}"
  tag="${tag%"${tag##*[![:space:]]}"}"
  if [[ -z "$tag" ]]; then
    echo "WARN: trigger_tag is empty; refusing to match." >&2
    return 1
  fi

  local escaped_tag left_bound right_bound
  # Экранируем все метасимволы POSIX ERE (включая ']' и '[')
  escaped_tag="$(printf '%s' "$tag" | sed 's/[][\.^$*+?{}()|]/\\&/g')"
  left_bound='(^|[(["'\''[:space:]])'
  right_bound='([].,:;!?)"'\''[:space:]]|$)'

  # чистый bash + here-string (<<<) без пайпа и гонки SIGPIPE ---
  body="${body//$'\r'/}"
  grep -qiE "${left_bound}${escaped_tag}${right_bound}" <<< "$body"
}

is_allowed_association() {
  local assoc="$1"
  local allowed_csv="$2"
  local item
  IFS=',' read -ra items <<<"$allowed_csv"
  for item in "${items[@]}"; do
    item="$(printf '%s' "$item" | xargs)"
    if [[ "$assoc" == "$item" ]]; then
      return 0
    fi
  done
  return 1
}

fetch_issue_json() {
  local repo="$1"
  local issue_number="$2"
  gh api "repos/${repo}/issues/${issue_number}"
}

fetch_issue_comments_json() {
  local repo="$1"
  local issue_number="$2"
  gh api --paginate --slurp "repos/${repo}/issues/${issue_number}/comments?per_page=100" | jq 'add // []'
}

# Глобальные поля последнего опубликованного комментария (читаются в main.sh без subshell)
# shellcheck disable=SC2034
POSTED_COMMENT_ID=""
# shellcheck disable=SC2034
POSTED_COMMENT_URL=""

# --- сохраняем ID и html_url созданного комментария ---
post_issue_comment() {
  local repo="$1"
  local issue_number="$2"
  local body="$3"

  POSTED_COMMENT_ID=""
  POSTED_COMMENT_URL=""

  # В режиме dry-run не отправляем POST в GitHub, а печатаем готовый комментарий в терминал
  local dry_run="${AI_DRY_RUN:-false}"
  if [[ "${dry_run,,}" == "true" ]]; then
    POSTED_COMMENT_ID="0"
    POSTED_COMMENT_URL="https://github.com/${repo}/issues/${issue_number}#dry-run-comment"
    printf '\n========== [DRY-RUN] Comment to %s#%s ==========\n%s\n==================================================\n' \
      "$repo" "$issue_number" "$body"
    return 0
  fi

  local tmp_file resp_json
  tmp_file="$(mktemp)"
  printf '%s' "$body" > "$tmp_file"
  if ! resp_json="$(gh api "repos/${repo}/issues/${issue_number}/comments" \
    --method POST \
    -F "body=@${tmp_file}")"; then
    rm -f "$tmp_file"
    return 1
  fi
  rm -f "$tmp_file"
  # shellcheck disable=SC2034
  POSTED_COMMENT_ID="$(printf '%s' "$resp_json" | jq -r '.id // empty')"
  # shellcheck disable=SC2034
  POSTED_COMMENT_URL="$(printf '%s' "$resp_json" | jq -r '.html_url // empty')"
}

# Загрузка документа архитектуры:
# Поддерживает:
#   1) https://github.com/OWNER/REPO/discussions/NUMBER  (GraphQL)
#   2) https://github.com/OWNER/REPO/blob/REF/PATH       (REST raw)
#   3) относительный путь в текущем репозитории        (REST raw)
load_architecture_context() {
  local ref="$1"
  local current_repo="$2"

  if [[ -z "$ref" ]]; then
    printf ''
    return 0
  fi

  # Вариант 1: GitHub Discussions URL
  if [[ "$ref" =~ ^https?://github\.com/([^/]+)/([^/]+)/discussions/([0-9]+)([/?#].*)?$ ]]; then
    local d_owner="${BASH_REMATCH[1]}"
    local d_repo="${BASH_REMATCH[2]}"
    local d_num="${BASH_REMATCH[3]}"
    local gql_json
    # shellcheck disable=SC2016
    gql_json="$(gh api graphql \
      -F owner="$d_owner" \
      -F name="$d_repo" \
      -F number="$d_num" \
      -f query='
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) {
            discussion(number: $number) {
              title
              url
              body
              comments(first: 20) {
                nodes {
                  author { login }
                  body
                }
              }
            }
          }
        }')"

    local title
    title="$(printf '%s' "$gql_json" | jq -r '.data.repository.discussion.title // empty')"
    if [[ -z "$title" ]]; then
      echo "WARN: Discussion ${ref} not found or inaccessible" >&2
      return 1
    fi

    printf '%s' "$gql_json" | jq -r '
      .data.repository.discussion as $d |
      "# Architecture Discussion: \($d.title)\nSource: \($d.url)\n\n\($d.body // "")\n\n" +
      (if ($d.comments.nodes | length) > 0 then
        "## Discussion Comments\n" +
        ([$d.comments.nodes[] | "- @\(.author.login // "unknown"): \(.body)"] | join("\n\n"))
      else "" end)
    '
    return 0
  fi

  # Вариант 2: GitHub blob URL
  if [[ "$ref" =~ ^https?://github\.com/([^/]+)/([^/]+)/blob/([^/]+)/([^#?]+) ]]; then
    local b_owner="${BASH_REMATCH[1]}"
    local b_repo="${BASH_REMATCH[2]}"
    local b_ref="${BASH_REMATCH[3]}"
    local b_path="${BASH_REMATCH[4]}"
    gh api -H "Accept: application/vnd.github.raw+json" \
      "repos/${b_owner}/${b_repo}/contents/${b_path}?ref=${b_ref}"
    return $?
  fi

  # Вариант 3: Относительный путь в текущем репозитории
  local clean_path="${ref#./}"
  clean_path="${clean_path#/}"
  gh api -H "Accept: application/vnd.github.raw+json" \
    "repos/${current_repo}/contents/${clean_path}"
}
