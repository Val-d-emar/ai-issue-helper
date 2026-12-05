# Архитектура AI issue helper

## 1. Анализ требований и граничных случаев

### Функциональные требования

1. **Универсальный публичный GitHub Action (`AI issue helper`)** в отдельном репозитории с переключением LLM-провайдера через входной флаг:
   - `deepseek` (алиас `deepseak`) — DeepSeek V4 API (`deepseek-v4-pro` / `deepseek-flash`);
   - `openai` (алиас `chatgpt`) — OpenAI API (семейство GPT-6, например `gpt-6.2-sol`);
   - `claude` (алиасы `cloud`, `anthropic`) — Anthropic Messages API (`claude-sonnet-5-5`, `claude-opus-5-5`);
   - `openai_compatible` (алиасы `openapi`, `custom`, `openrouter`) — произвольный OpenAI-совместимый endpoint через `api_base_url` (OpenRouter, Groq, Together, Ollama/vLLM, Gemini OpenAI-compat).
2. **Триггер создания задачи (`opened`)**: анализ запускается **только** при наличии тега `$AI_TRIGGER_TAG` в теле первого сообщения (`issue.body`).
   - _Граничный случай_: автор создал issue без `$AI_TRIGGER_TAG`, а затем отредактировал первый пост и добавил `$AI_TRIGGER_TAG`. Целесообразно обрабатывать `issues: [opened, edited]`, но ставить скрытый HTML-маркер `<!-- ai-issue-helper:kind=initial -->` в первый ответ бота, чтобы повторные косметические правки `issue.body` не тратили токены.
3. **Учёт архитектуры проекта**: ссылка или путь к документу передаётся через `inputs`. Поддерживаем два источника:
   - файл в репозитории (относительный путь `docs/ARCHITECTURE.md` или GitHub `blob`-URL);
   - обсуждение в **GitHub Discussions** (`https://github.com/<owner>/<repo>/discussions/<N>`).
4. **Вопросы и предложения в первом комментарии**: оценка полноты постановки, выявление пробелов относительно архитектуры, 2–5 уточняющих вопросов.
5. **Диалог в комментариях (`issue_comment: [created]`)**: анализ всей нити переписки + новых ответов, рекомендации по уточнению параметров задачи и **разбивке на подзадачи** (чек-лист / scope / зависимости).
6. **Механизм остановки (при удалении `$AI_TRIGGER_TAG`)**:
   - Если `$AI_TRIGGER_TAG` удалён из **первого поста** (`issue.body`), то ни `issues: [edited]`, ни последующие `issue_comment` не должны делать никаких запросов к LLM и тратить токены (немедленный `exit 0`).
   - Проверка `$AI_TRIGGER_TAG` должна идти по границам токена (`(^|[^[:alnum:]_])$AI_TRIGGER_TAG([^[:alnum:]_-]|$)`), чтобы не срабатывать на `$AI_TRIGGER_TAG`, `mail$AI_TRIGGER_TAG.com` или `$AI_TRIGGER_TAG-bot`.

### Нефункциональные требования и безопасность

- **Защита от бесконечных циклов**: игнорировать комментарии от ботов (`user.type == "Bot"`, `github-actions[bot]`) и комментарии, содержащие наш HTML-маркер.
- **Защита от сжигания токенов (Cost Control) и доверие**: проверять `author_association` (по умолчанию `OWNER,MEMBER,COLLABORATOR`), задавать `concurrency` по номеру issue, ограничивать размер документа архитектуры и истории комментариев.
- **Pre-flight сканирование на секреты**: перед отправкой во внешний API тела issue, комментариев и архитектурного документа выполнять маскирование потенциальных ключей (`sk-...`, `ghp_...`, `AKIA...`, private keys).
- **Защита от Prompt Injection**: жёсткое разделение `system` и `user` инструкций; явная директива считать текст issue и комментариев недоверенными данными.
- **Неблокирующий контракт (`blocking: false` по умолчанию)**: сетевые или API-сбои логируются/комментируются и не «краснят» автоматизацию без явного включения строгого режима.
- **Актуальность среды выполнения (конец 2026 года)**: на GitHub-hosted раннерах Node.js 20 удалён в сентябре 2026, а `ubuntu-latest` переехал на Ubuntu 26.04. Отказ от JS-экшена в пользу **Composite Action на `bash` + `gh` + `jq` + `curl`** полностью убирает зависимость от runtime Node.js.

---

## 2. Сравнение вариантов решения

