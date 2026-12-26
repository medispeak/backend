# Model-Agnostic Configuration

Medispeak runs **any model for ASR** (speech to text) and **any model for
structuring** (text to form/note), in **any combination**, including your own
self-hosted models. Configuration is runtime and lives in the database, resolved
most-specific-first per page, then account, then system, with an ENV fallback.

This guide explains the configuration models and how to wire up providers,
models, and assignments — including running your own model and mix-and-match
setups.

---

## The configuration models

### `AiProvider`

A provider endpoint and its credentials.

| Attribute         | Notes |
|-------------------|-------|
| `name`            | Human label. |
| `kind`            | `openai_compatible`, `anthropic`, `sarvam`, `azure_foundry`, `gemini`, or `vertex_ai`. (`gemini` is speech-to-text only; Gemini chat/vision models ride `openai_compatible` via their OpenAI-compatible endpoint, or `vertex_ai` on Google Cloud.) |
| `base_url`        | The endpoint host root (see note below). |
| `api_key`         | Active Record **encrypted** column. |
| `organization_id` | Optional (OpenAI org id). |
| `request_timeout` | Seconds (default 120 when nil). |
| `active`          | Boolean; `AiProvider.active` scope. |

**`base_url` semantics:**

- For `openai_compatible`, `base_url` is the **host root** and the ruby-openai
  client appends `/v1`. So OpenAI is `https://api.openai.com/`, OpenRouter is
  `https://openrouter.ai/api/`, and a self-hosted server is
  `http://your-host:8000/`. (If your endpoint is already rooted at `/v1`, set
  `options: { api_version: "" }` on the assignment so nothing is appended.)
- For `anthropic`, the adapter POSTs to `base_url + "/v1/messages"`, so
  `base_url` is `https://api.anthropic.com`.
- For `azure_foundry`, `base_url` is your Foundry Speech resource root, e.g.
  `https://your-resource.cognitiveservices.azure.com`; the adapter appends
  `/speechtotext/transcriptions:transcribe`.
- For `gemini`, `base_url` is `https://generativelanguage.googleapis.com`; the
  adapter POSTs to `/v1beta/interactions` (override the version segment with
  `options: { gemini_api_version: "v1" }` on the assignment).
