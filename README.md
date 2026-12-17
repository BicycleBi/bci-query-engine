# bci-query-engine

Postgres-driven HTML report renderer and artifact runner for Bicycle Curated Intelligence.

## Client Onboarding

Start with the [orchestration client onboarding guide](https://github.com/BicycleBi/bci-container-orch/blob/main/docs/deployment/client-onboarding-guide.md)
for the cross-repository sequence and reusable instructions. This repository
provides the [Query Engine artifact contract and synthetic web/email examples](docs/artifact-contract-and-examples.md).
The owning client repository supplies identities, data contracts, branding,
audiences, and schedules.

Query Engine is also the single persistence boundary for the shared Usage
Monitoring System. Security submits bounded login and authorization events to
`POST /internal/usage/events` using the existing service token. Nginx sends its
metadata-only timing log to the private UDP listener on port `8514`. Query
Engine validates both contracts before writing `monitoring.events` or
`monitoring.request_spans`; bodies, filters, credentials, cookies, tokens,
rendered content, and client-data values are not accepted.

The canonical monitoring schema is
[docs/usage-monitoring-schema.sql](docs/usage-monitoring-schema.sql). The BCI
Analytics semantic and physical database contract is
[docs/analytics-reporting-schema.sql](docs/analytics-reporting-schema.sql),
with its ownership model documented in
[docs/analytics-reporting-database-model.md](docs/analytics-reporting-database-model.md).

## What it does

1. Reads artifact config from the `metadata` Postgres database (`app.*` tables)
2. Executes the artifact's named view against the `data` Postgres database
3. Renders an HTML report via Jinja2
4. Delivers the report based on `delivery_mode`:
   - `email` — POSTs to `bci-email-service` which sends via Microsoft Graph
   - `web`   — returns rendered HTML for front-end consumption
   - `both`  — email + web
5. Optionally generates requested file outputs such as PDF and database-owned CSV
6. Logs every run to `log.artifact_runs` and generated files to
   `log.artifact_outputs`

Redis cache support is optional and disabled by default. When enabled, Query
Engine caches rendered HTML only for display/preview paths. Delivery and
dry-run executions still run through Postgres and the normal render path every
time so Redis never becomes the source of truth and never owns side effects.

If Redis is unavailable, Query Engine logs a warning and falls back to the
normal Postgres-backed execution path.

## HTTP API

| Method | Path | Description |
|--------|------|-------------|
| `POST` | `/artifacts` | Create or update an artifact definition in metadata |
| `GET`  | `/artifacts/{client_key}/{artifact_key}` | Render and return artifact HTML |
| `GET`  | `/artifacts/{client_key}/{artifact_key}/assets/{asset_path}` | Return a versioned package-owned static asset |
| `GET`  | `/artifacts/{client_key}/{artifact_key}/distribution-groups` | List approved active distribution groups without recipient details |
| `GET`  | `/artifacts/{client_key}/{artifact_key}/usage-summary?days=30` | Return a bounded client-scoped usage and response-time summary |
| `POST` | `/artifact-executions` | Create an artifact execution |
| `GET`  | `/artifact-executions/{run_id}` | Get artifact execution status |
| `POST` | `/artifact-executions/{run_id}/reconcile` | Run one bounded Exchange trace attempt |
| `GET` | `/artifact-deliveries/latest` | Restore non-recipient delivery status and batch tracking identifiers |
| `POST` | `/delivery-batches` | Create one governed multi-owner delivery batch |
| `GET` | `/delivery-batches/{batch_id}` | Get non-recipient batch and item status |
| `POST` | `/delivery-batches/{batch_id}/reconcile` | Run one bounded Exchange trace attempt per outstanding item |
| `POST` | `/delivery-batches/{batch_id}/items/{item_id}/retry` | Retry one definitively failed item with a reason |
| `GET`  | `/health` | Health check |

Legacy compatibility routes still exist for `/run/{client_key}/{artifact_key}` and `/run/{run_id}`, but they are no longer the primary API surface.

Graph acceptance is recorded as `provider_accepted`; it is never presented as
proof of delivery. A reconciliation route advances a delivery to `delivered`
only after the Email Service returns a matched Exchange trace. Batch items
include `confirmed_at`, and latest-delivery history includes `batch_id` and
`item_id`, allowing dashboards to resume 15-second background tracking after a
page refresh without exposing recipients or message content.


The usage summary route is nested below the `usage-monitoring-dashboard`
artifact so the gateway applies the dashboard's artifact-read authorization.
It accepts only `7`, `30`, or `90` day windows and applies the same authenticated
client boundary as artifact routes. It returns aggregate
request, artifact, login, interaction, and response-time measures plus the
recorded display name/username for active users. It does not return email
addresses, request IDs, session IDs, raw events, request or response bodies,
filters, payloads, or rendered output.

### `POST /artifacts`

Creates or updates the metadata-backed definition for a client artifact.

Current phase support includes:

- client upsert
- template upsert
- artifact upsert
- static recipient replacement for the artifact
- artifact body/attachment references in metadata

### `GET /artifacts/{client_key}/{artifact_key}`

Renders the artifact and returns HTML on the normal display path.

### `GET /artifacts/{client_key}/{artifact_key}/distribution-groups`

Returns only active groups bound to the artifact that contain at least one
active recipient. The response contains bounded group keys, display names, and
descriptions; recipient identities, addresses, delivery types, and counts are
not exposed. The same artifact and client authorization boundary used by other
authenticated artifact routes applies.

### `POST /artifact-executions`

Creates an execution request for an artifact.

For `deliver`, Query Engine first persists a `queued` run and returns HTTP 202
with its `run_id`. Rendering and delivery then continue outside the request.
Poll `GET /artifact-executions/{run_id}` for `queued`, `preparing`, `sending`,
`completed`, or `failed` status. This keeps credential retrieval and provider
delivery latency out of the browser request lifecycle. Queued deliveries are
claimed from Postgres by bounded worker threads (two by default; configurable
with `ARTIFACT_DELIVERY_WORKERS`) using row locks and expiring leases. Queue
state and trusted authorization context therefore survive a process restart.
An expired pre-send lease can be reclaimed; an expired send is quarantined as
status unknown and is never blindly repeated. The default Query Engine-to-Email Service timeout is 390
seconds so two sequential cold credential lookups can complete; deployments
can override it with `EMAIL_SERVICE_TIMEOUT_SECONDS`.

**Request body:**
```json
{
  "client_key": "example",
  "artifact_key": "weekly-summary-email",
  "behavior": "dry-run",
  "output_formats": [],
  "query": null,
  "distribution_group_keys": []
}
```

Supported behaviors:
- `deliver` — render and deliver if the artifact metadata allows it
- `display` — render and log while returning HTML in `preview_html`
- `dry-run` — render and log without sending

Always specify `behavior` in onboarding requests: its API default is `deliver`.
The fictional `example` definitions are documented in the service contract.

Supported optional output formats:
- `pdf` — render one PDF per data row returned by the artifact view
- `csv` — write one UTF-8 CSV from the artifact query function's database-owned
  `csv` contract

When PDF output is requested, Query Engine renders the artifact template once
per returned data row and writes files under `ARTIFACT_OUTPUT_DIR`, defaulting
to `/tmp/bci-query-engine/artifact-outputs`. Filenames use the render date, not
the report data as-of date. Generated file metadata is written to
`log.artifact_outputs` and returned in the execution response.

If `behavior` is `deliver` and the artifact delivery mode allows email,
generated PDF outputs are sent to email-service as attachments on the delivery
request.

CSV execution requires `query`. Query Engine invokes the artifact's existing
`{view_name}_query(jsonb)` function and accepts only this bounded result shape:

```json
{
  "csv": {
    "filename": "filtered-results.csv",
    "columns": [{"key": "field", "label": "Field"}],
    "rows": [{"field": "value"}]
  }
}
```

The database owns filtering, ordering, column selection, and row production.
Query Engine owns CSV encoding, spreadsheet-formula neutralization, size/row
limits, output logging, and attachment handoff. CSV execution queries bypass
render caching because delivery is a side effect and the filtered file must be
generated from current database results.

`distribution_group_keys` selects reusable application distribution groups for
a delivery execution. Every selected active group must be actively bound to
the artifact in `app.artifact_distribution_groups`. Active contacts are joined
through `app.distribution_group_members`, deduplicated case-insensitively, and
resolved with `to` taking precedence over `cc`, then `bcc`. Distribution
membership never grants artifact read or execute authorization.

Artifacts registered in `app.artifact_delivery_targets` as `batch_only` cannot
use the single-artifact delivery route. The batch route requires a configured
delivery-control role, validates each artifact against the server-side target
allowlist, and supports a separate `internal_test` mode whose recipients come
only from `ARTIFACT_INTERNAL_TEST_RECIPIENTS`. Internal-test mode changes only
the recipient envelope: the rendered subject and body remain byte-for-byte the
same production-candidate message that the owner would receive.

Simple delivery requests are consumed by the durable worker. Requests that
need per-request CSV/PDF/query or distribution-group context remain on the
bounded background-task path and are marked so the durable worker cannot claim
them concurrently. Operators with an explicitly configured delivery-control
role can move an exact list of non-batch `queued` run IDs to terminal
`cancelled` state through `POST /artifact-delivery-queue/cancel`. Cancellation
is all-or-nothing and preserves the audit rows; it never deletes delivery
history or changes an in-progress/batch execution.

Example PDF display request shape (synthetic fixture only):

```http
POST /artifact-executions
Authorization: Bearer <SIGNED_INTERNAL_TOKEN_FOR_CLIENT>
Content-Type: application/json

{
  "client_key": "example",
  "artifact_key": "weekly-summary",
  "behavior": "display",
  "output_formats": ["pdf"]
}
```

### Legacy `POST /run/{client_key}/{artifact_key}`

**Query params:**
- `mode=email` (default) — render + send (respects `delivery_mode`)
- `mode=preview` — render only, return HTML in response body, no log
- `mode=dry-run` — render + log, no send

**Response 202:**
```json
{
  "run_id": 1,
  "client_key": "acme",
  "artifact_key": "weekly-summary",
  "status": "success",
  "started_at": "2024-01-01T12:00:00Z",
  "completed_at": "2024-01-01T12:00:01Z"
}
```

## Environment variables

| Variable | Description |
|----------|-------------|
| `METADATA_DB_HOST` | Postgres host |
| `METADATA_DB_PORT` | Postgres port (default: 5432) |
| `METADATA_DB_NAME` | Metadata database name |
| `METADATA_DB_USER` | Postgres user |
| `METADATA_DB_PASSWORD` | Postgres password. Prefer `METADATA_DB_PASSWORD_FILE` for container secrets. |
| `METADATA_DB_PASSWORD_FILE` | Path to a file containing the Postgres password |
| `DATA_DB_HOST` | Postgres host (usually same as METADATA) |
| `DATA_DB_PORT` | Postgres port |
| `DATA_DB_NAME` | Data database name |
| `DATA_DB_USER` | Postgres user |
| `DATA_DB_PASSWORD` | Postgres password. Prefer `DATA_DB_PASSWORD_FILE` for container secrets. |
| `DATA_DB_PASSWORD_FILE` | Path to a file containing the Postgres password |
| `EMAIL_SERVICE_URL` | Base URL of bci-email-service (default: `http://email-service:8200`) |
| `EMAIL_SERVICE_TIMEOUT_SECONDS` | Timeout for bci-email-service requests in seconds (default: `90`) |
| `SERVICE_TOKEN` | Shared bearer token used for internal calls to bci-email-service |
| `SECURITY_TOKEN_SECRET` | Shared signing secret for internal BCI bearer tokens accepted on protected query-engine routes |
| `QUERY_ENGINE_SECURITY_TOKEN_SECRET` | Optional query-engine-specific override for `SECURITY_TOKEN_SECRET` |
| `SECURITY_TOKEN_ISSUER` | Expected internal token issuer (default: `bci-security`) |
| `QUERY_ENGINE_SECURITY_TOKEN_ISSUER` | Optional query-engine-specific override for `SECURITY_TOKEN_ISSUER` |
| `SECURITY_TOKEN_AUDIENCE` | Expected internal token audience (default: `bci-client`) |
| `QUERY_ENGINE_SECURITY_TOKEN_AUDIENCE` | Optional query-engine-specific override for `SECURITY_TOKEN_AUDIENCE` |
| `REDIS_ENABLED` | Enables Redis-backed render caching when `true` (default: `false`) |
| `REDIS_HOST` | Redis host (default: `redis`) |
| `REDIS_PORT` | Redis port (default: `6379`) |
| `REDIS_DB` | Redis logical database number (default: `0`) |
| `REDIS_PASSWORD` | Redis password. Prefer `REDIS_PASSWORD_FILE` for container secrets. |
| `REDIS_PASSWORD_FILE` | Path to a file containing the Redis password |
| `REDIS_SSL` | Enables TLS for Redis when `true` (default: `false`) |
| `REDIS_SSL_CA_CERTS` | Optional CA certificate path for Redis TLS |
| `REDIS_CONNECT_TIMEOUT_SECONDS` | Redis connect timeout in seconds (default: `2`) |
| `REDIS_SOCKET_TIMEOUT_SECONDS` | Redis socket timeout in seconds (default: `2`) |
| `CACHE_TTL_SECONDS` | Render cache TTL in seconds (default: `3600`) |
| `CACHE_RENDERED` | Enables rendered HTML cache reads/writes when Redis is enabled (default: `true`) |
| `PORT` | Port to listen on (default: 8300) |
| `ARTIFACT_OUTPUT_DIR` | Directory where generated file outputs are written. Defaults to `/tmp/bci-query-engine/artifact-outputs`. |
| `ARTIFACT_DELIVERY_WORKER_ENABLED` | Enables durable delivery workers (default: `false`; enable explicitly only where the delivery schema and workflow are installed). |
| `ARTIFACT_DELIVERY_WORKERS` | Number of bounded delivery worker threads (default: `2`). |
| `ARTIFACT_DELIVERY_POLL_SECONDS` | Empty-queue poll interval (default: `1`). |
| `ARTIFACT_DELIVERY_LEASE_SECONDS` | Worker lease duration, refreshed before provider send (default: `1200`, minimum: `600`). |
| `ARTIFACT_DELIVERY_CONTROL_ROLES` | Comma-separated Security roles allowed to operate delivery batches. Empty fails closed. |
| `ARTIFACT_INTERNAL_TEST_RECIPIENTS` | Comma-separated fixed employee allowlist for internal-test batches. Empty fails closed. |
| `PDF_CHROMIUM_EXECUTABLE` | Optional path/name for the Chromium executable used for PDF rendering. |
| `PDF_RENDER_TIMEOUT_SECONDS` | Timeout for a single PDF render. Defaults to `120`. |
| `CSV_OUTPUT_MAX_ROWS` | Maximum rows accepted from a database-owned CSV contract. Defaults to `100000`. |
| `CSV_OUTPUT_MAX_BYTES` | Maximum generated CSV bytes. Defaults to `3145728` (3 MiB). |

See `.env.example` for a complete list.

Protected artifact routes require a valid signed internal token whose
`client_key` claim matches the requested artifact client. Tokens with a missing
or mismatched `client_key` are rejected before artifact write, render, or
execution logic runs.

For data views that implement authenticated scoping, Query Engine also requires
the token `sub` claim. For Nginx-protected requests, Security refreshes
Metadata roles and Nginx overwrites `X-Identity-Roles` with that authenticated
response before forwarding internally. Query Engine uses that fresh role set,
falling back to the signed token roles for direct service calls, and binds the
normalized context to the data transaction with:

```sql
SELECT set_config('bci.authenticated_subject', $1, true);
SELECT set_config('bci.authorized_roles', $2, true);
```

Both settings are transaction-local and come from the validated internal
security boundary. Data views can resolve opaque Metadata roles to client-owned
data scopes without storing user identities in the data database. Rendered
cache keys include SHA-256 hashes of the subject and normalized authorization
context, so a membership change or different role set cannot reuse another
scope's HTML.

## Interactive artifact data

Interactive artifacts can expose a database-owned query contract at:

```text
POST /artifacts/{client_key}/{artifact_key}/data
```

The JSON request body is opaque to Query Engine. For an artifact whose render
view is `{view_name}`, the client database defines `{view_name}_query(jsonb)`.
Query Engine authenticates the request, binds the trusted authorization
context, invokes that function with the unchanged JSON object, and returns its
JSON result unchanged.

The database function owns request validation and all client filtering,
sorting, pagination, calculation, and response-shape logic. Query Engine owns
only authorization, safe function resolution, request-size enforcement, and
freshness-aware Redis caching of the opaque request and response.

### Interactive Metadata queries

```text
POST /artifacts/{client_key}/{artifact_key}/metadata/{query_key}
```

Use this endpoint for report SQL that reads from the stack's Metadata
database. A trusted deployment registers each query on an active artifact
using [the Metadata query registry schema](docs/artifact-metadata-queries.sql).
The registry maps a stable query key to a schema-qualified PostgreSQL function
with signature `(jsonb) RETURNS jsonb` and an access policy. Grant the existing
Query Engine Metadata role read access to the registry and execution on the
approved functions. Registration and function ownership belong to the trusted
deployment role.

Query Engine checks the signed client and subject, resolves the artifact's
authorized roles, and enforces the registered policy. `artifact` uses the
standard artifact scope. `usage` and `access` also require live reporting
grants. For those policies, a viewer without the Bicycle admin assignment
is restricted to the client's audience. Register Usage Monitoring and user
access list queries with their corresponding policies.

The report function defines accepted filters, applies the supplied authorization
context, bounds its result, and returns only the fields needed by the report.
Use schema-qualified references in report SQL. Query Engine uses its existing
Metadata connection in a read-only transaction with a statement timeout. It
passes the request JSON as a parameter and does not cache the result.

### Data-load cache prewarming

An artifact whose interactive response is identical for every authorized user
may explicitly opt into shared query caching by defining
`{view_name}_query_cache_scope(jsonb)` and returning `shared` for the exact
supported request. Contracts without that function, or requests for which it
returns `identity`, retain the subject-and-role-scoped cache key.

After a client data load commits its report-ready state, the client Data
Integration service may call the service-only endpoint:

```text
POST /internal/artifacts/{client_key}/{artifact_key}/query-cache/prewarm
```

with the fixed opaque requests to cache. The endpoint accepts only the stack's
service token, requires every request to be explicitly declared `shared` by
the database contract, executes the canonical query function, and writes the
same freshness-aware Redis keys used by authenticated browser requests. It
returns only cache status and entry counts; it never returns artifact rows.
The load must fail if the declared cache entries cannot be rebuilt, so a
successful load is also evidence that the next dashboard request is warm.

Load-bound artifacts may additionally define `{view_name}_query_cache_policy()`
and return `{"refresh_mode":"prewarm_swap","ttl_seconds":0}`. Query Engine
writes every declared request into a new persistent generation before changing
the artifact's active-generation pointer. A failed query, Redis write, or
prewarm request leaves the prior generation active. After a successful swap,
requests that were not prewarmed rebuild lazily inside the new generation; the
previous generation is then cleanup-only and is never an availability
dependency.

A prewarm-swap policy can set `bind_freshness` to true. Each query key then
includes the artifact freshness timestamp. If it is unavailable, the engine
bypasses the cache. Prewarm callers supply a timezone-aware `expected_freshness`.
A superseded build cannot replace a newer generation. Bound queries may declare
a database statement timeout of 1–120 seconds through
`{view_name}_query_timeout_seconds()`. Use `set_filter_keys` only for top-level
string lists whose order and duplicates have no meaning. Normalisation applies
only to the cache key. SQL receives the original request and the existing
authorization and sharing rules still apply.

## Artifact static assets

Database-hosted web artifacts may publish immutable package-owned assets at:

```text
GET /artifacts/{client_key}/{artifact_key}/assets/{asset_path}
```

The authenticated route reads only active rows from `app.artifact_assets`,
returns the recorded media type, and emits a SHA-256 ETag plus a one-year
immutable private-cache policy. Asset URLs must therefore include a content
digest or version in their path. The client promotion package owns the asset
bytes and registry rows; Query Engine does not read client source directories
or expose a generic filesystem route.

## Development And Environment Setup

Use local source checks and synthetic fixtures for service development. Keep
client databases and client data loads on the secured host development stack.
The [orchestration onboarding guide](https://github.com/BicycleBi/bci-container-orch/blob/main/docs/deployment/client-onboarding-guide.md)
routes environment setup and development/deployment work. The
[service contract](docs/artifact-contract-and-examples.md) covers Query Engine data,
artifact, and execution examples.

Resolve service revisions, runtime allocation, authentication, and the installed
BCI Promote workflow from the requested client/environment. Use its reviewed
runtime or artifact package rather than a client-specific default Compose
recipe, port, seed script, or live-send command.

## Sibling repos required

```
../bci-postgres-service/
../bci-email-service/
../bci-container-orch/
../vault-credentials/
```
## Usage Monitoring System

When the common `monitoring.events` and `monitoring.request_spans` tables are
installed in a client Metadata database, Query Engine records a metadata-only
request/response span for protected routes. The span includes the authenticated
user name/email, route template, response status, elapsed time, artifact key,
run ID, and available database/render/cache timings. It never stores request
bodies, query/filter values, rendered HTML, response bodies, recipient data, or
credentials.

Dashboards can emit explicit, allowlisted interaction events through:

```text
POST /usage/interactions/{client_key}/{artifact_key}
```

The interaction contract accepts only a type, stable interaction key, status,
and optional duration/reason code. Monitoring writes are best-effort and run
outside the response path so an observability outage cannot break a dashboard.
`log.artifact_runs` remains the authoritative dashboard execution lifecycle and
is correlated to request spans by `run_id`.

### Client-Specific Reporting Integration

The following records an existing client integration and its source evidence.
Use the orchestration onboarding guide for new clients; these identities and
permissions are not defaults for another environment.

#### SRP usage and current-access reporting

The SRP usage summary requires an explicit live `usage:read` permission on
`artifact:srp:usage-monitoring-dashboard`. Wildcard artifact permissions and
role labels in an old token do not satisfy this additional reporting check.
The same check protects the new client-scoped endpoint:

`GET /artifacts/{client_key}/usage-monitoring-dashboard/access-summary?days=30&search=&offset=0`

This endpoint reports current security accounts, active/disabled state, current
direct/group role assignments, exact permission/resource scope, and per-account
request count and last activity in the selected 7/30/90-day period. It includes
accounts with no activity, no current grants, and expired historical assignments.
It does not return the expired assignments themselves. Central identities with
assignments to the requested client are included; other clients' assignments are
excluded. Search is a literal case-insensitive name/login substring (100-character
maximum). Pages contain 50 accounts; per-account grants are capped at 200 with an
explicit truncation flag. Both reporting responses use `Cache-Control: no-store`.

Access is current at the response timestamp, not historical for the selected
period. Counts are `null` when request monitoring is absent and zero only when
the monitoring relation exists but no matching requests were recorded. A missing
monitoring schema also produces `monitoring_available: false` on usage-summary.
Both summary routes are excluded from request aggregates. Usage is never used to
infer access. Permission scope does not expand report row-level restrictions or
prove successful SSO sign-in.

The assignment query mirrors the existing BCI Security metadata evaluator's
client and expiry checks. In that runtime, `security_groups.active` does not
invalidate an otherwise unexpired membership/role assignment; this report must
not silently hide those grants. Verify evaluator parity against the target
Security release before rollout. The new reporting check uses the active user's
stable subject, not a user-supplied identity or an email-domain/admin-name heuristic.

Source baseline: `origin/main` at `d0101e4` plus RF's usage summary commit
`5d0917402c80689dd8fe710e790edda0996f3efa`; existing SRP delivery/queue models are
preserved. The SRP artifact package and Dev preparation live in the SRP repository
under `deployment/artifacts/usage-monitoring-dashboard`. Source tests use only
synthetic identities and mocked metadata connections. They do not constitute
live PostgreSQL or secured-host acceptance.
