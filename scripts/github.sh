#!/usr/bin/env bash
set -euo pipefail

# Константы маркеров используются в scripts/main.sh после source
# shellcheck disable=SC2034
readonly AI_MARKER_PREFIX="<!-- ai-issue-helper:"
# shellcheck disable=SC2034
readonly AI_MARKER_INITIAL="<!-- ai-issue-helper:kind=initial -->"
# shellcheck disable=SC2034
readonly AI_MARKER_DISCUSSION="<!-- ai-issue-helper:kind=discussion -->"
# --- аркер запрошенных файлов и глобальные результаты для main.sh ---
# shellcheck disable=SC2034
readonly AI_REQ_FILES_MARKER_PREFIX="<!-- ai-issue-helper:requested_files="
# --- маркер сессионно одобренных файлов ---
# shellcheck disable=SC2034
readonly AI_APPROVED_FILES_MARKER_PREFIX="<!-- ai-issue-helper:approved_files="
# shellcheck disable=SC2034
RESOLVED_BRANCH=""
# shellcheck disable=SC2034
RESOLVED_BRANCH_SOURCE=""
# shellcheck disable=SC2034
REPO_DEFAULT_BRANCH=""
# shellcheck disable=SC2034
RAG_CONTENT=""
# shellcheck disable=SC2034
RAG_SOURCE_NOTE=""
# shellcheck disable=SC2034
FETCHED_FILES_LIST=""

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
  grep -qiE "${left_bound}${escaped_tag}${right_bound}" <<<"$body"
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
  printf '%s' "$body" >"$tmp_file"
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
  local branch="${3:-}"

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

  # Вариант 3: Относительный путь в текущем репозитории (с учётом branch и фоллбэком на default)
  local clean_path="${ref#./}"
  clean_path="${clean_path#/}"
  if [[ -n "$branch" ]]; then
    local enc_branch
    enc_branch="$(jq -rn --arg v "$branch" '$v|@uri')"
    if gh api -H "Accept: application/vnd.github.raw+json" \
      "repos/${current_repo}/contents/${clean_path}?ref=${enc_branch}" 2>/dev/null; then
      return 0
    fi
  fi
  gh api -H "Accept: application/vnd.github.raw+json" \
    "repos/${current_repo}/contents/${clean_path}"
}

# --- определение ветки (?branch= -> Development linkedBranches/PR -> defaultBranchRef) ---
extract_branch_tag() {
  local body="$1"
  body="${body//$'\r'/}"
  local regex='(^|[(["'\''[:space:]])\?branch=([A-Za-z0-9._/-]+)([].,:;!?)"'\''[:space:]]|$)'
  if [[ "$body" =~ $regex ]]; then
    local cand="${BASH_REMATCH[2]}"
    cand="${cand#/}"
    cand="${cand%/}"
    if [[ -n "$cand" && "$cand" != *".."* ]]; then
      printf '%s' "$cand"
      return 0
    fi
  fi
  return 1
}

