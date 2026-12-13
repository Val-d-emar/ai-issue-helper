#!/usr/bin/env bash
set -euo pipefail

normalize_provider() {
  local raw
  raw="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | xargs)"
  case "$raw" in
  deepseek | deepseak)
    echo "deepseek"
    ;;
  openai | chatgpt | gpt)
    echo "openai"
    ;;
  claude | anthropic | cloud)
    echo "claude"
    ;;
  openai_compatible | openapi | openrouter | custom)
    echo "openai_compatible"
    ;;
  *)
    echo "ERROR: Unsupported provider '$1'. Expected: deepseek | openai | claude | openai_compatible" >&2
    return 1
    ;;
  esac
}

# --- единый форматтер HTTP-ошибок с человеческими подсказками ---
format_http_error() {
  local label="$1"
  local http_code="$2"
  local resp_file="$3"

  local hint=""
  case "$http_code" in
  401 | 403)
    hint="Ошибка авторизации (проверьте значение api_key и права ключа). "
    ;;
  404)
    hint="Endpoint или модель не найдены (проверьте model и api_base_url). "
    ;;
  413)
    hint="Запрос слишком большой для лимита/TPM модели (уменьшите max_context_tokens / max_arch_chars / max_comments). "
    ;;
  429)
    hint="Превышен лимит запросов/токенов (rate limit или квота аккаунта). "
    ;;
  esac

  local snippet
  snippet="$(head -c 500 "$resp_file" | tr '\r\n' ' ' | sed -E 's/[[:space:]]+/ /g')"
  echo "${hint}${label} HTTP ${http_code}: ${snippet}" >&2
}

