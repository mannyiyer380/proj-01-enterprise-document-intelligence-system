# Enterprise Document Intelligence System

EDIS is a FastAPI web app for working with business documents (PDF, DOCX, TXT) using LLMs. It can:

- **Chat with documents (RAG):** upload files, or click **Load Dataset** to review the bundled files and **Create** a named knowledge base from them, then ask questions. Replies stream in as they're generated, and cite the document, page and an excerpt. You can preview a cited page with the excerpt highlighted.
- **Keep knowledge bases and chat history:** create and switch between named knowledge bases, delete single files from the Document Library, and reopen earlier conversations from Chat History.
- **Analyze a document:** extract its title, summary, keywords and language.
- **Compare two documents:** summarize the differences page by page for PDFs, or section by section for long unpaginated files.
- **Custom instructions:** set the language, emphasis or level of detail for an analysis or comparison, and save it as your default.
- **Human review:** approve an analysis or comparison result, or request changes with a note and get a regenerated result.
- **My Reports:** find, open and download saved analyses and comparisons as PDF or Word.

The sample dataset in `documents/` contains Indian financial and regulatory documents (RBI, IRDAI, HDFC Life, LIC).

## How it works

| Piece | Implementation |
|---|---|
| API and web UI | FastAPI, static HTML/JS in `app/ui/` |
| LLMs | OpenAI, Groq or Google Gemini through LangChain |
| Workflows | LangGraph graphs for document chat, analysis (sections summarised in parallel) and comparison (pages compared in parallel) |
| Result cache | In-memory `cachetools` cache for analysis and comparison results |
| Background jobs | Larger uploads, dataset indexing, analyses and comparisons run in a per-process job queue |
| Request limits | SQLite-backed per-account and per-IP budgets |
| Retrieval ranking | Weak matches dropped, then re-ranked by similarity and question-word overlap |
| Tracing | Optional LangSmith tracing |
| Embeddings | `BAAI/bge-small-en-v1.5` via the Hugging Face Inference API, falling back to a local [fastembed](https://github.com/qdrant/fastembed) copy if your HF credits run out. Google embeddings are also supported. |
| Vector store | ChromaDB, one collection per session |
| Chunking | Character-based, 1600 chars with 100 overlap (configurable) |
| Auth | Built-in SQLite accounts (default), no login (`local`), or JWT bearer tokens (`jwt`) |

```
app/
├── main.py              # App factory, middleware, error handlers
├── api/                 # HTTP routes (/api/...)
├── ai_module/           # Ingestion, retrieval, chat, analysis, compare, prompts
├── services/            # Orchestration, conversations, storage, accounts, jobs, reports, limits
├── config/config.py     # All settings, read from environment variables
├── utils/               # Logging, model provider, exceptions, LangSmith tracing
└── ui/                  # Front-end pages
documents/               # Sample dataset used by "Load Dataset"
data_downloading_script/ # Downloader for the sample documents, with a Streamlit front end
tests/                   # Pytest suite (model calls are mocked)
.github/workflows/       # CI (lint, tests, dependency audit, Bandit, Docker build) and Deploy to AWS
deploy/ecs/              # ECS task definition and one-time AWS setup script
```

## Implementation status

✅ done · ⏳ pending

### Architecture layers

| Layer | Status | What EDIS includes |
| --- | --- | --- |
| UI | ✅ | HTML, CSS and JavaScript. Login, signup and workspace pages, with a collapsible sidebar you can drag to resize. |
| API | ✅ | FastAPI endpoints for upload, streaming chat, analysis, comparison, review, reports, background jobs and health checks. |
| AI | ✅ | LangChain and LangGraph workflows. OpenAI is the default provider; Groq and Gemini can be selected with `LLM_PROVIDER`. |
| Data | ✅ | Chroma vector index, SQLite for accounts and request limits, and local JSON storage for chat history, reports and review decisions. |
| Cloud / deployment | ✅ | A Dockerfile is available and CI builds the image on every push. GitHub Actions pushes it to Amazon ECR and runs it on Amazon ECS (one EC2 instance, Caddy for HTTPS) ([guide](docs/DEPLOY_AWS.md)). |
| Monitoring / tracing | ✅ | `structlog` JSONL logs, request IDs and optional LangSmith traces. Infrastructure dashboards and alerts are pending. |
| Evaluation | ✅ | An offline Document Chat benchmark that checks facts, citations, missing evidence and routing. |
| Security | ✅ | Login, password hashing, JWT support, session ownership, upload validation, request limits and trace masking. |
| Testing | ✅ | GitHub Actions runs Flake8, pytest, `pip-audit`, Bandit and a Docker build on pushes and pull requests. 70 tests pass locally. |

### Features

| Feature | Status | What EDIS includes |
| --- | --- | --- |
| Validation (Pydantic) | ✅ | API schemas, intent routing and structured result validation. |
| Guardrails | ✅ | One retry for an invalid intent, citation ID validation, and a safe response when no evidence is found. |
| Evaluation | ✅ | Seven benchmark cases for Document Chat. |
| MCP client / server | ⏳ | Pending. |
| Human-in-the-loop | ✅ | **Approve** and **Request changes** for Analysis and Compare. Requesting changes regenerates the result from the note. |
| Memory | ✅ | Separate histories for General Chat and Document Chat, with a Chat History list to reopen conversations, and **New Chat**. |
| Streaming | ✅ | Chat replies stream to the browser as they're generated. |
| Background jobs | ✅ | Long work returns `202 Accepted` with a job ID to poll. |
| Caching | ✅ | In-memory `cachetools` cache for Analysis and Compare results. |
| LLM gateway | ⏳ | Pending. The app calls providers directly. |
| Async | ✅ | Upload, dataset loading, analysis and comparison use async API routes. Blocking work runs in a thread pool. |

## Getting started

Requires **Python 3.12**.

```bash
git clone https://github.com/mannyiyer380/proj-01-enterprise-document-intelligence-system.git
cd proj-01-enterprise-document-intelligence-system

python3.12 -m venv env
source env/bin/activate        # Windows: env\Scripts\activate
pip install -r requirements.txt   # or requirements-dev.txt to also run the tests and checks

cp .env.example .env           # then fill in your keys
```

### Configure `.env`

With the default settings you need:

- `OPENAI_API_KEY`, because `LLM_PROVIDER` defaults to `openai`
- `HF_TOKEN`, because `EMBEDDING_PROVIDER` defaults to `huggingface`

The app checks your settings at startup and tells you if a required key is missing. See [`.env.example`](.env.example) for the common options and [`app/config/config.py`](app/config/config.py) for every setting and its default.

#### Choose the language model

`LLM_PROVIDER` picks the model for document chat, analysis and comparison. OpenAI is the default. Add the API key for the provider you pick. Each model variable is optional.

| Provider | `LLM_PROVIDER` | Model setting and default | API key |
| --- | --- | --- | --- |
| OpenAI | `openai` | `OPENAI_CHAT_MODEL=gpt-4.1-mini` | `OPENAI_API_KEY` |
| Groq | `groq` | `GROQ_CHAT_MODEL=qwen/qwen3.8-27b` | `GROQ_API_KEY` |
| Google Gemini | `google` | `GOOGLE_CHAT_MODEL=gemini-3.5-flash-lite` | `GOOGLE_API_KEY` |

Set `CHAT_LLM_PROVIDER` to use a different provider for chat only. For example, `LLM_PROVIDER=openai` with `CHAT_LLM_PROVIDER=groq` uses OpenAI for analysis and comparison and Groq for chat. Leave it blank to have chat use `LLM_PROVIDER`.

You can also set these for a single run in the terminal. Terminal values take precedence over `.env`:

```bash
LLM_PROVIDER=google GOOGLE_CHAT_MODEL=gemini-3.5-flash-lite uvicorn app.main:app --port 8080
```

### Run

```bash
uvicorn app.main:app --reload --port 8080
```

Open <http://localhost:8080>, create an account, then either upload your own files, or click **Load Dataset** to see the files in `documents/`, type a knowledge-base name and click **Create** to index them.

- Project documentation (this README): <http://localhost:8080/docs>
- Interactive API reference (Swagger): <http://localhost:8080/api-reference>
- Health check: <http://localhost:8080/api/health>

Use port 8080 unless you also change `CORS_ORIGINS`.

### Run with Docker

```bash
docker build -t edis .

docker run --rm -p 8080:8080 \
  -v "$PWD/.env:/app/.env:ro" \
  -v edis-data:/app/output \
  edis
```

- `.env` is mounted read-only at runtime and is never copied into the image (see [`.dockerignore`](.dockerignore)).
- The `edis-data` volume keeps accounts, sessions and indexes when the container is recreated. Remove it with `docker volume rm edis-data` to start fresh.
- Then open <http://localhost:8080> as above.

## Custom instructions

Open **Custom instructions** in Analysis & Summary or Compare to set the language, emphasis or level of detail for that run. Choose **Save as my default** to prefill that workflow for your account. Clear the field and save it to reset the default. The document evidence rules and response validation still apply.

## Human review

Analysis and Compare results start as pending review. Choose **Approve** to accept a result. To get a revision, enter a note and choose **Request changes**: EDIS saves the note and immediately generates a fresh result from the original files. The latest review note takes priority over the original custom instructions. Each revision has its own pending review and links to the previous one.

API clients can read a review with `GET /api/reviews/{review_id}`, using the `X-Review-ID` header from the original result. To generate a revision, save a `changes_requested` decision, then send the original files again with `revision_of` set to that review ID.

## My Reports

Open **My Reports** in the workspace to find your saved summaries and comparisons. Search by filename, filter by report type, and open a report to see its review status, note and revision history. Reports are saved from every successful run, including cached ones, and open without calling the model again. Download any report as PDF or Word (`.docx`). Reports are private to each account.

## Workload limits and background jobs

| Scope | Default |
| --- | --- |
| Chat, upload, dataset indexing, analysis and comparison | 30 requests per minute and 100 per UTC day for each account |
| Signup and login | 10 attempts per minute per client IP |
| Analysis input | 15 MB, 150 PDF pages and 500,000 extracted characters per file |
| Comparison input | 15 MB, 100 PDF pages and 500,000 extracted characters per file |
| Background processing | Two active or waiting jobs per account |
| Document chat retrieval | Minimum cosine similarity of `0.35`, then re-ranked by similarity and question-word overlap |
| Model options | Temperature `0`, a 30-second timeout and one SDK retry per model |

Each limit can be overridden with an environment variable (`REQUESTS_PER_MINUTE`, `MAX_ANALYSIS_PAGES`, `RETRIEVAL_MIN_SIMILARITY`, `MODEL_TIMEOUT_SECONDS` and so on; see [`app/config/config.py`](app/config/config.py)).

The workspace queues dataset knowledge-base creation, larger uploads, analyses, comparisons and revisions. API clients can also send `background=true` as a form field to Analysis or Compare. A queued request returns `202 Accepted` with a `job_id` and a `Location` header; poll `GET /api/jobs/{job_id}` from the same account for the result and review ID. Job status is kept in the app process for up to 30 minutes after it finishes, so run a single app worker. Saved reports and request counts are stored on disk.

## Caching

Analysis and Compare results are cached in memory with `cachetools`. Each entry belongs to one user, lasts up to one hour, and the cache holds at most 100 entries across both workflows. Changing the custom instructions creates a separate entry. A cache hit skips document parsing and model calls. Look for `cache_hit` or `cache_miss` in the logs. The cache is per process, so it is emptied when the app restarts.

## Tests

The **Python CI** workflow in [`.github/workflows/ci.yml`](.github/workflows/ci.yml) runs on every push and pull request, in three jobs:

- **lint-and-test:** Flake8 checks for syntax errors and Pyflakes findings such as undefined names and unused imports, then pytest runs the test suite with mocked model responses.
- **security:** `pip-audit` checks the runtime dependencies for known vulnerabilities, and Bandit scans the Python code.
- **docker-build:** builds the application image.

None of them need API keys.

The audit has a temporary exception for four ChromaDB server advisories (`PYSEC-2026-311`, `PYSEC-2026-3813`, `PYSEC-2026-3814` and `PYSEC-2026-3815`). EDIS only uses Chroma's embedded `PersistentClient` with its own embeddings, not the Chroma server those advisories cover. Remove the exceptions when patched versions are released, or before enabling a Chroma server. [ChromaDB issue](https://github.com/chroma-core/chroma/issues/7909)

It also has a temporary exception for four `orjson` advisories (`PYSEC-2026-4403` to `PYSEC-2026-4406`, published 8–10 December 2026): hash collisions and memory-safety bugs in `orjson.loads()` and `orjson.dumps()`. `orjson` 3.13.0 is required by ChromaDB and LangSmith and is the latest release, so there is no fixed version to upgrade to yet. Check for a new `orjson` release regularly; when one is out, upgrade and remove these four exceptions.

Run the same checks locally. `requirements-dev.txt` includes the runtime dependencies plus the test and audit tools:

```bash
pip install -r requirements-dev.txt
export PYTHON_DOTENV_DISABLED=1 LANGSMITH_TRACING=false LANGSMITH_TRACING_V2=false
python -m flake8 --select E9,F app data_downloading_script tests
python -m pytest -q tests
python -m pip_audit -r requirements.txt      # unfiltered: also shows the ChromaDB and orjson advisories
python -m bandit -r app data_downloading_script -ll
```

## Chat evaluation

`app/ai_module/evals.py` benchmarks document chat against the providers configured in `.env`. It makes real model and embedding calls, so it uses your API credits.

```bash
python -m app.ai_module.evals
```

It builds a synthetic two-page handbook in a temporary Chroma index. Then it checks answer facts and cited pages, how missing evidence is handled, and whether greetings, follow-ups and an unrelated question skip retrieval. LangSmith tracing is off during the run. Exit code `0` means every case passed, `1` means at least one failed, and `2` means setup failed.

## LangSmith tracing (optional)

Tracing is off by default. To turn it on, add these to your `.env`:

```dotenv
LANGSMITH_TRACING=true
LANGSMITH_API_KEY=<your-workspace-api-key>
LANGSMITH_PROJECT=<your-tracing-project-name>
# LANGSMITH_ENDPOINT=https://eu.api.smith.langchain.com   # only for regional workspaces
```

Restart the app and run a chat or analysis request. Traces keep timings and selected metadata, but inputs and outputs are hidden and raw error text is replaced by a pointer to the application logs. Each trace's `request_id` matches the `X-Request-ID` response header and the JSON logs.

## Downloading more sample documents

The downloader also has a Streamlit front end:

```bash
cd data_downloading_script
streamlit run streamlit_app.py
```

Files are saved to `data_downloading_script/downloads/`, which is git-ignored.

## Runtime data

The app writes the following folders at runtime. Both are git-ignored:

- `output/storage/`: user accounts and request limits (SQLite), per-session uploads and parsed copies (`sessions/<id>/parsed/`), chat history, saved reports and Chroma indexes
- `logs/`: structured JSON logs (`edis_*.jsonl`)

Deleting a session removes its uploads, parsed copies and index. Delete `output/` to reset all accounts, sessions and reports.

## Production notes

- `APP_ENV=production` accepts `AUTH_MODE=sqlite` (built-in login page) or `AUTH_MODE=jwt` (with a `JWT_SECRET` of at least 32 characters). It refuses `local`, which has no login.
- To deploy on AWS (ECR, ECS on one EC2 instance, IAM, HTTPS through Caddy), follow [docs/DEPLOY_AWS.md](docs/DEPLOY_AWS.md). The files it uses are in `deploy/ecs/` and `.github/workflows/deploy.yml`.
- Never commit `.env`. Only `.env.example` belongs in git.