resolve_target_branch() {
  local repo="$1"
  local issue_number="$2"
  local issue_body="$3"

  RESOLVED_BRANCH=""
  RESOLVED_BRANCH_SOURCE=""
  REPO_DEFAULT_BRANCH=""

  local owner="${repo%%/*}"
  local name="${repo#*/}"

  local gql_json=""
  # shellcheck disable=SC2016
  if gql_json="$(gh api graphql \
    -F owner="$owner" \
    -F name="$name" \
    -F number="$issue_number" \
    -f query='
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) {
          defaultBranchRef { name }
          issue(number: $number) {
            linkedBranches(first: 5) {
              nodes { ref { name } }
            }
            timelineItems(first: 10, itemTypes: [CONNECTED_EVENT]) {
              nodes {
                ... on ConnectedEvent {
                  subject {
                    ... on PullRequest {
                      headRefName
                      state
                    }
                  }
                }
              }
            }
          }
        }
      }' 2>/dev/null)"; then
    REPO_DEFAULT_BRANCH="$(printf '%s' "$gql_json" | jq -r '.data.repository.defaultBranchRef.name // empty')"
  fi

  if [[ -z "$REPO_DEFAULT_BRANCH" ]]; then
    REPO_DEFAULT_BRANCH="$(gh api "repos/${repo}" --jq '.default_branch // empty' 2>/dev/null || true)"
    REPO_DEFAULT_BRANCH="${REPO_DEFAULT_BRANCH:-main}"
  fi

  local tag_branch=""
  if tag_branch="$(extract_branch_tag "$issue_body")"; then
    RESOLVED_BRANCH="$tag_branch"
    RESOLVED_BRANCH_SOURCE="tag"
    return 0
  fi

  if [[ -n "$gql_json" ]]; then
    local linked_branch pr_branch
    linked_branch="$(printf '%s' "$gql_json" | jq -r '.data.repository.issue.linkedBranches.nodes[0].ref.name // empty')"
    if [[ -n "$linked_branch" ]]; then
      RESOLVED_BRANCH="$linked_branch"
      RESOLVED_BRANCH_SOURCE="linked_branch"
      return 0
    fi

    pr_branch="$(printf '%s' "$gql_json" | jq -r '
      ([.data.repository.issue.timelineItems.nodes[]?.subject? | select(.headRefName != null and .state == "OPEN") | .headRefName] +
       [.data.repository.issue.timelineItems.nodes[]?.subject? | select(.headRefName != null) | .headRefName]) | .[0] // empty
    ')"
    if [[ -n "$pr_branch" ]]; then
      RESOLVED_BRANCH="$pr_branch"
      RESOLVED_BRANCH_SOURCE="connected_pr"
      return 0
    fi
  fi

  # shellcheck disable=SC2034
  RESOLVED_BRANCH="$REPO_DEFAULT_BRANCH"
  # shellcheck disable=SC2034
  RESOLVED_BRANCH_SOURCE="default_branch"
}

# --- загрузка ./<rag_dir>/<branch>/ из ветки ai-rag-db или внешнего rag_repo ---
_gh_rag_api() {
  local tok="$1"
  shift
  if [[ -n "$tok" ]]; then
    GH_TOKEN="$tok" gh api "$@"
  else
    gh api "$@"
  fi
}

_try_load_rag_for_branch() {
  local src_repo="$1"
  local rag_branch="$2"
  local rag_dir="$3"
  local branch="$4"
  local tok="$5"

  local enc_rag_ref
  enc_rag_ref="$(jq -rn --arg v "$rag_branch" '$v|@uri')"

  local base_path="${rag_dir}/${branch}"
  local meta_json="" artifact="repomix-output.xml" level="" tokens="" truncated="false"
  if meta_json="$(_gh_rag_api "$tok" -H "Accept: application/vnd.github.raw+json" \
    "repos/${src_repo}/contents/${base_path}/meta.json?ref=${enc_rag_ref}" 2>/dev/null)"; then
    artifact="$(printf '%s' "$meta_json" | jq -r '.artifact // "repomix-output.xml"' 2>/dev/null || printf 'repomix-output.xml')"
    level="$(printf '%s' "$meta_json" | jq -r '.compression_level // empty' 2>/dev/null || true)"
    tokens="$(printf '%s' "$meta_json" | jq -r '.tokens // empty' 2>/dev/null || true)"
    truncated="$(printf '%s' "$meta_json" | jq -r '.truncated // false' 2>/dev/null || printf 'false')"
  fi

  local content=""
  if ! content="$(_gh_rag_api "$tok" -H "Accept: application/vnd.github.raw+json" \
    "repos/${src_repo}/contents/${base_path}/${artifact}?ref=${enc_rag_ref}" 2>/dev/null)"; then
    return 1
  fi

  RAG_CONTENT="$content"
  RAG_SOURCE_NOTE="ветка \`${branch}\` из \`${src_repo}@${rag_branch}\`${level:+ (уровень: \`${level}\`)}${tokens:+, ~${tokens} ток.}"
  if [[ "$truncated" == "true" ]]; then
    RAG_SOURCE_NOTE+=", tree-only"
  fi
  return 0
}

