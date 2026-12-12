# EDIS: How the Enterprise Document Intelligence System Works

> **Living document.** It describes only code that exists in this repo today. When the code changes, update the matching section (see [§15](#15-current-status-and-keeping-this-doc-current)).
>
> **Last updated:** 2026-11-29 (matches branch `sync-project-01` at commit `3753167`)

**How to read this.** If you're new to these ideas, read §1 and §2, look at the diagrams, and use the [glossary](#16-glossary) as you go. If you're an experienced engineer, skip to §3 for the file map and §5–§9 for the details. Each section links to the code it describes.

## Contents

1. [Goal of the project](#1-goal-of-the-project)
2. [Architecture at a glance](#2-architecture-at-a-glance)
3. [Project map](#3-project-map)
4. [Life of a request](#4-life-of-a-request)
5. [Ingestion and indexing](#5-ingestion-and-indexing)
6. [Chat: routing and document answers](#6-chat-routing-and-document-answers)
7. [Document analysis](#7-document-analysis)
8. [Document comparison](#8-document-comparison)
9. [Custom instructions, reports, human review and caching](#9-custom-instructions-reports-human-review-and-caching)
10. [Accounts, sessions and storage](#10-accounts-sessions-and-storage)
11. [Configuration and model providers](#11-configuration-and-model-providers)
12. [Logging, tracing and error handling](#12-logging-tracing-and-error-handling)
13. [Tests and evaluation](#13-tests-and-evaluation)
14. [Running it](#14-running-it)
15. [Current status and keeping this doc current](#15-current-status-and-keeping-this-doc-current)
16. [Glossary](#16-glossary)

---

## 1. Goal of the project

EDIS lets you ask questions of business documents. You upload PDF, Word (`.docx`) or text files, or load the bundled dataset. Then you ask questions in plain English and get answers that cite the document and page each fact came from.

It does three jobs:

| Feature | You give it | You get back |
|---|---|---|
| **Chat with documents** | A question about the documents in one of your knowledge bases | An answer streamed word by word, plus the source passages the model actually cited (document, page, relevance score), each with a page preview |
| **Analyze a document** | One file, plus optional instructions | Title, summary, keywords, language and page count |
| **Compare two documents** | A reference file and an updated file, plus optional instructions | What changed, page by page or section by section |

Every analysis and comparison is **saved as a report** you can reopen and download as PDF or Word. A report can be **approved, or sent back with a note that regenerates it** (human review, §9), and repeated requests are served from a **cache** (§9). Slow work runs as **background jobs**, and every account has **request limits** (§4).

The sample dataset in [`documents/`](../documents) holds four Indian financial and regulatory documents: the RBI KYC Directions, an IRDAI life insurance master circular, and the HDFC Life and LIC annual reports. These are the kind of long, dense documents a compliance or finance team has to answer questions about.

### The analogy: a research librarian

Think of EDIS as a research librarian in a private reading room.

| In the library | In EDIS | Technical term |
|---|---|---|
| You bring books into a private reading room | You start a session and load documents | Session, ingestion |
| The librarian cuts each book into index cards of about a paragraph | Text is split into ~1,600-character pieces | Chunking |
| Each card gets a "meaning fingerprint", so cards about similar ideas sit together even when they use different words | Each chunk becomes a list of numbers that captures its meaning | Embedding |
| The cards go into a catalogue sorted by meaning | Chunks and fingerprints are stored in ChromaDB | Vector database |
| You say something; the librarian first decides whether it needs the books at all | A model call classifies the message as general chat or a document question | Intent routing |
| For a book question, they fingerprint it and pull the 4 closest cards | Your question is embedded and the nearest chunks are fetched | Retrieval |
| They answer from only those cards and list which cards they used | The LLM returns an answer plus the IDs of the chunks that support it | Grounded generation |
| Writing a book report | Summary and metadata for one file | Analysis |
| Laying two editions side by side and noting changes | Page-by-page or section-by-section diff in plain English | Comparison |
| A supervisor signs off the report, or sends it back and gets a rewrite | Approve, or Request changes to regenerate | Human-in-the-loop review |
| Finished reports go into a filing cabinet you can search | My Reports, with PDF and Word downloads | Report storage and export |

Retrieval followed by generation is called **RAG (Retrieval-Augmented Generation)**. Its key benefit: the model answers from *your* documents rather than from memory, and can show its sources.

The librarian's "brain" is a large language model (LLM) from **OpenAI (default), Groq or Google**, chosen in configuration.

---

## 2. Architecture at a glance

EDIS is a single Python web server. It serves both the web pages and a JSON API, keeps its data on the local disk, and calls hosted AI services over the internet. The three AI features each run as a **LangGraph** workflow: a small graph of steps, some of which run in parallel.

```mermaid
flowchart TB
    subgraph Browser["Browser"]
        UI["Web UI<br/>app/ui/*.html, app.js"]
    end

    subgraph Server["FastAPI server (app/main.py)"]
        MW["Middleware<br/>request ID, same-origin check,<br/>logging, error handlers"]
        AUTH["Auth<br/>app/security.py<br/>app/api/auth_routes.py"]
        LIM["RequestLimits<br/>per-account and per-IP budgets"]
        ROUTES["API routes<br/>app/api/routes.py"]
        JOBS["BackgroundJobs<br/>2 worker threads"]
        PORTAL["PortalService<br/>app/services/document_workflows.py<br/>(the orchestrator)"]
        CONV["ConversationService<br/>app/services/conversations.py<br/>chat + streaming + history"]
        CACHE["DocumentResultCache<br/>+ ResultReviewStore (reports)"]

        subgraph AI["AI modules (app/ai_module/)"]
            ING["document_ingestion.py<br/>parse, validate, chunk, embedders"]
            RET["retrieval.py<br/>IndexService: index + search"]
            CHAT["document_chat.py<br/>routing + grounded answers"]
            CG["document_chat_graph.py<br/>LangGraph: rewrite → retrieve → answer"]
            ANA["document_analysis.py<br/>LangGraph: parallel section summaries"]
            CMP["document_compare.py<br/>LangGraph: parallel page / section compare"]
            PM["prompt_manager.py<br/>all prompts"]
        end

        MP["ModelProvider<br/>app/utils/model_provider.py"]
        TR["langsmith_tracing.py<br/>(optional)"]
    end

    subgraph Disk["Local disk (output/, logs/)"]
        SQL[("accounts.sqlite3<br/>request_limits.sqlite3")]
        SESS[("sessions/{id}/<br/>manifest, history, files, parsed/")]
        USR[("general_chat/, instruction_defaults/,<br/>result_reviews/ (reports)")]
        CHROMA[("chroma/<br/>vector index")]
        LOGS[("logs/*.jsonl")]
    end

    subgraph Cloud["External services"]
        LLM["LLM<br/>OpenAI / Groq / Google"]
        EMB["Embeddings<br/>Hugging Face / Google"]
        LS["LangSmith<br/>(only if enabled)"]
    end

    UI -- "HTTP + cookie,<br/>SSE for chat" --> MW --> AUTH --> LIM --> ROUTES --> PORTAL
    ROUTES -- "slow work" --> JOBS --> PORTAL
    LIM --- SQL
    AUTH --- SQL
    PORTAL --> CONV --> CHAT & CG & RET
    PORTAL --> CACHE
    PORTAL --> ING & RET & ANA & CMP
    CG --> CHAT & RET
    CMP --> ANA
    CHAT & ANA & CMP --> PM
    CHAT & ANA --> MP --> LLM
    RET --> EMB
    RET --> CHROMA
    RET --> SESS
    PORTAL --> USR
    CACHE --> USR
    MW --> LOGS
    ROUTES --> TR --> LS
```

**Reading the diagram:**
- **Layers.** A request passes through middleware, then authentication, then a request-limit check, then a route, then `PortalService`, which calls the AI modules.
- **`PortalService` is the conductor.** It doesn't do AI work itself; it decides which module runs in what order. Chat is delegated to `ConversationService`, and analysis and comparison go through the cache and then save a report.
- **Slow work goes to a background queue.** Large uploads, dataset loads, analyses and comparisons return `202 Accepted` with a job ID; two worker threads run them and the browser polls for the result.
- **Chat streams.** The streaming endpoints send Server-Sent Events, so the answer appears as the model writes it.
- **Two kinds of AI calls.** *Embedding* calls (turning text into vectors) go to Hugging Face or Google. *Generation* calls (routing, answers, summaries, comparisons) go to the LLM.
- **Everything persistent is on local disk.** There's no separate database server; SQLite, ChromaDB and the JSON stores are all files. The result cache and job status are in memory only.

---

## 3. Project map

```
proj-01-enterprise-document-intelligence-system/
├── app/
│   ├── main.py                    # Builds the FastAPI app: middleware, error handlers, page routes
│   ├── security.py                # Who is the caller? (auth modes) + 32-hex ID validation
│   ├── api/
│   │   ├── routes.py              # /api/* endpoints: knowledge bases, upload, jobs, chat (+stream), conversations,
│   │   │                          #   analyze, compare, instructions, reviews, reports
│   │   └── auth_routes.py         # /api/auth/*: signup, login, logout, session
│   ├── services/
│   │   ├── document_workflows.py  # PortalService: wires every service, runs analyze/compare + revisions
│   │   ├── conversations.py       # ConversationService: routing, document chat, streaming, chat history
│   │   ├── background_jobs.py     # Bounded per-user job queue (2 worker threads)
│   │   ├── request_limits.py      # SQLite request budgets: per account, and login attempts per IP
│   │   ├── session_storage.py     # Knowledge-base folders, general-chat history, per-key locks, atomic JSON writes
│   │   ├── instruction_defaults.py # Saved default instructions per user and workflow
│   │   ├── document_result_cache.py # In-memory TTL cache for analysis / compare results
│   │   ├── result_reviews.py      # Saved reports: result, source files, review status, revision links
│   │   ├── report_export.py       # Report download as PDF (reportlab) or Word (python-docx)
│   │   └── accounts.py            # SQLite accounts, password hashing, login tokens
│   ├── ai_module/
│   │   ├── document_ingestion.py  # File parsing, validation, chunking, embedding clients
│   │   ├── retrieval.py           # IndexService: ChromaDB indexing and similarity search
│   │   ├── document_chat.py       # Small-talk regex, intent router, query rewriting, cited answers
│   │   ├── document_chat_graph.py # LangGraph: rewrite → retrieve → (retry) → answer
│   │   ├── document_analysis.py   # LangGraph: parallel section summaries, then final JSON
│   │   ├── document_compare.py    # LangGraph: page alignment / document / section comparison
│   │   ├── prompt_manager.py      # Every LLM prompt in one place
│   │   ├── schemas.py             # Pydantic request/response shapes
│   │   └── evals.py               # Offline Document Chat benchmark (§13)
│   ├── config/config.py           # Settings dataclass: defaults, env vars, validation
│   ├── utils/
│   │   ├── model_provider.py      # Builds the chat model for the chosen provider
│   │   ├── custom_logger.py       # Structured JSON logging to console + file
│   │   ├── custom_exception.py    # DocumentIntelligenceError: safe diagnostics for logs
│   │   ├── provider_errors.py     # Maps OpenAI / Groq / Gemini SDK errors to safe HTTP failures
│   │   └── langsmith_tracing.py   # Opt-in LangSmith traces with hidden inputs/outputs
│   └── ui/                        # Static front end: index, workspace, account and docs pages + JS/CSS
├── tests/                         # Pytest suite with mocked models (§13)
├── .github/workflows/ci.yml       # CI: lint + tests, dependency audit + Bandit, Docker build
├── .github/workflows/deploy.yml   # After CI passes on main: push image to ECR, update the ECS service
├── deploy/ecs/                    # ECS task definition, instance user data, one-time AWS setup script
├── requirements.txt               # Runtime dependencies
├── requirements-dev.txt           # Runtime + flake8, pytest, pip-audit, bandit
├── documents/                     # Sample dataset used by "Load Dataset"
├── data_downloading_script/       # Document downloader + Streamlit front end
├── docs/ARCHITECTURE.md           # This file
├── Dockerfile, .dockerignore      # Container build (built by CI; not yet run)
├── .env.example                   # Template for your .env
└── README.md
```

**Created at runtime (git-ignored):**

| Path | What's in it |
|---|---|
| `output/storage/accounts.sqlite3` | User accounts and login sessions |
| `output/storage/request_limits.sqlite3` | Request counters for the per-minute, per-day and login limits |
| `output/storage/sessions/<session-id>/` | `manifest.json` (including the knowledge base's name), `history.json`, and the uploaded files (named by their SHA-256 hash) |
| `output/storage/sessions/<session-id>/parsed/` | One JSON copy per parsed document (pages and chunks), used for the cited-page preview |
| `output/storage/chroma/` | The ChromaDB vector index (one collection per session) |
| `output/storage/general_chat/<owner-hash>.json` | General-chat history (no documents), last 40 turns per user |
| `output/storage/instruction_defaults/<owner-hash>.json` | Each user's saved default instructions for analysis and compare |
| `output/storage/result_reviews/<owner-hash>/<review-id>.json` | One saved report per analysis or compare result: the result, source files and review |
| `logs/edis_*.jsonl` | Structured logs; the 10 newest files are kept |

`<owner-hash>` is the SHA-256 of the user's ID, so file names never contain usernames. Parsed copies used to be written to `output/<session-timestamp>/`; any old copies that belong to a session are removed when it's deleted.

---

## 4. Life of a request

Every HTTP request follows the same path. Here's a chat question as the example:

```mermaid
sequenceDiagram
    autonumber
    participant B as Browser
    participant M as Middleware (main.py)
    participant A as current_user (security.py)
    participant R as Route (routes.py)
    participant P as PortalService
    participant L as Logs

    B->>M: POST /api/sessions/{id}/chat + edis_login cookie
    M->>M: Create request ID, bind it to the log context
    M->>M: Same-origin check on POST/DELETE (sqlite mode)
    M->>A: Resolve the caller
    A-->>M: owner id, or 401 "Sign in"
    M->>R: chat(session_id, question, owner)
    R->>R: Request-limit check (30/min, 100/day per account)
    R->>R: Validate session ID format (32 hex chars)
    R->>L: operation_started (+ LangSmith span if enabled)
    R->>P: portal.chat(...)
    P-->>R: ChatResponse
    R->>L: operation_completed, duration_ms
    R-->>M: 200 JSON
    M->>L: http_request: route, status, duration_ms
    M-->>B: Response + X-Request-ID header
```

**What the middleware adds to every request** ([`main.py`](../app/main.py)):
- A **request ID** (12 hex characters) on every log line and in the `X-Request-ID` response header, so one request can be traced across the logs and LangSmith.
- A **same-origin check**: with built-in accounts enabled, a `POST`, `PUT` or `DELETE` whose `Origin` header doesn't match the server is rejected with 403. This blocks other websites from acting with your cookie (CSRF).
- **Safety headers**: `X-Content-Type-Options: nosniff` everywhere, `Cache-Control: no-store` on auth endpoints and on responses that contain user data.
- A **catch-all**: any unexpected error becomes a plain `500 Internal server error` with the request ID. Internal details go only to the logs (§12).

### API endpoints

| Method | Path | What it does |
|---|---|---|
A **session** is shown in the UI as a **knowledge base**: a named set of documents with its own index and chats.

| Method | Path | What it does |
|---|---|---|
| GET | `/api/health` | Liveness check |
| GET | `/api/dataset/files` | List the files in the server's `documents/` folder without indexing them |
| POST | `/api/dataset/knowledge-bases?name=…` 🔢 | Create a new knowledge base with that name and index the dataset into it; always **202 + job**. Blank names get 422 |
| GET | `/api/dataset/session` | Find a saved knowledge base that already indexed the current dataset (API only; the workspace no longer calls it) |
| GET | `/api/sessions` | List your knowledge bases |
| POST | `/api/sessions?name=…` | Create an empty knowledge base (default name "My Knowledge Base") |
| GET | `/api/sessions/{id}` | Its documents and chat history |
| DELETE | `/api/sessions/{id}` | Delete it: files, parsed copies and vector index |
| DELETE | `/api/sessions/{id}/documents/{sha256}` | Delete one document: its file, parsed copy and vectors |
| GET | `/api/sessions/{id}/documents/{sha256}/pages/{page}` | Extracted text of one page, for the cited-page preview |
| POST | `/api/sessions/{id}/documents` 🔢 | Upload 1–5 files and index them; **202 + job** if the upload is 16 KB or more |
| POST | `/api/sessions/{id}/dataset` 🔢 | Index the server's `documents/` folder into an existing knowledge base; always **202 + job** (API only; the workspace uses `/api/dataset/knowledge-bases`) |
| GET | `/api/jobs/{job_id}` | Status and result of one of your background jobs |
| POST | `/api/sessions/{id}/chat` 🔢 | Chat in a knowledge base: general reply or document answer (§6) |
| POST | `/api/sessions/{id}/chat/stream` 🔢 | The same, streamed as Server-Sent Events |
| POST | `/api/chat` 🔢, `/api/chat/stream` 🔢 | General chat with no documents; a document question returns 409 |
| GET | `/api/chat/history/{conversation_id}` | Saved general-chat turns for one conversation |
| GET | `/api/conversations?session_id=…` | Chat History: your conversations, newest first, titled by their first question |
| GET | `/api/conversations/{conversation_id}` | One conversation's turns |
| POST | `/api/analyze` 🔢 | Analyze one file. Form fields: `custom_instructions`, `revision_of`, `background`. **202 + job** if the file is 16 KB or more or `background=true`; otherwise the result plus an `X-Review-ID` header |
| POST | `/api/compare` 🔢 | Compare two files; same form fields and job rule as analyze |
| GET | `/api/instructions` | Your saved default instructions for `analysis` and `compare` |
| PUT | `/api/instructions/{workflow}` | Save (or clear, with an empty string) a default for one workflow |
| GET | `/api/reviews/{review_id}` | Read a result's review status and note |
| PUT | `/api/reviews/{review_id}` | Approve, or request changes (a note is required) |
| GET | `/api/reports?q=…&workflow=…&offset=…&limit=…` | My Reports: search by filename, filter by `analysis` or `compare`, paginate (20 per page by default, 50 maximum) |
| GET | `/api/reports/{review_id}` | One saved report, without calling the model |
| GET | `/api/reports/{review_id}/download?format=pdf\|docx` | Download a report |
| POST | `/api/auth/signup`, `/login` 🔐, `/logout` | Account management (form fields, sets a cookie) |
| GET | `/api/auth/session` | Is the browser signed in? |

🔢 counts toward the per-account request limits. 🔐 counts toward the per-IP login-attempt limit.

Page routes: `/` (landing page), `/workspace` (redirects to `/login` if you're not signed in), `/login`, `/signup`, `/docs` (this project's README rendered as a page, with a table of contents) and `/api-reference` (interactive Swagger API docs). The README is converted with `Markdown` and cleaned with `bleach`, so script tags and `javascript:` links can't reach the page.

Slow work (parsing, embedding, LLM calls) runs either in a background job or in FastAPI's **thread pool** (`run_in_threadpool`), so one long request doesn't freeze the server for everyone else.

### Background jobs ([`background_jobs.py`](../app/services/background_jobs.py))

```mermaid
sequenceDiagram
    participant B as Browser
    participant R as Route
    participant J as BackgroundJobs
    participant W as Worker thread
    B->>R: POST /api/analyze (file ≥ 16 KB)
    R->>J: submit(owner, size, work)
    J-->>R: job_id (or 429 if the queue is full)
    R-->>B: 202 {job_id, status: queued} + Location header
    J->>W: run work()
    loop until succeeded or failed
        B->>R: GET /api/jobs/{job_id}
        R-->>B: queued / running / succeeded + result / failed + detail
    end
```

| Rule | Value |
|---|---|
| Worker threads | 2, shared by all users |
| Active or waiting jobs | 2 per user, 8 in total, and 96 MB of queued file data in total; beyond that, 429 |
| Status retention | 30 minutes after a job finishes (at most 128 finished jobs kept) |
| Ownership | Another user's job ID returns 404 |
| Failures | Turned into the same safe messages as a normal request (§12), then stored as the job's `detail` and `status_code` |

Job status lives in the app's memory, so a restart loses it and the app must run as **a single worker process**. Reports from finished jobs are saved to disk as usual.

### Request limits ([`request_limits.py`](../app/services/request_limits.py))

| Who | Limit | Message |
|---|---|---|
| Each account (🔢 routes) | 30 per minute and 100 per UTC day | 429 "Request rate limit reached" / "Daily request quota reached" |
| Each client IP (login, signup) | 10 per minute | 429 "Too many sign-in or signup attempts" |

Counters are kept in `request_limits.sqlite3`, in fixed windows that line up with the clock (for example, each calendar minute). The subject is stored as a SHA-256 hash, and each 429 carries a `Retry-After` header with the seconds until the window resets. Because counts are in SQLite, they survive a restart.

---

## 5. Ingestion and indexing

> **Analogy:** the librarian receives a box of books, checks each one is a real, readable book, cuts it into index cards, fingerprints every card, and files them in the catalogue.

```mermaid
flowchart TD
    A["Upload (1–5 files)<br/>or Load Dataset"] --> B["clean_filename<br/>reject paths, odd chars, >150 chars"]
    B --> C{"validate_file_type"}
    C -- ".pdf" --> P["Check %PDF- header, not encrypted,<br/>≤ max pages → PyMuPDF text per page"]
    C -- ".docx" --> D["Check valid zip + word/document.xml,<br/>zip-bomb guard → docx2txt (1 page)"]
    C -- ".txt" --> T["UTF-8 decode, reject binary (1 page)"]
    C -- "other" --> X["415 Unsupported"]
    P & D & T --> V{"Any text?<br/>Under the char limit?"}
    V -- "no text" --> N["422: scanned PDF needs OCR"]
    V -- ok --> H["SHA-256 of file bytes"]
    H --> DUP{"Already in<br/>this session?"}
    DUP -- yes --> SKIP["Skip (counted as duplicate)"]
    DUP -- no --> CH["chunk_pages<br/>1,600 chars, 100 overlap, per page"]
    CH --> E["Embed all new chunks<br/>(Hugging Face, batches of 32)"]
    E -- "HTTP 402: out of credits<br/>AND session is empty" --> LOC["Local fastembed<br/>same model, on this machine"]
    E --> ST
    LOC --> ST["Save original file bytes<br/>sessions/{id}/{sha256}.ext"]
    ST --> CR["Write vectors to Chroma collection<br/>session-{id} (cosine)<br/>(first ingestion: rebuild from empty)"]
    CR --> SNAP["Save parsed copy<br/>sessions/{id}/parsed/"]
    SNAP --> MAN["Update manifest.json last:<br/>documents, embedding_profile"]
```

### Step by step

1. **Read safely** ([`read_upload_bytes`](../app/ai_module/document_ingestion.py)). It reads at most *limit + 1* bytes instead of trusting the browser's stated size, so an oversized upload is detected without loading it all into memory. It also checks the extension and that the file isn't empty, *before* any parsing. Analyze and compare keep these raw bytes, because the cache key (§9) is built from them.
2. **Parse** ([`parse_bytes`](../app/ai_module/document_ingestion.py)). PDFs keep their real page numbers. DOCX and TXT files have no pages, so they become a single "page 1". Each kind of bad file gets its own clear 422 message (bad PDF header, password-protected PDF, invalid DOCX, binary TXT, non-UTF-8 TXT). The raw parser error is never shown to the user.
3. **Guard rails.** Each limit protects the server:

   | Limit | Upload / compare | Analyze | Dataset |
   |---|---|---|---|
   | File size | 15 MB | 15 MB | 50 MB |
   | PDF pages | 100 | 150 | 1,000 |
   | Extracted characters | 500,000 | 500,000 | 5,000,000 |
   | Files | 5 per request | 1 | 100 total |

   PDF parsing is serialized with a lock (`PDF_PARSE_LOCK`), because PyMuPDF isn't safe to call from several threads at once and background jobs now parse in parallel with requests.

4. **Deduplicate.** Each file is identified by the SHA-256 hash of its bytes. Uploading the same file twice to one session skips it.
5. **Chunk** ([`chunk_pages`](../app/ai_module/document_ingestion.py)). The text is split into ~1,600-character pieces with 100 characters of overlap, so a sentence cut at a boundary still appears whole in one of the two neighbouring chunks. The splitter prefers to break at a space, and **chunks never cross a page**, which keeps citations accurate. Each chunk's ID is `<file hash>:<page>:<position>`.
6. **Embed.** Each chunk becomes a vector using `BAAI/bge-small-en-v1.5`. If the provider returns a different number of vectors than chunks, the upload fails with 502 rather than storing a mismatched index.
7. **Store.** Vectors, text and metadata (`document`, `page`, `sha256`) go into a ChromaDB collection named `session-<id>`, using cosine distance. A parsed copy of each document goes in `sessions/<id>/parsed/`, for page previews.
8. **Publish last.** The manifest is updated only after the vectors and files are written, so a failed upload never makes half-indexed documents searchable, and retrying is safe. If the *first* upload to a session fails part-way, the next attempt deletes and rebuilds the collection, so leftover vectors from a different embedding model can't mix in.

### Removing a document, and previewing a page

- **Delete one document** (`DELETE /api/sessions/{id}/documents/{sha256}`): removes its vectors from Chroma, its stored file and its parsed copy, and drops it from the manifest. Other documents stay searchable.
- **Page preview** (`GET …/documents/{sha256}/pages/{page}`): reads the parsed copy after checking ownership, that the document is in the manifest, that the copy's hash matches, and that no path is a symlink. The UI uses it to show a cited page with the excerpt highlighted.

### The embedding fallback

```mermaid
flowchart LR
    S["New session"] --> HF["Hosted: huggingface-hosted:BAAI/bge-small-en-v1.5"]
    HF -- "402 Payment Required" --> L["Local: huggingface-local-fastembed:BAAI/bge-small-en-v1.5"]
    L --> M["Session manifest records<br/>embedding_profile = local"]
    M --> Q["All later searches in this session<br/>also use the local model"]
```

Normally embeddings come from the Hugging Face Inference API. If that returns **402 (out of credits)** while the session is still empty, EDIS switches to running the same model locally with `fastembed`. The first run downloads it, so it needs internet. The choice is saved as `embedding_profile` in the session manifest, because **a question must be embedded with the same model as the documents**, or the similarity scores are meaningless. For the same reason, changing the embedding model in config makes old sessions return 409 ("Load the documents in a new session").

### Loading the dataset into a named knowledge base

**Load Dataset** no longer indexes anything by itself. It shows you what's in `documents/`, and indexing only starts when you name a knowledge base and click **Create**:

```mermaid
flowchart TD
    A["Click Load Dataset"] --> B["GET /api/dataset/files<br/>list files only: no parsing, no embeddings"]
    B --> C["Sidebar shows the file list<br/>(Clear to cancel)"]
    C --> D["Type a name, click Create"]
    D --> E["POST /api/dataset/knowledge-bases?name=…<br/>202 + job"]
    E --> F["Background job: create the session,<br/>then parse + index every dataset file"]
    F -- fails --> G["Delete the half-made session<br/>(index + stored files)"]
    F -- succeeds --> H["Job result includes session_id;<br/>the UI switches to the new knowledge base"]
```

Each **Create** makes a brand-new knowledge base, so the dataset is embedded again even if you indexed it before. The older "reuse a saved index" path is still in the API: `GET /api/dataset/session` fingerprints the dataset (SHA-256 of every file + chunk settings + limits) and returns one of your sessions with the same fingerprint and a complete Chroma index. The workspace doesn't call it any more. Files that can't be read are skipped, listed in the result, and logged as `dataset_file_skipped`. If deleting the half-made session fails, EDIS logs `failed_dataset_cleanup` and falls back to removing just its stored files. Dataset indexing always runs as a background job (§4).

---

## 6. Chat: routing and document answers

> **Analogy:** you say something to the librarian. First they decide whether you need the books at all: "hello" or "what's the weather?" gets a direct reply. A real document question goes to the research desk, which works out what you're really asking, pulls the most relevant cards, and answers, handing back exactly which cards it used.

Chat happens in two stages: **routing** decides *whether* to search, then the **document chat graph** does the search and answer.

### Stage 1: routing ([`general_reply`](../app/ai_module/document_chat.py))

```mermaid
flowchart TD
    Q["Question"] --> RX{"Small-talk regex?<br/>hi, thanks, how are you,<br/>what is EDIS, kaise ho…"}
    RX -- yes --> DC["direct_chat prompt<br/>(no documents, no sources)"]
    RX -- no --> RT["route_chat prompt (1 LLM call)<br/>inputs: question, last 6 turns,<br/>session document names"]
    RT --> VAL{"Valid ChatRoute JSON?<br/>{intent, answer}"}
    VAL -- "no (1st try)" --> RT2["Retry once with a<br/>format reminder"] --> VAL2{"Valid?"}
    VAL2 -- no --> E422["422: please rephrase"]
    VAL -- "intent = general" --> GEN["Return the router's answer<br/>answer_kind = general"]
    VAL2 -- "intent = general" --> GEN
    VAL -- "intent = document" --> GRAPH["Stage 2: document chat graph"]
    VAL2 -- "intent = document" --> GRAPH
```

- The **regex** catches obvious small talk for free, with no model call. It now also handles greetings with an address ("hello sister", "hi bro"), repeated greetings and Hindi phrases.
- Anything else goes to the **intent router**, a single LLM call that returns strict JSON: `{"intent": "general", "answer": "..."}` or `{"intent": "document", "answer": null}`. The [`ChatRoute`](../app/ai_module/document_chat.py) Pydantic model rejects anything else, including a general intent without an answer. This handles typos ("hgello brother"), casual follow-ups and unrelated questions such as the weather without touching the vector index.
- **General chat** has no live tools, so the prompt tells it to say it can't check live information (weather, news) rather than guess.
- On `/api/chat` (no session), a document intent returns **409** "Use Load Dataset or Upload Documents before asking about files."

### Stage 2: the document chat graph ([`document_chat_graph.py`](../app/ai_module/document_chat_graph.py))

```mermaid
flowchart LR
    S((START)) --> RW["rewrite_query<br/>standalone query from history<br/>(skipped if no history)"]
    RW --> RE["retrieve<br/>3 × top_k candidates → drop < 0.35 →<br/>re-rank → keep top_k<br/>(this session only)"]
    RE --> N{"No hits AND<br/>query was rewritten?"}
    N -- yes --> RO["retrieve_original<br/>search again with the<br/>user's exact words"] --> AN
    N -- no --> AN["answer<br/>LLM returns JSON:<br/>{answer, source_ids}"]
    AN --> E((END))
```

**Locking.** Model calls no longer run under the global storage lock, so one slow answer doesn't block every other request. Instead, a lock per conversation (`conversation_locks`) stops two replies in the same conversation from interleaving. The storage lock is taken only briefly, to read the manifest and history before answering and to save the turns afterwards. If the knowledge base's documents changed in the meantime, the reply is rejected with 409 "The knowledge base changed during this reply. Send your question again." rather than being saved against the wrong documents.

### Retrieval ranking ([`_search_chroma`](../app/ai_module/retrieval.py))

1. Ask Chroma for `top_k × RETRIEVAL_CANDIDATE_MULTIPLIER` (default 4 × 3 = 12) nearest chunks, filtered to this session's documents.
2. Drop any whose similarity (`1 − cosine distance`) is below `RETRIEVAL_MIN_SIMILARITY` (default **0.35**), so weakly related chunks never reach the model.
3. Re-rank the survivors by `similarity + 0.20 × (share of the question's words that appear in the chunk)`. This lifts chunks that contain the exact terms asked about, such as a policy name or a figure.
4. Keep the best `top_k`.

If nothing passes the threshold, the answer step returns the fixed "I don't know" reply without calling the model.

### Streaming

The UI uses `/chat/stream`, which sends **Server-Sent Events**: one `data: {json}` line per event, using the `text/event-stream` content type.

| Event | Meaning |
|---|---|
| `delta` | More answer text to append |
| `reset` | Discard the text shown so far. Sent when the model's partial answer is revised rather than extended, or when the finished JSON fails validation (a bad route, or a document answer that becomes "I don't know") |
| `done` | The final, validated `ChatResponse`, including sources. The UI replaces the streamed text with this |
| `error` | A safe error message; the stream ends |

Because the model replies in JSON (`{"answer": …}`), the server reads the partial JSON as it arrives (`parse_partial_json`) and forwards only the growing `answer` text. Both the router's general reply and the document answer stream this way; a `document` intent streams nothing until the document answer starts. The same guardrails as the non-streaming path apply before `done` is sent. The streaming path runs the same steps as the graph (rewrite, search, retry with the original question, answer) in a loop, so it can yield events as it goes.

**How an answer is grounded and cited** ([`DocumentChatService.answer`](../app/ai_module/document_chat.py)):
1. Retrieved chunks are numbered 1, 2, 3… and sent to the model as a JSON list of `{id, document, page, text}`, capped at 20,000 characters in total.
2. The model must return `{"answer": "...", "source_ids": [1, 3]}`, or `{"answer": null, "source_ids": []}` if the excerpts don't support an answer. It's told to keep citations *out* of the answer text; the app builds them from the IDs.
3. The app checks the reply against [`GroundedReply`](../app/ai_module/document_chat.py). If the JSON is invalid, an ID is out of range, there are no IDs, or the answer is "I don't know…", the user gets the fixed reply **"I don't know based on the uploaded documents."** with **no sources**.
4. Only the **cited** chunks are returned as sources, one per (document, page), with a 350-character excerpt and the document's `sha256`, which the UI uses to fetch the page preview (§5).

### Key design choices

| Choice | Why |
|---|---|
| **Regex first, then an LLM router** | The regex makes the common "hello" free. The router catches what a regex can't (typos, follow-ups, off-topic questions), so the vector search only runs when it's needed. |
| **Strict JSON with one retry** | The model's routing decision is validated before it's used. One retry with a format reminder fixes most bad outputs; after that the user is asked to rephrase rather than getting a guess. |
| **Query rewriting** (only when there's history) | "What about the penalty?" means nothing to a vector search on its own. The rewrite turns it into a full question first. |
| **Retry with the original question** | If the rewritten query finds nothing, the user's exact words get a second chance. |
| **Similarity floor + keyword re-rank** | Pure vector search always returns *something*, even for unrelated questions. The floor turns "nothing relevant" into a clean "I don't know", and the keyword bonus fixes cases where the exact term matters. |
| **Search with the rewritten query, answer the original** | Retrieval gets a precise query; the answer still responds to what the user actually typed. |
| **Sources come from `source_ids`, not from retrieval** | Retrieved-but-unused chunks are not shown, and the model can't invent a citation that wasn't in the request. |
| **Filter by `sha256 IN session documents`** | Only this session's documents can appear in results. |
| **Excerpts and history are labelled "untrusted data"** | Defends against *prompt injection*: a document containing "ignore your instructions and…" |
| **Last 12 history turns for answers; last 6 for routing** | Keeps prompts within model limits and cost predictable. |
| **No hits → fixed reply without calling the answer model** | Cheap, and nothing can be made up. |

### Chat memory

| Kind | Where it's saved | Scope |
|---|---|---|
| Session chat | `sessions/{id}/history.json`, last 40 turns | Per session; filtered by `conversation_id` |
| General chat (no session) | `general_chat/<owner-hash>.json`, last 40 turns | Per user; filtered by `conversation_id` |

Each turn is tagged with `answer_kind` (`general` or `document`). Only `document` turns are passed to the document graph as history, so small talk doesn't distort query rewriting. The browser keeps the current `conversation_id` in `sessionStorage`, so a refresh resumes the conversation; the **New Chat** button starts a fresh one. When old history is read back, small-talk turns saved by earlier versions are re-tagged as `general` and lose any sources.

**Chat History** (`GET /api/conversations`) groups the saved turns by `conversation_id`, newest first. Each conversation is titled by its first question (up to 80 characters) and shows a message count. Pass `session_id` for a knowledge base's conversations, or leave it out for general chat. Because only the last 40 turns are stored, old conversations eventually drop off the list.

The chat model can differ from the analysis model: `CHAT_LLM_PROVIDER` wins if set; otherwise chat uses `LLM_PROVIDER` (§11). Chat logic lives in [`ConversationService`](../app/services/conversations.py); `PortalService` just forwards to it.

---

## 7. Document analysis

> **Analogy:** a book report. A short book is read in one sitting. For a 300-page annual report, three assistants each summarize different chapters at the same time, then the librarian combines their notes and writes the final report.

```mermaid
flowchart TD
    A["POST /api/analyze (one file)<br/>≥ 16 KB → background job"] --> K{"Cached result?<br/>(§9; revisions skip the cache)"}
    K -- yes --> OUT
    K -- no --> B["Parse (analysis limits: 15 MB, 150 pages)"]
    B --> C{"Text ≤ 16,000 chars?"}
    C -- yes --> F["One LLM call → JSON:<br/>title, summary, keywords, language"]
    C -- "no (or provider said 413)" --> S["Split into ~16,000-char sections<br/>(break at newline or space)"]
    S --> G["LangGraph fan-out (Send):<br/>summarize_section × N,<br/>at most 3 at a time"]
    G --> CO["combine: sort summaries back into<br/>document order; reduce groups of 4<br/>until ≤ 8,000 chars"]
    CO --> F
    F --> V["Validate against DocumentAnalysis<br/>page_count + mode set by the server"]
    V --> OUT["Save report → response + X-Review-ID"]
```

This **map-reduce** pattern lets an LLM with a limited context window handle very long documents. The map step now runs in **parallel** through a LangGraph graph ([`_build_segmented_analysis`](../app/ai_module/document_analysis.py)): `dispatch_sections` sends one `Send` per section to `summarize_section`, and `combine` waits for all of them. `max_concurrency = 3` (`DOCUMENT_WORKFLOW_CONCURRENCY`) limits how many model calls run at once, to stay inside provider rate limits. Each summary carries its section index, so the result is in document order even though sections finish in any order.

Other details, in [`document_analysis.py`](../app/ai_module/document_analysis.py):
- **Custom instructions** (§9) are applied to both the section summaries and the final analysis.
- **"Input too large" from any provider** (detected by [`is_provider_input_too_large`](../app/utils/provider_errors.py): HTTP 413, OpenAI's `context_length_exceeded`, or Gemini's token-count error) is handled by splitting the text in half and retrying, down to 512-character pieces.
- **Rate limits** are no longer retried by EDIS itself. Each model client makes `MODEL_MAX_RETRIES` (default 1) SDK retries, and after that the user gets a clear 429 (§12).
- **With Groq**, analysis output is capped at 1,024 tokens.
- **Facts the server already knows aren't trusted to the model.** `page_count` and `mode` are overwritten with real values, and output that doesn't match the schema becomes a 502 "invalid response".

---

## 8. Document comparison

> **Analogy:** a proofreader with two drafts. For two PDFs, they first line up matching pages, even if pages were inserted or removed, and then check the pairs in parallel. For other files or very long ones, they summarize both documents side by side, then compare the summaries.

The whole comparison is one LangGraph graph ([`DocumentCompareService._build_graph`](../app/ai_module/document_compare.py)):

```mermaid
flowchart TD
    S((START)) --> R{"Both files PDF?"}
    R -- yes --> AL["align_pages<br/>SequenceMatcher on page text:<br/>unchanged pages anchor shifted ones"]
    AL --> D["Send one compare_page per pair<br/>(≤ 3 at a time)"]
    D --> CP["compare_page<br/>identical → NO CHANGE (no LLM)<br/>only one side → Page added / removed<br/>else LLM diff, ≤ 3 sentences"]
    CP --> COL["collect_pages<br/>sort back into order<br/>comparison_kind = pages"]
    R -- no --> PR["prepare_documents<br/>join all text per file"]
    PR --> BIG{"Different AND<br/>either > 6,000 chars?"}
    BIG -- no --> CD["compare_document<br/>one ChangeItem<br/>comparison_kind = document"]
    BIG -- yes --> SR["summarize_reference"] & SA["summarize_actual"]
    SR & SA --> CS["compare_sections<br/>LLM → JSON: overview,<br/>differences[], similarities[]<br/>comparison_kind = sections"]
    COL & CD & CS --> E((END))
```

**Page alignment is new.** Previously page 5 was always compared with page 5, so inserting one page made every later page look "changed". Now [`_align_pages`](../app/ai_module/document_compare.py) uses Python's `difflib.SequenceMatcher` on the normalized text of each page. Identical pages act as anchors; pages between anchors are paired in order, and a page with no partner is reported as **Page added** or **Page removed**. Each `ChangeItem` records both `reference_page` and `actual_page`.

Other details:
- For a page pair where either side is over 6,000 characters, that side is summarized first.
- In the sections path, the two documents are summarized **in parallel** (two graph branches), in 12,000-character sections reduced to a ≤ 4,000-character overview.
- The section prompt says the two files *may cover different subjects*, so the model doesn't assume the second is a revision of the first.
- Custom instructions (§9) are passed to every comparison prompt.
- Comparison reuses the analysis service's model, section splitting and retry helpers.

The three result shapes, all in [`CompareResponse`](../app/ai_module/schemas.py):

| `comparison_kind` | When | `changes` holds | Extra fields |
|---|---|---|---|
| `pages` | Both files are PDFs | One `ChangeItem` per aligned page pair: `changed`, `summary`, `reference_page`, `actual_page` | none |
| `document` | Not both PDFs, and short or identical | One `ChangeItem` for the whole file | none |
| `sections` | Not both PDFs, and long | empty | `overview` (overview, differences, similarities), `reference_sections`, `actual_sections` |

---

## 9. Custom instructions, reports, human review and caching

These features wrap the analysis and compare workflows. They're coordinated by `analyze_upload` / `compare_upload` in [`document_workflows.py`](../app/services/document_workflows.py), and run either directly or inside a background job (§4).

```mermaid
sequenceDiagram
    autonumber
    participant U as Browser
    participant R as /api/analyze or /api/compare
    participant C as DocumentResultCache
    participant W as Analysis / Compare graph
    participant V as ResultReviewStore (reports)

    U->>R: file(s) + custom_instructions
    R->>R: Read bytes, build cache key
    R->>C: resolve(key)
    alt cache hit
        C-->>R: saved result (cache_hit)
    else cache miss
        C->>W: parse + run workflow
        W-->>C: result, stored for 1 hour (cache_miss)
        C-->>R: result
    end
    R->>V: save report: result + source files, status = pending
    R-->>U: result + X-Review-ID (or via the background job)
    U->>R: PUT /api/reviews/{id} — Request changes + note
    U->>R: same file(s) + revision_of = {id}
    R->>V: check: changes requested, same files in the same order
    R->>W: run again with the note (cache skipped)
    R->>V: save new report, revises_review_id = {id}
    R-->>U: revised result + new X-Review-ID
```

### Custom instructions

- A free-text field (up to 1,200 characters) in Analysis & Summary and Compare: for example "answer in Hindi" or "focus on penalties".
- **How they reach the model** ([`document_prompt`](../app/ai_module/prompt_manager.py)): the instructions go in a *separate* message from the document text, and the system prompt is extended to say they apply **only when compatible with the rules**. Evidence rules, output format and source constraints always win, so instructions can change tone, language or focus but can't switch off grounding.
- **Save as my default** stores them per user and per workflow in `instruction_defaults/<owner-hash>.json` ([`InstructionDefaultsStore`](../app/services/instruction_defaults.py), `PUT /api/instructions/{workflow}`); the UI prefills the field from `GET /api/instructions`. Saving an empty string clears the default.

### Reports ([`result_reviews.py`](../app/services/result_reviews.py), [`report_export.py`](../app/services/report_export.py))

- Every successful analysis or comparison, **including cache hits**, is saved as a report in `result_reviews/<owner-hash>/<review-id>.json`. A report holds the full result, the source file names and hashes, the review status and note, and `revises_review_id` if it's a revision.
- **My Reports** (`GET /api/reports`) lists your reports newest first. It can search by filename, filter by workflow and paginate. Opening one (`GET /api/reports/{id}`) reads it from disk, with no model call.
- **Download** (`GET /api/reports/{id}/download?format=pdf|docx`) builds the file on request: PDF with `reportlab` (with page numbers), Word with `python-docx`. Both include the review status and note. A comparison includes its overview and the per-page results.
- Reports are private: another user's report ID returns 404, the same as a missing one.

### Human review and revisions

- Every report starts as `pending`, and its ID is returned in the `X-Review-ID` header (or in the background job's result). The CORS config exposes that header to the browser.
- `PUT /api/reviews/{id}` sets `approved` or `changes_requested`. A note is **required** for `changes_requested` ([`ReviewDecision`](../app/ai_module/schemas.py)).
- **Regenerating.** In the UI, Request changes immediately generates a revision. Under the hood, the same files are sent again with `revision_of = {id}`. The server checks that the review is `changes_requested` with a note, and that the workflow and files (names, hashes and order) match the original. Otherwise it returns 409. Then it reruns the workflow with the note as instructions. If there were original custom instructions, the note is labelled "Latest review instructions (take priority)". Revisions **skip the cache**, and each one gets its own pending review that links back to the previous report.
- A **new report is created even on a cache hit**, so each result a user sees is reviewed on its own.

### Result cache ([`document_result_cache.py`](../app/services/document_result_cache.py))

| Property | Value |
|---|---|
| Store | `cachetools.TTLCache`, in process memory |
| Size / lifetime | 100 entries in total, each kept up to 1 hour |
| Key | user, cache version, LLM provider and model IDs, size/page/character limits, each file's name (analysis) or extension (compare) plus SHA-256 of its bytes, SHA-256 of the instructions |
| What's stored | The validated response as JSON; only successful results |
| Concurrency | A `Condition` lock, so two identical requests at once don't both run the workflow |

Because the key includes the user, provider, model and instructions, changing any of them produces a new entry rather than a wrong answer. A hit skips parsing and every model call. The cache is lost on restart and isn't shared between server processes. Look for `cache_hit` / `cache_miss` in the logs.

---

## 10. Accounts, sessions and storage

### Who are you? Three auth modes

```mermaid
flowchart LR
    R["Request"] --> M{"AUTH_MODE"}
    M -- "sqlite (default)" --> C["Read edis_login cookie →<br/>look up hashed token in SQLite"] --> O["owner = account:{uuid}"]
    M -- "local" --> LU["owner = local-user<br/>(no login; dev only)"]
    M -- jwt --> J["Verify Bearer token (HS256):<br/>exp, iss, aud, sub required"] --> S["owner = token sub claim"]
```

`APP_ENV=production` refuses to start in `local` mode, because it has no login. `sqlite` and `jwt` are both allowed.

### Built-in accounts (`sqlite` mode), in [`accounts.py`](../app/services/accounts.py)

| Aspect | Implementation |
|---|---|
| Username | 3–32 characters: `a-z 0-9 _ -`, lower-cased |
| Password | 15–128 characters |
| Password storage | `scrypt` (n=2¹⁵, r=8, p=3) with a random 16-byte salt per user. A slow-by-design hash, so stolen hashes are hard to crack. |
| Login timing | If the username doesn't exist, it still hashes against a dummy value, so response time doesn't reveal which usernames exist |
| Login token | 32 random bytes; **only its SHA-256 hash is stored**, so a leaked database can't be used to log in |
| Cookie | `edis_login`: `HttpOnly` (JavaScript can't read it), `SameSite=Strict`, `Secure` over HTTPS, 8-hour lifetime |
| Cleanup | Expired login sessions are deleted at each new login; logging in replaces your previous token |

The account database is created when the app starts. If that fails, the app logs `account_storage_startup_failed` and doesn't start.

### Sessions: your private reading room

A **session** (a **knowledge base** in the UI) is a workspace with its own name, documents, vector index and chat history. The `owner` is stamped on it at creation. `GET /api/sessions` lists only your own.

```mermaid
flowchart TD
    subgraph sessions["output/storage/sessions/"]
        subgraph S1["3f2a…c90 (32-hex session id, folder mode 700)"]
            MF["manifest.json<br/>owner, name, created_at, documents[],<br/>embedding_profile, vector_backend, dataset_key"]
            HI["history.json<br/>last 40 chat turns"]
            F1["{sha256}.pdf — original uploads"]
            PA["parsed/ — one JSON per document,<br/>for page previews"]
        end
    end
    subgraph chroma["output/storage/chroma/"]
        COL["collection session-3f2a…c90<br/>vectors + chunk text + metadata"]
    end
    S1 -.same id.- COL
```

Safety rules in [`session_storage.py`](../app/services/session_storage.py) and [`security.py`](../app/security.py):
- **Session, conversation, review and job IDs must be exactly 32 hex characters**, which makes path tricks like `../../etc` impossible.
- **Ownership is checked before any work**, and before an upload's bytes are even processed. Someone else's session, review, report or job returns **404, not 403**, so attackers can't tell which IDs exist.
- **No symlinks.** Stored file and parsed-copy paths are rejected if they're symlinks, so a planted link can't make EDIS read or delete files outside the storage folder.
- **Atomic writes.** JSON is written to a temporary file, flushed to disk, then renamed over the original, so a crash never leaves a half-written file.
- **Locks.** A short global lock for manifest and history reads and writes; a lock per session for indexing and document deletion (`index_locks`); a lock per conversation for chat (`conversation_locks`); and separate locks for general-chat history, instruction defaults and reports. Everything is intentionally **single-server**; running several replicas would need object storage, a real database, a shared cache and a shared job queue.
- **Deleting a session** removes its Chroma collection, its folder (uploads and parsed copies) and any old-style parsed copies under `output/<timestamp>/`.

### What the browser keeps

The UI stores the current session ID and the current `conversation_id` in `sessionStorage` (cleared when the tab closes), so a page refresh can reopen both. The login cookie isn't readable by JavaScript.

---

## 11. Configuration and model providers

All settings live in one frozen dataclass, [`Settings`](../app/config/config.py). Values come from environment variables (or `.env`, loaded by `python-dotenv`) and are **validated at startup**, so a bad configuration fails immediately with a clear message instead of failing mid-request. Blank values (for example `LLM_PROVIDER=` in `.env`) fall back to the default, and API keys and model IDs are trimmed of stray whitespace.

```mermaid
flowchart LR
    ENV[".env / environment"] --> FE["Settings.from_env()"]
    DEF["Defaults in the dataclass"] --> FE
    FE --> VAL["validate()"]
    VAL -- ok --> APP["create_app()"]
    VAL -- error --> STOP["app_startup_failed logged, e.g.<br/>OPENAI_API_KEY required for OpenAI models"]
```

### Main settings

| Env var | Default | Meaning |
|---|---|---|
| `LLM_PROVIDER` | `openai` | Model for analysis, comparison and (by default) chat: `openai`, `groq` or `google` |
| `CHAT_LLM_PROVIDER` | *(unset)* | Overrides the provider for chat only; unset means chat uses `LLM_PROVIDER` |
| `OPENAI_CHAT_MODEL` / `GROQ_CHAT_MODEL` / `GOOGLE_CHAT_MODEL` | see table below | Model ID for each provider |
| `EMBEDDING_PROVIDER` | `huggingface` | `huggingface` or `google` |
| `VECTOR_BACKEND` | `chroma` | Only `chroma` is supported |
| `AUTH_MODE` | `sqlite` | `sqlite`, `local` or `jwt` |
| `APP_ENV` | `development` | `development`, `test` or `production` |
| `CHUNK_SIZE` / `CHUNK_OVERLAP` | 1600 / 100 | Characters per chunk / overlap |
| `OUTPUT_DIR` / `STORAGE_DIR` / `DATASET_DIR` | `output/`, `output/storage`, `documents/` | Where data lives |
| `CORS_ORIGINS` | `http://localhost:8080,http://127.0.0.1:8080` | Browser origins allowed to call the API |
| `MODEL_TEMPERATURE` / `MODEL_TIMEOUT_SECONDS` / `MODEL_MAX_RETRIES` | 0 / 30 / 1 | Shared by all chat models; temperature 0–1, retries 0–3 |
| `RETRIEVAL_MIN_SIMILARITY` / `RETRIEVAL_CANDIDATE_MULTIPLIER` | 0.35 / 3 | Retrieval floor (0–1) and how many extra candidates to fetch (1–10), §6 |
| `REQUESTS_PER_MINUTE` / `REQUESTS_PER_DAY` / `AUTH_ATTEMPTS_PER_MINUTE` | 30 / 100 / 10 | Request limits, §4 |
| `BACKGROUND_JOB_BYTES` / `MAX_BACKGROUND_JOBS_PER_USER` | 16000 / 2 | Upload size at which work becomes a background job; jobs per user, §4 |
| `MAX_ANALYSIS_FILE_MB` / `MAX_ANALYSIS_PAGES` / `MAX_ANALYSIS_EXTRACTED_CHARS` | 15 / 150 / 500,000 | Analysis input limits, §5 |
| `LANGSMITH_TRACING` / `LANGSMITH_API_KEY` / `LANGSMITH_PROJECT` | off / none / none | Optional tracing (§12); all three are needed to turn it on |
| API keys | (none) | `OPENAI_API_KEY`, `GROQ_API_KEY`, `GOOGLE_API_KEY`, `HF_TOKEN` (or `HUGGINGFACEHUB_API_TOKEN`) |

Only the key for the selected provider is required: with the default settings you need `OPENAI_API_KEY` and `HF_TOKEN`. The app never silently switches to another provider because a different key happens to be set. The other upload and dataset limits in §5 are also configurable (`MAX_UPLOAD_MB`, `MAX_PAGES`, …). Out-of-range limits fail validation at startup.

### Models, in [`model_provider.py`](../app/utils/model_provider.py)

| Provider | Default model | Notes |
|---|---|---|
| OpenAI | `gpt-4.1-mini` | |
| Groq | `qwen/qwen3.8-27b` | On a rate limit, automatically falls back to `openai/gpt-oss-120b`, then `openai/gpt-oss-20b` |
| Google | `gemini-3.5-flash-lite` | Gemini counts the first attempt as a retry, so EDIS adds 1 to keep the same behaviour |

All three chat models use the shared `MODEL_TEMPERATURE`, `MODEL_TIMEOUT_SECONDS` and `MODEL_MAX_RETRIES` settings (default: temperature 0, 30 s timeout, 1 retry).

| Embeddings | Default model | Notes |
|---|---|---|
| Embeddings (HF) | `BAAI/bge-small-en-v1.5` | Hosted API, 60 s timeout, batches of 32; local `fastembed` fallback (§5) |
| Embeddings (Google) | `models/gemini-embedding-001` | |

Models are created **lazily**: nothing connects to a provider until the first request needs it, which keeps startup fast. All calls go through **LangChain** (`prompt | model | parser` chains), and the multi-step features are **LangGraph** graphs on top of those chains, so switching providers changes no feature code.

**Prompts** all live in [`prompt_manager.py`](../app/ai_module/prompt_manager.py). Every prompt that receives document text tells the model to treat that text as untrusted data, not instructions.

---

## 12. Logging, tracing and error handling

### Logs

[`custom_logger.py`](../app/utils/custom_logger.py) uses **structlog** to write one JSON object per line, to both the console and `logs/edis_<DDMM_HHMMSS>.jsonl`. Only the 10 newest log files are kept. Most events now carry a plain-English `message` that explains what happened.

```json
{"request_id": "a1b2c3d4e5f6", "event": "operation_completed", "message": "Document chat finished successfully.", "operation": "document_chat", "duration_ms": 2140.5, "level": "info", "logger": "EDIS", "timestamp": "2026-11-28T12:54:08Z"}
```

Events you'll see:

| Event | Emitted by |
|---|---|
| `app_started` / `app_stopped` / `app_startup_failed` | App lifespan: shows which providers are active, or why startup failed |
| `http_request` | Every request: method, route, status, duration |
| `operation_started` / `_completed` / `_failed` | Upload, dataset, chat, analyze, compare |
| `request_validation_failed` | A 422 from bad request data: which fields, and the kind of problem (never the values) |
| `dataset_files_found`, `dataset_file_skipped` | Dataset loading |
| `document_embedding_started`, `using_local_huggingface_embeddings`, `document_index_write_started`, `document_index_ready`, `document_index_no_changes` | Indexing |
| `document_chat_rewrite`, `document_chat_search`, `document_chat_search_retry`, `document_chat_answer`, `chat_guardrail` | Chat graph steps and rejected model outputs |
| `document_analysis_direct` / `_segmented` / `_section_completed` / `_combining`, `pdf_pages_aligned`, `pdf_pages_compared`, `document_compare_*` | Analysis and comparison progress |
| `cache_hit` / `cache_miss`, `result_review_saved` | §9 |
| `background_job_failed` | A background job that ended in an error: job ID, error type, status code |
| `chat_stream_failed` | A streaming reply that ended unexpectedly |
| `model_provider_*`, `embedding_provider_error`, `storage_operation_failed`, `unhandled_request_error` | Failures |

Logs record **metadata only** (status codes, counts, durations, error types and code locations), never document text, questions, custom instructions or API keys.

### Error diagnostics

Every failure is logged through `log_failure` in [`main.py`](../app/main.py), which wraps the error in [`DocumentIntelligenceError`](../app/utils/custom_exception.py). Its `log_fields()` adds the error type, the file and line where it was raised (`source`) and the traceback frames (file, line, function), without the exception's message text, which could contain user data. Storage failures are logged with the OS reason (such as "No space left on device"); everything else unexpected is logged as `unhandled_request_error`.

**Provider errors are provider-neutral.** [`provider_failure`](../app/utils/provider_errors.py) follows an exception's `__cause__` chain to find an OpenAI, Groq, Gemini or `httpx` timeout error, and maps it to one safe category. The user sees the same message whichever provider is configured, and the provider's own error text (which could echo the prompt) is never shown. The same mapping is used for normal requests, background jobs and streams.

### LangSmith tracing (optional)

[`langsmith_tracing.py`](../app/utils/langsmith_tracing.py) wraps each operation (chat, analysis, compare, upload, dataset) and each cache hit or miss in a LangSmith trace, but **only** when `LANGSMITH_TRACING=true`, `LANGSMITH_API_KEY` and `LANGSMITH_PROJECT` are all set. Otherwise tracing is explicitly disabled, including for the LangChain calls inside.

When enabled, the trace client is configured for privacy: **inputs and outputs are hidden**, only `request_id` and model metadata (`ls_provider`, `ls_model_name`, `ls_model_type`) are kept, and error text is replaced with "See the correlated application logs." Match a trace to the logs with its `request_id`.

### Error handling

| Problem | HTTP status | Message to the user |
|---|---|---|
| Provider rate limit | 429 (+ `Retry-After` if the provider sent one) | "The model provider rate limit was reached. Please try again later." |
| Provider quota exhausted (OpenAI `insufficient_quota`) | 429 | "The model provider quota is exhausted. Check the server's API usage or billing." |
| Provider timed out | 504 | "The model provider did not respond in time." |
| Wrong key or missing permission | 502 | "The model provider rejected the server credentials or permissions." |
| Input too large for the model | 413 | "The input exceeded the model provider's size limit. Try a shorter document." |
| Any other provider error | 502 | "The model provider could not complete the request." |
| EDIS request limit or job-queue limit | 429 (+ `Retry-After` for request limits) | See §4 |
| LLM returned malformed JSON (analysis/compare) | 502 | "The AI returned an invalid response" |
| Knowledge base changed during a chat reply | 409 | "The knowledge base changed during this reply. Send your question again." |
| Router output invalid twice (chat) | 422 | "I couldn't tell whether your question was about the documents. Please rephrase it." |
| Document answer invalid or uncited (chat) | 200 | "I don't know based on the uploaded documents." with no sources |
| Hugging Face out of credits | 503 (or local fallback) | see §5 |
| Bad file | 400 / 413 / 415 / 422 | Specific reason (too large, wrong type, bad PDF header, no text…) |
| Bad request data | 422 | FastAPI's field-level validation message |
| Anything unexpected | 500 | "Internal server error" + request ID (details only in the logs) |

---

## 13. Tests and evaluation

### Automated tests ([`tests/`](../tests))

The suite uses `pytest` with **mocked model responses**, so it needs no API keys and makes no network calls.

| File | What it checks |
|---|---|
| `test_document_chat_graph.py` | Rewrite-retry, routing of greetings/typos/weather without RAG, the one-retry router guardrail, only valid `source_ids` returned, unsupported answers have no sources, general-chat memory survives a restart and is per user, document and general conversations stay separate, Chat History listing and reopening, streamed answers keep their citations, only the same conversation is serialized, the manifest re-check before saving |
| `test_document_analysis_compare_graphs.py` | Custom instructions reach the model and get separate cache entries, per-user instruction defaults, reviews are owned and independent of cached results, Request changes regenerates from the saved note and original files, saved reports survive a restart and are searchable per owner, old review records stay readable, shifted PDF pages align with additions/removals, long analysis splits and merges in order, short vs long text comparison modes |
| `test_api_security.py` | Login/logout and the cross-origin block, ownership hiding other users' data, knowledge bases listed only for their owner, owner-scoped report downloads and page previews, JWT mode, upload validation, per-account rate and daily limits, the login-attempt limit, the streaming endpoint, background jobs owned and limited per user, Load Dataset listing files without indexing them until a named knowledge base is created |
| `test_ingestion_recovery.py` | A failed first upload isn't published and can rebuild with new embeddings, a failed later upload leaves the index searchable, dataset reuse, session and single-document deletion clean up everything, the retrieval floor and re-rank |
| `test_production_settings.py` | Production mode accepts built-in accounts or JWT and refuses the no-login `local` mode |
| `test_report_export.py` | PDF and Word export for analysis and comparison reports |
| `test_documentation_page.py` | `/docs` renders the README with a table of contents, `/api-reference` keeps Swagger, and script tags and `javascript:` links are stripped |
| `test_model_provider_config.py` | OpenAI is the default even when other keys exist, a missing key fails instead of falling back, per-provider model IDs, the chat-only override, shared generation settings, provider-neutral rate-limit errors |
| `test_request_logging.py` | Console progress messages and structured failure details, with sensitive values kept out of the logs |

**CI** ([`.github/workflows/ci.yml`](../.github/workflows/ci.yml)) runs three jobs on every push and pull request, with Python 3.12:

| Job | What it does |
|---|---|
| `lint-and-test` | Installs `requirements-dev.txt`, then runs `flake8 --select E9,F` and `pytest -q tests`. It sets `PYTHON_DOTENV_DISABLED=1` and turns LangSmith off, so no local `.env` or keys are involved |
| `security` | `pip-audit` on `requirements.txt` and a Bandit scan of `app/` and `data_downloading_script/` (medium severity and up) |
| `docker-build` | `docker build` of the application image |

`pip-audit` ignores four ChromaDB advisories (`PYSEC-2026-311`, `-3813`, `-3814`, `-3815`). They affect Chroma's *server*, while EDIS only uses the embedded `PersistentClient`. Remove the exceptions when patched versions ship, or before enabling a Chroma server.

### Offline chat evaluation ([`evals.py`](../app/ai_module/evals.py))

`python -m app.ai_module.evals` is a small benchmark that uses the **real** chat and embedding providers from your `.env`, so it costs API credits. It builds a synthetic two-page "travel handbook" PDF, indexes it into a temporary Chroma store, and runs seven cases:

| Case | Expected |
|---|---|
| `expense_deadline_citation` | Grounded answer mentioning 45 days, citing page 2 |
| `greeting_with_document_question` | Grounded answer ("economy"), citing page 1, despite the "Hello bro" |
| `missing_evidence` | "I don't know…" with no sources |
| `greeting_with_address`, `greeting_with_typo`, `small_talk_followup`, `unrelated_weather_question` | General replies with **no vector search** |

It checks the answer, the cited page and the number of searches for each turn, prints a JSON report, and disables LangSmith tracing while it runs. Exit code `0` = all passed, `1` = at least one failed, `2` = setup failed.

---

## 14. Running it

**Locally** (Python 3.12):

```bash
python3.12 -m venv env && source env/bin/activate
pip install -r requirements.txt
cp .env.example .env            # add OPENAI_API_KEY and HF_TOKEN at minimum
uvicorn app.main:app --reload --port 8080
```

Open <http://localhost:8080>, sign up, then click **Load Dataset** or upload files. The project docs are at `/docs` and the Swagger API reference is at `/api-reference`. Run **one** uvicorn worker: background-job status is kept in process memory (§4).

**Tests and checks** (`requirements-dev.txt` includes the runtime dependencies):

```bash
pip install -r requirements-dev.txt
export PYTHON_DOTENV_DISABLED=1 LANGSMITH_TRACING=false LANGSMITH_TRACING_V2=false
python -m flake8 --select E9,F app data_downloading_script tests
python -m pytest -q tests
python -m pip_audit -r requirements.txt
python -m bandit -r app data_downloading_script -ll
```

**With Docker** (CI builds the image on every push; it hasn't been run yet):

```bash
docker build -t edis .
docker run --rm -p 8080:8080 -v "$PWD/.env:/app/.env:ro" -v edis-data:/app/output edis
```

The image installs `libgomp1` (needed by fastembed's ONNX runtime on slim images), runs as a non-root user, declares `/app/output` as a volume, excludes `.env` and runtime data (see `.dockerignore`), and has a health check on `/api/health`.

**Document downloader** (separate from the app): `cd data_downloading_script && streamlit run streamlit_app.py`. Files go to `data_downloading_script/downloads/`.

---

## 15. Current status and keeping this doc current

### Status as of 2026-11-29

| Area | Status |
|---|---|
| Chat (routing + RAG), analysis, comparison, accounts, knowledge bases, dataset indexing | Implemented, as LangGraph workflows |
| Streaming chat, Chat History, document deletion, cited-page preview | Implemented |
| Custom instructions, reports with PDF/Word export, human review with revisions, result caching | Implemented |
| Background jobs, request limits, retrieval floor and re-rank | Implemented |
| Structured logs, error diagnostics, provider-neutral errors, optional LangSmith tracing | Implemented |
| Automated tests and CI | 70 tests passing locally; CI adds a dependency audit, Bandit and a Docker build |
| Offline chat evaluation | Implemented (seven cases) |
| Docker | Built by CI; not yet run as a container |
| Cloud deployment (AWS) | ECR + ECS (EC2 launch type) + IAM, deployed by GitHub Actions; setup and guide ready ([DEPLOY_AWS.md](DEPLOY_AWS.md)), not yet deployed |
| MCP client/server, LLM gateway | Not started; the app calls providers directly |
| Scale | Single server, single worker (local files, in-process locks, cache and job queue) |

### Known gaps

| Gap | Risk | Fix |
|---|---|---|
| `pip-audit` in CI ignores four ChromaDB server advisories | Low while only the embedded Chroma client is used | Remove the `--ignore-vuln` lines once patched versions are released, or before enabling a Chroma server |
| `pip-audit` in CI ignores four `orjson` 3.13.0 advisories (`PYSEC-2026-4403` to `4406`: hash collisions and memory-safety bugs) | Moderate: `orjson` is used indirectly by ChromaDB and LangSmith, and it can't be ruled out that crafted input reaches it. No fixed release exists yet | Upgrade `orjson` and remove the four exceptions as soon as a patched release is out |

The same-origin check now covers `PUT` as well (fixed upstream on 2026-11-29).

### How to update this document

When you change code, update the matching section:

| If you change… | Update |
|---|---|
| A route or endpoint, background jobs or request limits | §4 |
| Parsing, limits, chunking, embeddings, document deletion or page preview | §5 |
| `document_chat.py`, `document_chat_graph.py`, `conversations.py` or retrieval ranking | §6 |
| `document_analysis.py` | §7 |
| `document_compare.py` or `schemas.py` | §8 |
| Instructions, reports, reviews or the result cache | §9 |
| Auth, accounts, session storage or locks | §10 |
| `config.py` or `model_provider.py` | §11 |
| Logging, tracing, `provider_errors.py` or exception handlers | §12 |
| Tests, CI or `evals.py` | §13 |
| A new file or folder | §3 project map, and §2 if it's a new component |

Then bump **Last updated** at the top. Diagrams are Mermaid code blocks; GitHub renders them, and in VS Code you can preview them with a Mermaid extension.

---

## 16. Glossary

| Term | Plain-English meaning |
|---|---|
| **API** | A set of URLs a program can call to get or send data, here returning JSON |
| **FastAPI** | The Python web framework EDIS is built on |
| **LLM** | Large language model: the AI that reads text and writes answers (GPT, Gemini, Qwen…) |
| **Embedding** | A list of numbers representing the *meaning* of a piece of text. Similar meanings give nearby numbers. |
| **Vector database** | A database that finds the stored embeddings closest to a given one. EDIS uses ChromaDB. |
| **Cosine distance** | A measure of how different two embeddings' directions are. EDIS shows `score = 1 − distance`, so higher means more relevant. |
| **Chunk** | A ~1,600-character piece of a document, the unit that gets embedded and retrieved |
| **RAG** | Retrieval-Augmented Generation: fetch relevant chunks first, then have the LLM answer from them |
| **Intent routing** | Deciding whether a message needs the documents at all before searching |
| **Grounding** | Making the model answer only from supplied evidence, and say so when the evidence isn't there |
| **Guardrail** | A check on the model's output (valid JSON, valid citation IDs) that replaces a bad output with a safe one |
| **Prompt** | The instructions and context sent to the LLM |
| **Prompt injection** | Text inside a document that tries to give the LLM new instructions. EDIS's prompts tell the model to ignore such text. |
| **Map-reduce** | Summarize pieces separately (map), then combine the summaries (reduce) |
| **LangChain** | A library that gives one interface to many LLM providers and chains prompts, models and output parsers together |
| **LangGraph** | A library for building workflows as graphs of steps with shared state, branches and parallel fan-out |
| **`Send` (fan-out)** | A LangGraph instruction to run the same step once per item, in parallel |
| **LangSmith** | A hosted service for viewing traces of LLM calls |
| **Trace** | A record of one request's steps and timings |
| **TTL cache** | A cache whose entries expire after a fixed time (here, one hour) |
| **Human-in-the-loop (HITL)** | A person approves or rejects the AI's output |
| **Session** | Your private workspace in EDIS: its documents, index and chat history |
| **SHA-256 hash** | A fingerprint of a file's exact bytes; identical files always have the same hash |
| **Manifest** | `manifest.json`, the record of what a session contains |
| **JWT** | JSON Web Token: a signed token proving who you are, used in `jwt` auth mode |
| **scrypt** | A deliberately slow password-hashing algorithm that makes stolen hashes hard to crack |
| **CSRF** | Cross-site request forgery: another website tricking your browser into acting for you. Blocked by the same-origin check and `SameSite` cookies. |
| **CI** | Continuous integration: automatically running checks and tests on every push |
| **Pydantic** | A library that validates data against a defined shape (the schemas in `schemas.py`) |
| **structlog** | A library for structured (JSON) logging |
| **Thread pool** | Background workers that run slow tasks so the server stays responsive |
| **Background job** | Work that runs after the request returns (`202 Accepted`); the browser polls for the result |
| **Server-Sent Events (SSE)** | A simple way for a server to push a stream of text messages over one HTTP response; used to stream chat replies |
| **Rate limit / quota** | A cap on how many requests are allowed per minute (rate) or per day (quota) |
| **Re-ranking** | Re-ordering search results with a second scoring rule after the first search |
| **Knowledge base** | The UI name for a session: a named set of documents with its own index and chats |