- For `vertex_ai`, `api_key` is the **service-account key JSON**, raw or
  base64-encoded (the service account needs `roles/aiplatform.user`). The
  adapter mints OAuth tokens itself. `base_url` is optional — leave it blank to
  use the default region, or set a regional Vertex host such as
  `https://us-central1-aiplatform.googleapis.com` to switch the provider's
  region in the admin UI. Model ids work with or without the `google/` prefix
  (e.g. `google/gemini-3.5-flash-lite` or `gemini-3.5-flash-lite`) across
  structuring, document OCR (images + PDFs), and inline-audio ASR (set
  `supports_json_schema` on structuring/combined-OCR models for strict
  structured output; set `supports_vision` and `supports_pdf` for OCR). ASR has
  no translate mode. Chirp is not supported (it is only served from the `us`/`eu`
  multi-regions).
  Region defaults to `asia-south1` (Indian data residency) and can be changed via
  assignment `options: { vertex_location: "us-central1" }`, a regional
  `base_url` on the provider, or `VERTEX_AI_LOCATION`. Other assignment
  `options` (all optional): `vertex_project` (default: `VERTEX_AI_PROJECT` or
  the key's `project_id`) and `phrase_list` for ASR biasing.

> "Run your own model" is simply an `openai_compatible` provider whose `base_url`
> points at your server, e.g. `http://localhost:8000/`.

### `AiModel`

A model offered by a provider (`belongs_to :ai_provider`).

| Attribute      | Notes |
|----------------|-------|
| `api_model_id` | The exact id sent to the provider (e.g. `whisper-1`, `gpt-4o-mini`, `claude-3-5-sonnet-latest`). The adapter never validates this. |
| `display_name` | Human label. |
| `capabilities` | JSONB capability flags (see below). |
| `active`       | Boolean. |

**Capability flags** (`capabilities` JSONB; checked via `AiModel#capability?`):

| Flag                     | Meaning |
|--------------------------|---------|
| `accepts_audio`          | Model can take audio input. |
| `can_transcribe`         | Model exposes audio transcription (ASR). |
| `can_structure`          | Model can produce structured output. |
| `supports_json_schema`   | Supports strict `response_format: json_schema`. When true the OpenAI-compatible adapter sends a strict JSON schema; otherwise it relies on plain chat output. |
| `supports_function_calling` | Supports tool/function calling. |
| `native_diarization`     | Returns speaker labels natively. |

> The Anthropic adapter has **no audio endpoint** — `#transcribe` raises. Models
> on an `anthropic` provider must have `can_transcribe: false` and only be used
> for structuring.

### `ModelAssignment`

Binds a function to a model at a scope.

| Attribute           | Notes |
|---------------------|-------|
| `scope_type`        | `System`, `Account`, or `Page`. |
| `scope_id`          | The account/page id; **nil for System**. |
| `function`          | `asr`, `structuring`, or `combined`. |
| `ai_model`          | The model to use. |
| `fallback_ai_model` | Optional model used on a transient failure of the primary. |
| `options`           | JSONB passed to the adapter (e.g. `max_tokens`, `api_version`). |

Unique on `(scope_type, scope_id, function)`.

---

## Resolution order

`Llm::ConfigResolver.call(function:, page:, account:)` finds the most-specific
assignment:

```
Page  ─►  Account  ─►  System  ─►  ENV defaults (DefaultConfigProvider)
```

If no `ModelAssignment` matches at any scope, the resolver falls back to
`Llm::DefaultConfigProvider`, which builds an OpenAI config from ENV:

| ENV                      | Maps to |
|--------------------------|---------|
| `OPENAI_ACCESS_TOKEN`    | `api_key` |
| `OPENAI_ORGANIZATION_ID` | `organization_id` |
| (default)                | `openai_compatible` @ `https://api.openai.com/` |

Default models from `DefaultConfigProvider`:

- `asr` → `whisper-1`
- `structuring` → `gpt-4o-mini`

This is the backward-compatible bootstrap path: with no DB rows and just
`OPENAI_ACCESS_TOKEN` set, the system behaves like the original OpenAI-only
deployment.

---

## (a) Add a provider + model + assignment

### Via seeds / console

```ruby
provider = AiProvider.create!(
  name: "OpenAI",
  kind: "openai_compatible",
  base_url: "https://api.openai.com/",
  api_key: ENV["OPENAI_ACCESS_TOKEN"],
  organization_id: ENV["OPENAI_ORGANIZATION_ID"],
  active: true
)

asr_model = provider.ai_models.create!(
  api_model_id: "whisper-1",
  display_name: "Whisper v1",
  capabilities: { accepts_audio: true, can_transcribe: true },
  active: true
)

structuring_model = provider.ai_models.create!(
  api_model_id: "gpt-4o-mini",
  display_name: "GPT-4o mini",
  capabilities: {
    can_structure: true,
    supports_json_schema: true,
    supports_function_calling: true
  },
  active: true
)

# System defaults (scope_id is nil for System).
ModelAssignment.create!(scope_type: "System", scope_id: nil, function: "asr",
                        ai_model: asr_model)
ModelAssignment.create!(scope_type: "System", scope_id: nil, function: "structuring",
                        ai_model: structuring_model)
```

To override for one account or page, create an assignment with
`scope_type: "Account"` / `"Page"` and the corresponding `scope_id`.

> **Encryption prerequisite:** because `AiProvider.api_key` uses Active Record
> Encryption, the encryption keys must be provisioned before reading/writing any
> provider (`bin/rails db:encryption:init` → set `primary_key`,
> `deterministic_key`, `key_derivation_salt` in credentials, or the
> `ACTIVE_RECORD_ENCRYPTION_*` ENV vars).

### Via the admin UI

The admin uses the Administrate gem. Providers, models, and assignments are
managed through the admin dashboards/controllers under `app/dashboards/` and
`app/controllers/admin/` (routed under `namespace :admin`). Create the provider
first, then its models, then the assignment binding a function to a model at the
desired scope.

---

## (b) Run your own model (self-hosted, OpenAI-compatible)

Stand up an OpenAI-compatible server, then point a provider at it.

Examples:

```bash
# vLLM serving Whisper for ASR
vllm serve openai/whisper-large-v3            # exposes /v1/audio/transcriptions

# or faster-whisper-server (OpenAI-compatible ASR)
# or Ollama for chat/structuring (OpenAI-compatible at http://localhost:11434/)
```

Then create the config row:

```ruby
selfhost = AiProvider.create!(
  name: "Self-hosted Whisper",
  kind: "openai_compatible",
  base_url: "http://your-host:8000/",   # host root; client appends /v1
  api_key: "not-needed-or-your-gateway-key",
  active: true
)

whisper = selfhost.ai_models.create!(
  api_model_id: "whisper-large-v3",     # whatever your server exposes
  display_name: "Self-hosted Whisper large v3",
  capabilities: { accepts_audio: true, can_transcribe: true },
  active: true
)

ModelAssignment.create!(scope_type: "System", scope_id: nil,
                        function: "asr", ai_model: whisper)
```

The adapter never validates model names — it sends `api_model_id` straight to
your endpoint. Self-hosted Whisper exposes `/v1/audio/transcriptions`, which is
exactly what the transcribe path calls.

---

## (c) Mix-and-match examples

ASR and structuring are independently assigned, so you can mix providers freely.

### Open-source structuring via OpenRouter + OpenAI Whisper ASR

```ruby
openai = AiProvider.create!(name: "OpenAI", kind: "openai_compatible",
                            base_url: "https://api.openai.com/",
                            api_key: ENV["OPENAI_ACCESS_TOKEN"], active: true)
whisper = openai.ai_models.create!(api_model_id: "whisper-1",
                                   capabilities: { accepts_audio: true, can_transcribe: true },
                                   active: true)

openrouter = AiProvider.create!(name: "OpenRouter", kind: "openai_compatible",
                                base_url: "https://openrouter.ai/api/",
                                api_key: ENV["OPENROUTER_API_KEY"], active: true)
oss = openrouter.ai_models.create!(api_model_id: "meta-llama/llama-3.1-70b-instruct",
                                   capabilities: { can_structure: true, supports_json_schema: true },
                                   active: true)

ModelAssignment.create!(scope_type: "System", function: "asr",        ai_model: whisper)
ModelAssignment.create!(scope_type: "System", function: "structuring", ai_model: oss)
```

### Claude (Anthropic) structuring + self-hosted Whisper ASR

```ruby
anthropic = AiProvider.create!(name: "Anthropic", kind: "anthropic",
                               base_url: "https://api.anthropic.com",
                               api_key: ENV["ANTHROPIC_API_KEY"], active: true)
claude = anthropic.ai_models.create!(api_model_id: "claude-3-5-sonnet-latest",
                                     capabilities: { can_structure: true, can_transcribe: false },
                                     active: true)

selfhost = AiProvider.create!(name: "Self-hosted Whisper", kind: "openai_compatible",
                              base_url: "http://your-host:8000/", api_key: "x", active: true)
whisper = selfhost.ai_models.create!(api_model_id: "whisper-large-v3",
                                     capabilities: { accepts_audio: true, can_transcribe: true },
                                     active: true)

ModelAssignment.create!(scope_type: "System", function: "asr",         ai_model: whisper)
ModelAssignment.create!(scope_type: "System", function: "structuring", ai_model: claude)
```

### MAI-Transcribe 1.5 (Azure Foundry) ASR with entity biasing

```ruby
azure = AiProvider.create!(name: "Azure Foundry", kind: "azure_foundry",
                           base_url: "https://your-resource.cognitiveservices.azure.com",
                           api_key: ENV["AZURE_FOUNDRY_API_KEY"], active: true)
mai = azure.ai_models.create!(api_model_id: "mai-transcribe-1.5",
                              capabilities: { accepts_audio: true, can_transcribe: true },
                              active: true)

# phrase_list biases recognition toward domain vocabulary (drug names, staff
# names); transcribe_style: "verbatim" keeps fillers and disfluencies.
# Azure rejects the browser recorder's WebM/Opus (verified live); with ffmpeg
# bundled (production installs a static build via the app-spec build command)
# the adapter remuxes it to Ogg automatically. Without ffmpeg, set a
# WebM-capable fallback_ai_model (Whisper/Sarvam) for segment-path audio.
ModelAssignment.create!(scope_type: "System", function: "asr", ai_model: mai,
                        fallback_ai_model: whisper,
                        options: { phrase_list: [ "Dolo 650", "Metformin" ] })
```

Adding another Foundry model is a data change, never a code change:

- **Speech models** (a future `mai-transcribe-2`, …): add an `AiModel` under the
  same provider — its `api_model_id` is sent as the LLM Speech API's
  `enhancedMode.model`.
- **Chat/vision deployments** (the gpt-4o family, …) on the same Foundry
  resource speak the OpenAI-compatible surface: use an `openai_compatible`
  provider with `base_url: "https://your-resource.services.ai.azure.com/openai/"`
  (the client appends `/v1`) and the deployment name as `api_model_id`.

### Gemini Transcribe 1 (Gemini API) ASR

Provisioned by the `ProvisionGeminiTranscribe1` migration (and `db:seed`) as a
selectable model — no assignment changes until an operator picks it. The key
comes from `GEMINI_API_KEY` at migrate/seed time, or set it on the provider row
in the admin UI.

```ruby
gemini = AiProvider.find_by!(name: "Gemini", kind: "gemini")
transcribe = gemini.ai_models.find_by!(api_model_id: "gemini-transcribe-1")

# Auto-detects 93 languages (code-switching included); a language hint is sent
# as a BCP-47 code. phrase_list is sent as custom_vocabulary (max 1,000 terms).
# Gemini Transcribe has no translate task, so an asr_mode: "translate"
# assignment goes straight to its fallback — give it a Whisper fallback there.
ModelAssignment.create!(scope_type: "System", function: "asr", ai_model: transcribe,
                        fallback_ai_model: whisper,
                        options: { phrase_list: [ "Dolo 650", "Metformin" ] })
```

- Audio is sent inline (base64) with `store: false`, so Google does not keep
  the interaction for later retrieval. WebM/Opus, Ogg, WAV, MP3, M4A/MP4 and
  AAC are accepted as-is — no ffmpeg remux.
- Billed in tokens ($1.25/M audio in, $7.50/M text out); metered per minute at
  Google's blended $0.0032/min. When the caller has no measured duration, it is
  derived from the reported audio tokens (25 per second). Token counts are kept
  on the usage event.

### Responses

A voice assistant ([API](api/v2.md#responses)) needs no assignment of its own. It
uses the account's `asr` model (`can_transcribe`) and `structuring` model
(`supports_function_calling`). The clinician waits for each step, so assign a
fast structuring model. One with a `reasoning_effort` is asked to think only
briefly here, whatever it is set to. `gpt-6-luna` does well.

For speech, `saaras:v4` from Sarvam is quick and knows the Indian languages. The
option `responses_asr_mode: "translate"` hands the assistant English whatever was
spoken, which suits an English screen, and leaves the account's notes in the
spoken language (`asr_mode`). Give it a fallback that can translate as well:

```ruby
asr = ModelAssignment.find_by!(scope_type: "System", function: "asr")
asr.update!(
  ai_model: AiModel.find_by!(api_model_id: "saaras:v4"),
  fallback_ai_model: AiModel.find_by!(api_model_id: "whisper-1"),
  options: asr.options.merge("responses_asr_mode" => "translate")
)
```

A web thread waits while the provider works: about a second for each step with
the models above. The request to the model times out after 20 seconds, and so does
the one to the fallback. On Vertex AI, getting a new access token about once an
hour comes on top. Puma has 3 threads unless `RAILS_MAX_THREADS` says otherwise, so
raise that, which raises the database pool too, before many people talk at once.

Sarvam keeps recordings until its workspace is told otherwise. Set its retention
to zero days before using it with patients.

On OpenAI, steps go through its Responses API with `store: false`, because its
newer models call functions only there. Other OpenAI-compatible providers get
chat completions, and Anthropic its Messages API. Speech and whatever screen text
the client shares go to the provider, so check its processing regions before
using this with patient data.

#### Keeping conversations

What is said to an assistant and what it does are not stored, unless the account
has this in its `settings`:

```json
{ "keep_conversations": true }
```

From then on its sessions keep the recordings, their text and the steps the
assistant asked for, with what the client says came of them. They are on the
session's page, for everybody who can open it, and like the recordings of a
consultation they are not deleted by themselves. The text of the clinician's
screen is not kept, but the names of what was pressed, filled in or pointed at
are, and so is what the assistant filled in or wrote. All of that can be patient
data, and the microphone also hears patients and colleagues, so agree on this with
the hospital first. The setting is not passed on to the accounts below. Switched on
during a conversation, it also keeps the steps that came before.

What came of a step is told with the next request. For the last step before a
conversation ends, the page can therefore say "No result reported", also when it
worked. What the clinician pressed on the screen comes the same way, so a No can be
listed after the next thing they said. What the assistant said is listed once it is
sent. If the clinician began to speak at that moment, it was never shown to them.

A recording goes to the storage service after its text is sent back, so nobody
waits for that. When it can't be stored, the text is kept without it.

### Important constraints

- **OpenRouter is chat-only — no audio.** Use it (or Anthropic) only for the
  `structuring` function. Do not assign it to `asr`.
- **Open-source ASR must be a self-hosted or Groq-style OpenAI-compatible
  endpoint** that exposes `/v1/audio/transcriptions` (vLLM, faster-whisper,
  Groq). Anthropic and OpenRouter cannot perform ASR.
- **Anthropic models must have `can_transcribe: false`** — the Anthropic adapter
  raises on any transcribe call.

---

## Fallback

Set `fallback_ai_model` on an assignment to retry once on a transient failure
(`Llm::Timeout`, `Llm::RateLimited`, `Llm::BadResponse`). `Llm::Caller` owns this
policy and records one usage event per physical attempt. Refusals are **not**
retried.

See [architecture.md](./architecture.md) for how these pieces fit together and
[metering-and-billing.md](./metering-and-billing.md) for how each attempt is
priced.