load_rag_context() {
  local current_repo="$1"
  local branch="$2"
  local default_branch="$3"
  local rag_branch="$4"
  local rag_dir="${5:-rag}"
  local rag_repo="${6:-}"
  local rag_token="${7:-}"

  # shellcheck disable=SC2034
  RAG_CONTENT=""
  RAG_SOURCE_NOTE=""

  rag_branch="${rag_branch//[[:space:]]/}"
  if [[ -z "$rag_branch" ]]; then
    return 0
  fi

  rag_dir="${rag_dir#./}"
  rag_dir="${rag_dir#/}"
  rag_dir="${rag_dir%/}"
  rag_dir="${rag_dir:-rag}"

  local src_repo="${rag_repo//[[:space:]]/}"
  src_repo="${src_repo:-$current_repo}"
  local clean_tok="${rag_token//[[:space:]]/}"

  if [[ "$src_repo" != "$current_repo" && -z "$clean_tok" ]]; then
    RAG_SOURCE_NOTE="RAG из внешнего \`${src_repo}\` пропущен: не задан \`rag_token\` (PAT)."
    return 1
  fi

  if _try_load_rag_for_branch "$src_repo" "$rag_branch" "$rag_dir" "$branch" "$clean_tok"; then
    return 0
  fi

  if [[ -n "$default_branch" && "$default_branch" != "$branch" ]]; then
    if _try_load_rag_for_branch "$src_repo" "$rag_branch" "$rag_dir" "$default_branch" "$clean_tok"; then
      RAG_SOURCE_NOTE="fallback на \`${default_branch}\` (для \`${branch}\` база в \`${src_repo}@${rag_branch}\` не найдена)"
      return 0
    fi
  fi

  RAG_SOURCE_NOTE="RAG-контекст для \`${branch}\` не найден в \`${src_repo}@${rag_branch}\`."
  return 1
}

# --- дерево файлов ветки (git/trees) и обработка ?allow / ?disallow ---
fetch_branch_tree_json() {
  local repo="$1"
  local branch="$2"
  local enc_branch
  enc_branch="$(jq -rn --arg v "$branch" '$v|@uri')"
  gh api "repos/${repo}/git/trees/${enc_branch}?recursive=1" 2>/dev/null || printf '{"tree":[]}'
}

format_branch_tree() {
  local tree_json="$1"
  local max_lines="${2:-250}"
  printf '%s' "$tree_json" | jq -r --argjson limit "$max_lines" '
    [.tree[]? | select(.type == "blob")
      | select((.path | test("(^|/)(\\.git|node_modules|__pycache__|\\.venv|venv|dist|build|migrations|graphify-out)/|(\\.lock|\\.png|\\.jpg|\\.jpeg|\\.gif|\\.webp|\\.ico|\\.pdf|\\.zip|\\.sqlite3|\\.db)$")) | not)]
    | .[:$limit]
    | map("\(.path) (\(.size // 0) B)")
    | join("\n")
  '
}

list_valid_tree_paths() {
  local tree_json="$1"
  printf '%s' "$tree_json" | jq -r '.tree[]? | select(.type == "blob") | .path'
}

strip_markdown_quotes() {
  local text="$1"
  text="${text//$'\r'/}"
  grep -Ev '^[[:space:]]*>' <<<"$text" || true
}

detect_files_decision() {
  local comment_body="$1"
  local allow_tag="${2:-?allow}"
  local disallow_tag="${3:-?disallow}"

  local unquoted
  unquoted="$(strip_markdown_quotes "$comment_body")"
  if [[ -z "$unquoted" ]]; then
    printf 'none'
    return 0
  fi

  if has_trigger_tag "$unquoted" "$disallow_tag"; then
    printf 'disallow'
  elif has_trigger_tag "$unquoted" "$allow_tag"; then
    printf 'allow'
  else
    printf 'none'
  fi
}

extract_valid_paths_from_tree() {
  local text="$1"
  local valid_paths="$2"

  if [[ -z "$text" || -z "$valid_paths" ]]; then
    return 0
  fi

  local valid_file candidates
  valid_file="$(mktemp)"
  trap 'rm -f "${valid_file:-}"' RETURN
  printf '%s\n' "$valid_paths" >"$valid_file"

  candidates="$(grep -Eo '[A-Za-z0-9._/-]+' <<<"$text" | sed 's|^\./||' | awk 'length($0) >= 3' || true)"
  if [[ -z "$candidates" ]]; then
    return 0
  fi

  grep -Fxf "$valid_file" <<<"$candidates" | awk '!seen[$0]++' || true
}

