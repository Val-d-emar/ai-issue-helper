# AI Issue Helper

---

## English

> **[🇬🇧 EN](#english)** | **[🇷🇺 RU](#русский)**

Universal composite GitHub Action that helps refine GitHub Issues against your project architecture: asks clarifying questions on creation, analyzes comment threads, suggests subtask decomposition, and stops spending tokens immediately when the trigger tag is removed.

### Key Features

- **Opt-in trigger (`?ai`)**: runs only if `?ai` (configurable via `trigger_tag`) is present in the issue's **first post** (`issue.body`).
- **Instant kill-switch**: remove `?ai` from the first post and the action stays completely silent on subsequent edits and comments (`0` tokens spent).
- **Architecture-aware**: reads your architecture doc from a repository path (`docs/ARCHITECTURE.md`), a GitHub `blob` URL, or a **GitHub Discussions** thread URL.
- **Two-stage workflow**:
  1. `issues` (`opened`, `edited`): checks alignment with architecture, asks 2–5 clarifying questions, and proposes default parameters (deduplicated via hidden HTML marker).
  2. `issue_comment` (`created`): summarizes discussion progress, suggests updates to Acceptance Criteria, and proposes a concrete subtask checklist.
- **Multi-provider support**:
  - `deepseek` (alias: `deepseak`) — default `deepseek-v4-pro`
  - `openai` (aliases: `chatgpt`, `gpt`) — default `gpt-6.2-sol`
  - `claude` (aliases: `anthropic`, `cloud`) — default `claude-sonnet-5-5`
  - `openai_compatible` (aliases: `openapi`, `openrouter`, `custom`) — any OpenAI-compatible API via `api_base_url` (Groq, OpenRouter, NVIDIA NIM, Gemini OpenAI-compat, vLLM, etc.)
- **Security & Zero-Checkout**:
  - No `actions/checkout` required in your caller workflow; files/discussions are fetched directly via `GITHUB_TOKEN`.
  - Pre-flight secret scanning and redaction (`ghp_`, `sk-`, `AKIA`, `Bearer`, private keys).
  - Author trust filter (`allowed_associations`) and bot-loop protection.
  - Non-blocking by default (`blocking: false`).
- **Branch Autodetection and RAG**: automatically determines the target branch from the task's **Development** section (`linkedBranches` / linked open PR) or the `?branch=...` tag. It pulls the `./rag/<branch>/` bundle from the `ai-rag-db` branch (built via `ci-rag-maker`), provides a compact file tree with sizes, and supports secure access to files via `?allow` / `?disallow` (with convenient Quote reply).

### Quick Start

Add `.github/workflows/ai-issue-helper.yml` to your repository (works in both **public** and **private** repositories):

```yaml
name: AI Issue Helper

on:
  issues:
    types: [opened, edited]
  issue_comment:
    types: [created]

concurrency:
  group: ai-issue-helper-${{ github.event.issue.number }}
  cancel-in-progress: true

jobs:
  assist:
    if: >-
      github.event_name == 'issues' ||
      (github.event_name == 'issue_comment' && github.event.comment.user.type != 'Bot')
    runs-on: ubuntu-latest
    permissions:
      contents: read # required if architecture_ref points to a repo file
      issues: write # required to read issues/comments and post replies
      discussions: read # required if architecture_ref points to GitHub Discussions
    steps:
      - name: Run AI Issue Helper
        uses: Val-d-emar/ai-issue-helper@v1
        with:
          provider: "deepseek"
          model: "deepseek-v4-pro"
          api_key: ${{ secrets.DEEPSEEK_API_KEY }}
          architecture_ref: "docs/ARCHITECTURE.md"
          reasoning_effort: "high"
          blocking: "false"
```

### Provider Examples

- **OpenAI (`chatgpt`)**: `provider: "openai"`, `model: "gpt-6.2-sol"`, `api_key: ${{ secrets.OPENAI_API_KEY }}`
- **Anthropic (`claude`)**: `provider: "claude"`, `model: "claude-sonnet-5-5"`, `api_key: ${{ secrets.ANTHROPIC_API_KEY }}`
- **Groq (`openai_compatible`)**: `provider: "openai_compatible"`, `api_base_url: "https://api.groq.com/openai/v1"`, `model: "openai/gpt-oss-120b"`, `api_key: ${{ secrets.GROQ_API_KEY }}`

### Inputs

| Input                  | Default                     | Description                                                                |
| :--------------------- | :-------------------------- | :------------------------------------------------------------------------- |
| `provider`             | `deepseek`                  | `deepseek`, `openai`, `claude`, or `openai_compatible` (aliases supported) |
| `api_key`              | _(required)_                | Provider API key                                                           |
| `model`                | `""`                        | Model ID (auto-selected per provider if omitted)                           |
| `api_base_url`         | `""`                        | Custom API base URL (required for `openai_compatible`)                     |
| `architecture_ref`     | `""`                        | Repo file path, `blob` URL, or GitHub Discussion URL                       |
| `github_token`         | `${{ github.token }}`       | Token for reading context and posting comments                             |
| `trigger_tag`          | `?ai`                       | Trigger tag in `issue.body`                                                |
| `allowed_associations` | `OWNER,MEMBER,COLLABORATOR` | Allowed `author_association` values                                        |
| `reasoning_effort`     | `high`                      | Reasoning effort (`medium`, `high`, `max`, or empty to omit)               |
| `max_tokens`           | `4096`                      | Max output tokens                                                          |
| `max_arch_chars`       | `24000`                     | Max characters read from architecture doc                                  |
| `max_comments`         | `25`                        | Max recent comments included in discussion context                         |
| `language`             | `Russian`                   | Response language                                                          |
| `blocking`             | `false`                     | Fail workflow on API/network error if `true`                               |
| `max_context_tokens`   | `800000`                    | Total context budget in tokens (800,000 for 1M models, 80,000 for 128K)    |
| `rag_branch`           | `ai-rag-db`                 | Branch with artifacts `./<rag_dir>/<branch>/` (empty to disable)           |
| `rag_dir`              | `rag`                       | Root folder inside`rag_branch`                                             |
| `rag_repo`             | `""`                        | External repository `owner/name` for RAG (empty = current repository)      |
| `rag_token`            | `""`                        | PAT with `Contents: Read` permission for an external private `rag_repo`    |
| `allow_files_tag`      | `?allow`                    | Tag in the user's comment allowing file reading                            |
| `disallow_files_tag`   | `?disallow`                 | A tag in the user's comment that prohibits reading files                   |
| `max_tree_lines`       | `250`                       | Maximum number of lines in the file tree of the branch with sizes          |

### Outputs

| Output        | Description                                                                        |
| :------------ | :--------------------------------------------------------------------------------- |
| `executed`    | `true` if an LLM request was made, otherwise `false`                               |
| `mode`        | `initial`, `discussion`, or `skipped`                                              |
| `status`      | `success`, `error`, or `skipped`                                                   |
| `provider`    | Normalized provider name (`deepseek`, `openai`, `claude`, `openai_compatible`)     |
| `model`       | Explicitly configured model ID (if set)                                            |
| `comment_id`  | Posted GitHub comment ID (empty if skipped or failed before posting)               |
| `comment_url` | Direct HTML URL of the posted GitHub comment                                       |
| `response`    | Full posted comment text without hidden HTML markers (or error message on failure) |

---

## Русский

> **[🇬🇧 EN](#english)** | **[🇷🇺 RU](#русский)**

Универсальный Composite GitHub Action, который помогает прорабатывать задачи (GitHub Issues) с учётом архитектуры вашего проекта: задаёт уточняющие вопросы при создании, анализирует переписку в комментариях, предлагает декомпозицию на подзадачи и мгновенно замолкает при удалении тега активации.

### Основные возможности

- **Активация по тегу (`?ai`)**: запускается только если тег `?ai` (настраивается через `trigger_tag`) указан в **первом сообщении** задачи (`issue.body`).
- **Мгновенный стоп-кран**: если удалить `?ai` из первого сообщения, экшен перестаёт реагировать на правки и новые комментарии (`0` потраченных токенов).
- **Учёт архитектуры проекта**: подтягивает документ архитектуры по пути в репозитории (`docs/ARCHITECTURE.md`), по `blob`-ссылке или по ссылке на **GitHub Discussions**.
- **Два режима работы**:
  1. `issues` (`opened`, `edited`): сверяет задачу с архитектурой, задаёт 2–5 уточняющих вопросов и предлагает варианты параметров (защита от дублирования через скрытый HTML-маркер).
  2. `issue_comment` (`created`): резюмирует обсуждение, подсказывает, что уточнить в постановке, и формирует чек-лист декомпозиции на подзадачи.
- **Поддержка разных API**:
  - `deepseek` (алиас: `deepseak`) — по умолчанию `deepseek-v4-pro`
  - `openai` (алиасы: `chatgpt`, `gpt`) — по умолчанию `gpt-6.2-sol`
  - `claude` (алиасы: `anthropic`, `cloud`) — по умолчанию `claude-sonnet-5-5`
  - `openai_compatible` (алиасы: `openapi`, `openrouter`, `custom`) — любой OpenAI-совместимый API через `api_base_url` (Groq, OpenRouter, NVIDIA NIM, Gemini OpenAI-compat, vLLM и др.)
- **Безопасность и отсутствие checkout**:
  - Закрытому репозиторию не нужно делать `actions/checkout` — файл архитектуры и переписка читаются точечно через `GITHUB_TOKEN`.
  - Pre-flight сканирование и маскирование случайных секретов (`ghp_`, `sk-`, `AKIA`, `Bearer`, приватные ключи).
  - Фильтр доверенных авторов (`allowed_associations`), защита от зацикливания с ботами и неблокирующий режим по умолчанию (`blocking: false`).
- **Автоопределение ветки и RAG**: автоматически определяет целевую ветку из секции **Development** задачи (`linkedBranches` / связанный открытый PR) или тега `?branch=...`. Подтягивает бандл `./rag/<branch>/` из ветки `ai-rag-db` (собранный через `ci-rag-maker`), передаёт компактное дерево файлов с размерами и поддерживает безопасный доступ к файлам по `?allow` / `?disallow` (с удобным Quote reply).

### Быстрый старт (подключение к закрытому или открытому репозиторию)

Создайте в целевом репозитории файл `.github/workflows/ai-issue-helper.yml`:

```yaml
name: AI Issue Helper

on:
  issues:
    types: [opened, edited]
  issue_comment:
    types: [created]

concurrency:
  group: ai-issue-helper-${{ github.event.issue.number }}
  cancel-in-progress: true

jobs:
  assist:
    if: >-
      github.event_name == 'issues' ||
      (github.event_name == 'issue_comment' && github.event.comment.user.type != 'Bot')
    runs-on: ubuntu-latest
    permissions:
      contents: read # нужно, если architecture_ref указывает на файл в репозитории
      issues: write # нужно для чтения issue/комментариев и публикации ответа
      discussions: read # нужно, если architecture_ref указывает на GitHub Discussions
    steps:
      - name: Run AI Issue Helper
        uses: Val-d-emar/ai-issue-helper@v1
        with:
          provider: "deepseek"
          model: "deepseek-v4-pro"
          api_key: ${{ secrets.DEEPSEEK_API_KEY }}
          architecture_ref: "docs/ARCHITECTURE.md"
          reasoning_effort: "high"
          blocking: "false"
```

### Примеры для других провайдеров

- **OpenAI (`chatgpt`)**: `provider: "openai"`, `model: "gpt-6.2-sol"`, `api_key: ${{ secrets.OPENAI_API_KEY }}`
- **Anthropic (`claude`)**: `provider: "claude"`, `model: "claude-sonnet-5-5"`, `api_key: ${{ secrets.ANTHROPIC_API_KEY }}`
- **Groq (`openai_compatible`)**: `provider: "openai_compatible"`, `api_base_url: "https://api.groq.com/openai/v1"`, `model: "openai/gpt-oss-120b"`, `api_key: ${{ secrets.GROQ_API_KEY }}`

### Параметры (`inputs`)

| Параметр               | По умолчанию                | Описание                                                                       |
| :--------------------- | :-------------------------- | :----------------------------------------------------------------------------- |
| `provider`             | `deepseek`                  | `deepseek`, `openai`, `claude` или `openai_compatible` (поддерживаются алиасы) |
| `api_key`              | _(обязателен)_              | API-ключ выбранного провайдера                                                 |
| `model`                | `""`                        | ID модели (если пусто — выбирается дефолт провайдера)                          |
| `api_base_url`         | `""`                        | Базовый URL API (обязателен для `openai_compatible`)                           |
| `architecture_ref`     | `""`                        | Путь к файлу в репо, `blob`-URL или ссылка на GitHub Discussion                |
| `github_token`         | `${{ github.token }}`       | Токен GitHub для чтения контекста и постинга комментариев                      |
| `trigger_tag`          | `?ai`                       | Тег активации в первом сообщении задачи                                        |
| `allowed_associations` | `OWNER,MEMBER,COLLABORATOR` | Разрешённые роли авторов                                                       |
| `reasoning_effort`     | `high`                      | Уровень рассуждений (`medium`, `high`, `max` или пусто)                        |
| `max_tokens`           | `4096`                      | Лимит токенов ответа модели                                                    |
| `max_arch_chars`       | `24000`                     | Лимит символов документа архитектуры                                           |
| `max_comments`         | `25`                        | Максимум последних комментариев в контексте                                    |
| `language`             | `Russian`                   | Язык ответов                                                                   |
| `blocking`             | `false`                     | Валить ли job при сбое API (`true`/`false`)                                    |
| `max_context_tokens`   | `800000`                    | Общий бюджет контекста в токенах (800000 для 1M моделей, 80000 для 128K)       |
| `rag_branch`           | `ai-rag-db`                 | Ветка с артефактами `./<rag_dir>/<branch>/` (пусто для отключения)             |
| `rag_dir`              | `rag`                       | Корневая папка внутри `rag_branch`                                             |
| `rag_repo`             | `""`                        | Внешний репозиторий `owner/name` для RAG (пусто = текущий репозиторий)         |
| `rag_token`            | `""`                        | PAT с правом `Contents: Read` для внешнего приватного `rag_repo`               |
| `allow_files_tag`      | `?allow`                    | Тег в комментарии пользователя, разрешающий чтение файлов                      |
| `disallow_files_tag`   | `?disallow`                 | Тег в комментарии пользователя, запрещающий чтение файлов                      |
| `max_tree_lines`       | `250`                       | Максимум строк в дереве файлов ветки с размерами                               |

### Выходы (`outputs`)

| Выход         | Описание                                                                             |
| :------------ | :----------------------------------------------------------------------------------- |
| `executed`    | `true`, если выполнялся запрос к LLM, иначе `false`                                  |
| `mode`        | `initial`, `discussion` или `skipped`                                                |
| `status`      | `success`, `error` или `skipped`                                                     |
| `provider`    | Нормализованное имя провайдера (`deepseek`, `openai`, `claude`, `openai_compatible`) |
| `model`       | Явно заданный ID модели (если указан)                                                |
| `comment_id`  | ID созданного комментария на GitHub (или пусто)                                      |
| `comment_url` | Прямая ссылка (`html_url`) на опубликованный комментарий                             |
| `response`    | Полный текст комментария без скрытого HTML-маркера (или текст ошибки при сбое)       |

### Локальная проверка (для разработки)

```bash
shellcheck scripts/*.sh tests/*.sh
./tests/smoke_test.sh
# Для реального прогона через .env файл:
./tests/local_run.sh
```
