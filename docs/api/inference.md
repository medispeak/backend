# Structured inference

Send instructions, text, an output schema and optional PNG images to one
assigned provider. The server validates the response against the schema.
The calling application owns the workflow, prompts, domain checks and storage.

## Enable an account

1. In **Admin → AI Providers**, choose `anthropic`, `openai_compatible`
   or `vertex_ai`. Set the provider credentials on the server. The provider
   name and API model ID identify the destination and its billing rate.
   Use unique, non-sensitive labels of 1–128 printable characters.
2. In **AI Models**, activate the model and set `{"can_structure":true}`.
   Add `"supports_vision":true` to accept images. Set
   `"supports_json_schema":true` for compatible servers that accept strict
   JSON Schema responses. Otherwise they receive the schema in the system
   instructions. Anthropic uses a forced tool.
3. In **Model Assignments**, choose `inference`, scope `Account`, the
   account ID and the primary model. Leave the fallback blank. Add up to
   12 **Additional inference models** as explicit choices. The server uses
   the nearest assignment in account, ancestor, then System order. A System
   assignment opts in all otherwise unassigned accounts.
4. Set token prices in `ModelPrice` for each provider name and model ID.
   A missing price results in zero recorded cost. Only successful calls
   deduct account credit. A schema-valid result is billable even when the
   caller discards it after domain checks.

For Anthropic, use the provider root URL. For OpenAI-compatible servers,
use the host root. The adapter appends `/v1/chat/completions`. HTTPS is
required except for loopback and the local Docker or Lima host bridge.
For Vertex AI, configure a [service account](../configuration.md#aiprovider)
and set both `vertex_project` and `vertex_location` in the assignment's options.
Options apply to all selected models. Assignment changes take effect at the
next request. The feature requires no new tables or default assignments.

## Confirm the destination

Call `GET /api/v2/inference/capabilities` from a server with an active
account bearer token. Session credentials are rejected. The response
describes the primary destination plus any available alternatives.

```json
{
  "provider": "Example",
  "model": "text-v1",
  "max_images": 0,
  "alternatives": [
    {"provider": "Example", "model": "vision-v1", "max_images": 8}
  ]
}
```

The primary assignment must be usable. There is no implicit provider
selection or fallback. Echo the exact provider and model on each request.
A changed selection or loss of image support returns 409. Refresh the list
and confirm the destination before submitting again.

## Submit a request

Send one JSON object to `POST /api/v2/inference` with the same authorization
and `Content-Type: application/json`. The following example extracts a product
name and quantity from an order.

```json
{
  "provider": "Example",
  "model": "text-v1",
  "instructions": "Extract the item and quantity. Preserve the name exactly.",
  "input": "12 boxes of pencils",
  "schema": {
    "type": "object",
    "additionalProperties": false,
    "required": ["item", "quantity"],
    "properties": {
      "item": {"type": "string", "maxLength": 100},
      "quantity": {"type": "integer", "minimum": 1}
    }
  },
  "max_tokens": 128
}
```

A successful response contains the validated object.

```json
{
  "provider": "Example",
  "model": "text-v1",
  "output": {"item": "boxes of pencils", "quantity": 12}
}
```

The request body can contain at most 24 MiB. Query parameters, duplicate
keys, unexpected fields and client-supplied routing options are rejected.

| Field | Accepted values |
| --- | --- |
| `instructions`, `input` | Required nonblank UTF-8 strings up to 16 KiB and 32 KiB respectively |
| `max_tokens` | Output budget of 1–4096 tokens. The provider adapter accounts for reasoning headroom and model ceilings. |
| `images` | Optional array of 1–8 bare base64 PNG strings, subject to the selected model's limit. Each PNG must be non-interlaced, 8-bit grayscale or RGB, optionally with alpha, at most 2048 × 2048 and 2 MiB decoded. |
| `schema` | Required JSON Schema object of at most 16 KiB and eight levels |

Use a closed object as the root schema. Each object must declare nonempty
`properties`, set `additionalProperties` to `false` and list every property
in `required`. Use property names matching `[A-Za-z_][A-Za-z0-9_.-]{0,127}`.
Nested objects follow the same rules. Arrays require an `items` schema
and can use `minItems` and `maxItems`. Strings can use `minLength`,
`maxLength` and a string `enum`. Integers and numbers can use `minimum`
and `maximum`. Booleans have no extra keywords. References, patterns and
other schema keywords are rejected.

## Processing and errors

The server processes inputs in memory, strips ancillary PNG chunks and
retains usage and credit records. Text embedded in pixels or provided in
prompts still reaches the selected provider. Check upstream logging and
provider retention settings before enabling a destination.

Each POST is a separate synchronous operation. There is no idempotency
cache, automatic retry or response repair. Account limits and credit checks
apply before the call. A provider refusal or invalid output with billable
usage records failed spend without charging the account. See
[billing](../metering-and-billing.md).

See the [v2 error envelope](v2.md#error-envelope) for errors. Invalid input
returns 413, 415 or 422. Authentication and account access use 401 or 403.
A quota or credit failure returns 402, a changed selection 409, rate limiting
429, invalid output or provider failure 502, an unavailable assignment 503
and a provider timeout 504.

Run `bundle exec rails test test/integration/api/v2/inference_test.rb` to
exercise the API with synthetic inputs and stubbed HTTP.