extract_requested_files_from_comments() {
  local comments_json="$1"
  local valid_paths="$2"

  local last_ai_body
  last_ai_body="$(printf '%s' "$comments_json" | jq -r --arg p "$AI_MARKER_PREFIX" '
    [.[] | select((.body // "") | contains($p))] | last | .body // empty
  ')"
  if [[ -z "$last_ai_body" ]]; then
    return 0
  fi

  # 1) Сначала ищем скрытый маркер requested_files=...
  local marker_line
  marker_line="$(grep -F "$AI_REQ_FILES_MARKER_PREFIX" <<<"$last_ai_body" | tail -n 1 || true)"
  if [[ -n "$marker_line" ]]; then
    local raw_csv="${marker_line#*"${AI_REQ_FILES_MARKER_PREFIX}"}"
    raw_csv="${raw_csv%%-->*}"
    local nl_list
    nl_list="$(printf '%s' "$raw_csv" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    extract_valid_paths_from_tree "$nl_list" "$valid_paths"
    return 0
  fi

  # 2) Фоллбэк: парсим секцию запроса файлов в последнем комментарии бота
  extract_valid_paths_from_tree "$last_ai_body" "$valid_paths"
}

# --- сбор всех ранее одобренных файлов из истории комментариев бота ---
extract_cumulative_approved_files() {
  local comments_json="$1"
  local valid_paths="$2"

  if [[ -z "$comments_json" || -z "$valid_paths" ]]; then
    return 0
  fi

  local all_markers
  all_markers="$(printf '%s' "$comments_json" | jq -r --arg p "$AI_APPROVED_FILES_MARKER_PREFIX" '
    [.[] | select((.body // "") | contains($p)) | .body] | join("\n")
  ' 2>/dev/null || true)"

  if [[ -z "$all_markers" ]]; then
    return 0
  fi

  local marker_lines
  marker_lines="$(grep -F "$AI_APPROVED_FILES_MARKER_PREFIX" <<<"$all_markers" || true)"
  if [[ -z "$marker_lines" ]]; then
    return 0
  fi

  local raw_combined="" line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    local part="${line#*"${AI_APPROVED_FILES_MARKER_PREFIX}"}"
    part="${part%%-->*}"
    raw_combined+="${raw_combined:+,}${part}"
  done <<<"$marker_lines"

  local nl_list
  nl_list="$(printf '%s' "$raw_combined" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  extract_valid_paths_from_tree "$nl_list" "$valid_paths"
}

fetch_approved_files_content() {
  local repo="$1"
  local branch="$2"
  local paths_nl="$3"
  local max_chars="$4"

  FETCHED_FILES_LIST=""
  if [[ -z "$paths_nl" || "$max_chars" -le 0 ]]; then
    return 0
  fi

  local enc_branch used=0 result="" path=""
  enc_branch="$(jq -rn --arg v "$branch" '$v|@uri')"

  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    local file_raw=""
    if ! file_raw="$(gh api -H "Accept: application/vnd.github.raw+json" \
      "repos/${repo}/contents/${path}?ref=${enc_branch}" 2>/dev/null)"; then
      continue
    fi

    local block
    # shellcheck disable=SC2016
    printf -v block '### Файл: `%s` (ветка: `%s`)\n```\n%s\n```' "$path" "$branch" "$file_raw"
    local block_len="${#block}"

    if ((used + block_len > max_chars)); then
      local avail=$((max_chars - used - 200))
      if ((avail > 400)); then
        # shellcheck disable=SC2016
        printf -v block '### Файл: `%s` (ветка: `%s`, усечён под лимит окна)\n```\n%s\n```' \
          "$path" "$branch" "${file_raw:0:avail}"
        result+="${result:+$'\n\n'}${block}"
        FETCHED_FILES_LIST+="${FETCHED_FILES_LIST:+, }\`${path}\`"
      fi
      break
    fi

    result+="${result:+$'\n\n'}${block}"
    used=$((used + block_len + 2))
    FETCHED_FILES_LIST+="${FETCHED_FILES_LIST:+, }\`${path}\`"
  done <<<"$paths_nl"

  printf '%s' "$result"
}