# Возвращает текст ответа в stdout; ошибки пишет в stderr и возвращает != 0.
call_llm_provider() {
  local provider="$1"
  local api_key="$2"
  local model="$3"
  local base_url="$4"
  local system_prompt="$5"
  local user_prompt="$6"
  local max_tokens="$7"
  local reasoning_effort="$8"

  # --- явная проверка непустого api_key при прямом вызове функции ---
  if [[ -z "${api_key//[[:space:]]/}" ]]; then
    echo "ERROR: api_key is empty for provider '${provider}'" >&2
    return 1
  fi

  # --- пишем промпты в файлы для jq --rawfile (обход лимита Linux ARG_MAX = 128 КБ на 800k токенов) ---
  local req_file resp_file sys_file usr_file http_code
  req_file="$(mktemp)"
  resp_file="$(mktemp)"
  sys_file="$(mktemp)"
  usr_file="$(mktemp)"
  trap 'rm -f "${req_file:-}" "${resp_file:-}" "${sys_file:-}" "${usr_file:-}"' RETURN
  printf '%s' "$system_prompt" >"$sys_file"
  printf '%s' "$user_prompt" >"$usr_file"

  # --- валидация max_tokens (пустое значение = авторежим провайдера) ---
  max_tokens="${max_tokens#"${max_tokens%%[![:space:]]*}"}"
  max_tokens="${max_tokens%"${max_tokens##*[![:space:]]}"}"
  if [[ -n "$max_tokens" && ! "$max_tokens" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: max_tokens must be a positive integer or empty (got '${max_tokens}')" >&2
    return 1
  fi

  case "$provider" in
  deepseek)
    local url="${base_url:-https://api.deepseek.com}"
    url="${url%/}/chat/completions"
    local eff_model="${model:-deepseek-v4-pro}"

    # ---  max_tokens добавляется только если задан явно ---
    jq -n \
      --arg model "$eff_model" \
      --rawfile sys "$sys_file" \
      --rawfile usr "$usr_file" \
      --arg max_tokens "$max_tokens" \
      --arg effort "$reasoning_effort" \
      '{
          model: $model,
          messages: [
            {role: "system", content: $sys},
            {role: "user", content: $usr}
          ],
          thinking: {type: "enabled"},
          stream: false
        }
        + (if ($max_tokens | length) > 0 then {max_tokens: ($max_tokens | tonumber)} else {} end)
        + (if ($effort | length) > 0 then {reasoning_effort: $effort} else {} end)' >"$req_file"

    http_code="$(curl -sS --max-time 180 \
      -o "$resp_file" -w '%{http_code}' \
      -X POST "$url" \
      -H "Authorization: Bearer ${api_key}" \
      -H "Content-Type: application/json" \
      -d @"$req_file")"

    if [[ ! "$http_code" =~ ^2 ]]; then
      format_http_error "DeepSeek API" "$http_code" "$resp_file"
      # echo "DeepSeek API HTTP ${http_code}: $(head -c 500 "$resp_file")" >&2
      return 1
    fi

    local finish_reason text usage_info
    finish_reason="$(jq -r '.choices[0].finish_reason // empty' "$resp_file" 2>/dev/null || true)"
    text="$(jq -r '.choices[0].message.content // empty' "$resp_file" 2>/dev/null || true)"
    usage_info="$(jq -c '.usage // empty' "$resp_file" 2>/dev/null || true)"
    if [[ -z "$text" ]]; then
      echo "DeepSeek API returned empty content (finish_reason=${finish_reason}${usage_info:+, usage=${usage_info}})" >&2
      return 1
    fi

    if [[ -n "$finish_reason" && "$finish_reason" != "stop" ]]; then
      printf '%s\n\n_Примечание: генерация остановлена с `finish_reason=%s`._' "$text" "$finish_reason"
    else
      printf '%s' "$text"
    fi
    ;;

  openai)
    local url="${base_url:-https://api.openai.com/v1}"
    url="${url%/}/chat/completions"
    local eff_model="${model:-gpt-6.2-sol}"

    # Для GPT-6.2+ не передаём temperature/top_p (отклоняются API); используем max_completion_tokens
    # --- max_completion_tokens добавляется только если задан явно ---
    jq -n \
      --arg model "$eff_model" \
      --rawfile sys "$sys_file" \
      --rawfile usr "$usr_file" \
      --arg max_tokens "$max_tokens" \
      --arg effort "$reasoning_effort" \
      '{
          model: $model,
          messages: [
            {role: "system", content: $sys},
            {role: "user", content: $usr}
          ]
        }
        + (if ($max_tokens | length) > 0 then {max_completion_tokens: ($max_tokens | tonumber)} else {} end)
        + (if ($effort | length) > 0 then {reasoning_effort: $effort} else {} end)' >"$req_file"

    http_code="$(curl -sS --max-time 180 \
      -o "$resp_file" -w '%{http_code}' \
      -X POST "$url" \
      -H "Authorization: Bearer ${api_key}" \
      -H "Content-Type: application/json" \
      -d @"$req_file")"

    if [[ ! "$http_code" =~ ^2 ]]; then
      # echo "OpenAI API HTTP ${http_code}: $(head -c 500 "$resp_file")" >&2
      format_http_error "OpenAI API" "$http_code" "$resp_file"
      return 1
    fi

    local finish_reason text usage_info
    finish_reason="$(jq -r '.choices[0].finish_reason // empty' "$resp_file" 2>/dev/null || true)"
    text="$(jq -r '.choices[0].message.content // empty' "$resp_file" 2>/dev/null || true)"
    usage_info="$(jq -c '.usage // empty' "$resp_file" 2>/dev/null || true)"
    if [[ -z "$text" ]]; then
      echo "OpenAI API returned empty content (finish_reason=${finish_reason}${usage_info:+, usage=${usage_info}})" >&2
      return 1
    fi
    printf '%s' "$text"
    ;;

  claude)
    local url="${base_url:-https://api.anthropic.com}"
    url="${url%/}/v1/messages"
    local eff_model="${model:-claude-sonnet-5-5}"

    # --- у Claude max_tokens обязателен, при пустом входе ставим 8192 ---
    local eff_max_tokens="${max_tokens:-8192}"

    # Версия 2026-10-21 запрещает temperature/top_p/top_k в payload
    jq -n \
      --arg model "$eff_model" \
      --rawfile sys "$sys_file" \
      --rawfile usr "$usr_file" \
      --argjson max_tokens "$eff_max_tokens" \
      '{
          model: $model,
          max_tokens: $max_tokens,
          system: $sys,
          messages: [
            {role: "user", content: $usr}
          ]
        }' >"$req_file"

    http_code="$(curl -sS --max-time 180 \
      -o "$resp_file" -w '%{http_code}' \
      -X POST "$url" \
      -H "x-api-key: ${api_key}" \
      -H "anthropic-version: 2026-10-21" \
      -H "content-type: application/json" \
      -d @"$req_file")"

    if [[ ! "$http_code" =~ ^2 ]]; then
      # echo "Claude API HTTP ${http_code}: $(head -c 500 "$resp_file")" >&2
      format_http_error "Claude API" "$http_code" "$resp_file"
      return 1
    fi

    local stop_reason text usage_info
    stop_reason="$(jq -r '.stop_reason // empty' "$resp_file" 2>/dev/null || true)"
    text="$(jq -r '[.content[]? | select(.type == "text") | .text] | join("\n")' "$resp_file" 2>/dev/null || true)"
    usage_info="$(jq -c '.usage // empty' "$resp_file" 2>/dev/null || true)"
    if [[ -z "$text" ]]; then
      echo "Claude API returned empty content (stop_reason=${stop_reason}${usage_info:+, usage=${usage_info}})" >&2
      return 1
    fi
    printf '%s' "$text"
    ;;

  openai_compatible)
    if [[ -z "$base_url" ]]; then
      echo "ERROR: api_base_url is required for provider=openai_compatible" >&2
      return 1
    fi
    if [[ -z "$model" ]]; then
      echo "ERROR: model is required for provider=openai_compatible" >&2
      return 1
    fi
    local url="${base_url%/}/chat/completions"

    # --- max_tokens добавляется только если задан явно ---
    jq -n \
      --arg model "$model" \
      --rawfile sys "$sys_file" \
      --rawfile usr "$usr_file" \
      --arg max_tokens "$max_tokens" \
      '{
          model: $model,
          messages: [
            {role: "system", content: $sys},
            {role: "user", content: $usr}
          ]
        } + (if ($max_tokens | length) > 0 then {max_tokens: ($max_tokens | tonumber)} else {} end)' >"$req_file"

    http_code="$(curl -sS --max-time 180 \
      -o "$resp_file" -w '%{http_code}' \
      -X POST "$url" \
      -H "Authorization: Bearer ${api_key}" \
      -H "Content-Type: application/json" \
      -d @"$req_file")"

    if [[ ! "$http_code" =~ ^2 ]]; then
      # echo "OpenAI-compatible API HTTP ${http_code}: $(head -c 500 "$resp_file")" >&2
      format_http_error "OpenAI-compatible API" "$http_code" "$resp_file"
      return 1
    fi

    local finish_reason text usage_info
    finish_reason="$(jq -r '.choices[0].finish_reason // empty' "$resp_file" 2>/dev/null || true)"
    text="$(jq -r '.choices[0].message.content // empty' "$resp_file" 2>/dev/null || true)"
    usage_info="$(jq -c '.usage // empty' "$resp_file" 2>/dev/null || true)"
    if [[ -z "$text" ]]; then
      echo "OpenAI-compatible API returned empty content (finish_reason=${finish_reason}${usage_info:+, usage=${usage_info}})" >&2
      return 1
    fi
    printf '%s' "$text"
    ;;
  esac
}
