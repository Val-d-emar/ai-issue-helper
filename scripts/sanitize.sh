#!/usr/bin/env bash
set -euo pipefail

# Сканирует и маскирует потенциальные секреты перед отправкой во внешний LLM API.
# Использование:
#   masked="$(sanitize_text "$raw_text")"
# Глобальная переменная AI_SECRET_HITS накапливает число срабатываний.
AI_SECRET_HITS="${AI_SECRET_HITS:-0}"

sanitize_text() {
  local input="$1"
  local hits=0

  # Подсчёт срабатываний по типовым паттернам (токены GitHub, API-ключи, AWS, PEM)
  local patterns=(
    'gh[pousr]_[A-Za-z0-9_]{20,}'
    'github_pat_[A-Za-z0-9_]{20,}'
    'sk-[A-Za-z0-9_-]{16,}'
    '(AKIA|ASIA)[0-9A-Z]{16}'
    '-----BEGIN [A-Z ]*PRIVATE KEY-----'
    'Bearer[[:space:]]+[A-Za-z0-9._-]{20,}'
    '(api[_-]?key|secret|password|passwd|token)[[:space:]]*[:=][[:space:]]*["'\'']?[A-Za-z0-9_/+=-]{16,}'
  )

  local pat count
  for pat in "${patterns[@]}"; do
    count="$(printf '%s' "$input" | grep -Eic -e "$pat" || true)"
    hits=$((hits + count))
  done

  AI_SECRET_HITS=$((AI_SECRET_HITS + hits))

  printf '%s' "$input" | sed -E \
    -e 's/gh[pousr]_[A-Za-z0-9_]{20,}/[REDACTED_GH_TOKEN]/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/[REDACTED_GH_PAT]/g' \
    -e 's/sk-[A-Za-z0-9_-]{16,}/[REDACTED_API_KEY]/g' \
    -e 's/(AKIA|ASIA)[0-9A-Z]{16}/[REDACTED_AWS_KEY]/g' \
    -e 's/-----BEGIN [A-Z ]*PRIVATE KEY-----[^-]*-----END [A-Z ]*PRIVATE KEY-----/[REDACTED_PRIVATE_KEY]/g' \
    -e 's/Bearer[[:space:]]+[A-Za-z0-9._-]{20,}/Bearer [REDACTED_TOKEN]/g' \
    -e 's/((api[_-]?key|secret|password|passwd|token)[[:space:]]*[:=][[:space:]]*["'\'']?)[A-Za-z0-9_\/+=-]{16,}/\1[REDACTED_SECRET]/Ig'
}

truncate_text() {
  local text="$1"
  local max_chars="$2"
  local len="${#text}"
  if (( len > max_chars )); then
    printf '%s\n\n[... текст усечён до %d из %d символов для контроля расхода токенов ...]' \
      "${text:0:max_chars}" "$max_chars" "$len"
  else
    printf '%s' "$text"
  fi
}