| Критерий                            | Вариант A: Composite Action (`bash` + `gh` + `jq` + `curl`)                           | Вариант B: JS/TS Action (Node.js 24)                | Вариант C: Внешний сервис (AWS Lambda + API Gateway + GitHub App) |
| :---------------------------------- | :------------------------------------------------------------------------------------ | :-------------------------------------------------- | :---------------------------------------------------------------- |
| **Соответствие требованиям**        | **100%** (именно `bash`, `gh`, `jq`)                                                  | Нарушает предпочтение стека (`node`)                | Избыточно для одного action                                       |
| **Зависимость от runtime / сборки** | Нулевая (нет `npm install`, сборки бандла, Node.js deprecation)                       | Требует сборки (`ncc`/`rollup`), поддержки Node 24+ | Требует деплоя в AWS, Terraform/SAM, хранения секретов            |
| **Zero-Checkout в закрытом репо**   | Да (`gh api` читает только нужный файл/Discussion)                                    | Да                                                  | Да                                                                |
| **Сложность поддержки 4 API**       | Средняя (модульный `providers.sh` + `jq`)                                             | Низкая (официальные SDK)                            | Низкая                                                            |
| **Отладка на Debian 13**            | Простая (локальный прогон bash-скриптов с `gh`/`jq`/`shellcheck`)                     | Требует Node 24 локально                            | Требует SAM/LocalStack или деплоя                                 |
| **Стоимость владения**              | Бесплатно (в рамках минут GitHub Actions; для приватного репо 2000 мин/мес бесплатно) | Бесплатно                                           | Отдельный биллинг AWS + поддержка TLS/webhook                     |

**Рекомендация архитектора:** выбираем **Вариант A (Composite GitHub Action на `bash` + `gh` + `jq` + `curl`)**.
Вариант C (AWS Lambda) имеет смысл рассматривать только на следующем этапе, если экшен вырастет в SaaS для десятков организаций или потребует асинхронной очереди задач с долгим RAG по всей кодовой базе.

---

## 3. Архитектура информационной системы

### Почему отдельный репозиторий должен быть публичным

GitHub позволяет закрытым репозиториям на **любом** тарифном плане (включая Free/Pro) подключать сторонние экшены из **публичных** репозиториев (`uses: <owner>$AI_TRIGGER_TAG-issue-helper@v1`). Для подключения экшена из _другого закрытого_ репозитория потребовался бы GitHub Enterprise или ручное прокидывание PAT/SSH. При этом ваш закрытый проект и секреты остаются полностью изолированными:

- Экшен исполняется внутри раннера вашего **закрытого** репозитория.
- Для чтения документа архитектуры и комментариев используется одноразовый `GITHUB_TOKEN` вызывающего workflow.
- **Секретная и архитектурная изоляция**: в публичном репозитории хранится только универсальный код (`bash`-скрипты). Даже полный `actions/checkout` закрытого репозитория не требуется — нужный файл или Discussion забирается точечно через `gh api`.

### Поток данных (Pipeline)

```text
[Private Repo Event: issues(opened|edited) / issue_comment(created)]
        │
        ▼
[Caller Workflow (.github/workflows/ai-issue-helper.yml)]
  │ permissions: contents:read, issues:write, discussions:read
  │ env: API_KEY = secrets.DEEPSEEK_API_KEY
  ▼
[Public Composite Action: owner/ai-issue-helper@v1]
  ├──► 1. Pre-flight Guards (github.sh)
  │       • Проверка comment != Bot & нет маркера <!-- ai-issue-helper: -->
  │       • Запрос свежего Issue через `gh api` (актуальный body и author_association)
  │       • Проверка тега `$AI_TRIGGER_TAG` в issue.body -> если нет: LOG + exit 0 (0 токенов!)
  │       • Если event == issues/edited и маркер `kind=initial` уже есть -> exit 0
  │       • Проверка доверенности автора (OWNER/MEMBER/COLLABORATOR)
  │
  ├──► 2. Context Loader (github.sh)
  │       • Загрузка архитектуры:
  │           - Discussions URL -> `gh api graphql` (title + body + comments)
  │           - Blob URL или repo path -> `gh api` (raw content)
  │       • Загрузка нити комментариев (для режима `discussion`)
  │
  ├──► 3. Sanitizer (sanitize.sh)
  │       • Маскирование токенов/ключей/PEM до отправки во внешний API
  │       • Усечение по лимитам символов (cost guard)
  │
  ├──► 4. Unified LLM Adapter (providers.sh)
  │       • deepseek | openai | claude | openai_compatible -> curl + jq
  │       • Учёт специфики API 2026 (отказ от temperature для Claude 2026-10-21 и GPT-6.2)
  │
  └──► 5. Publisher & Non-blocking Contract (main.sh)
          • Постинг комментария через `gh issue comment` со скрытым маркером
          • При сбое API и blocking=false -> комментарий-предупреждение и exit 0
```

### Структура публичного репозитория `ai-issue-helper`

```text
ai-issue-helper/
├── action.yml               # Метаданные Composite Action (передача inputs через env:)
├── scripts/
│   ├── main.sh              # Точка входа и оркестратор (initial / discussion)
│   ├── github.sh            # Работа с gh CLI (REST + GraphQL для Discussions)
│   ├── sanitize.sh          # Pre-flight поиск/маскирование секретов и усечение текста
│   └── providers.sh         # Единый адаптер для DeepSeek, OpenAI, Claude, OpenAI-compat
├── tests/
│   └── smoke_test.sh        # Локальные тесты логики ($AI_TRIGGER_TAG, sanitize, парсинг URL)
└── README.md
```
