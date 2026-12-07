# CLAUDE.md — Docker commands, evidence scripts & observability (Step 6)

## Running the full system

```bash
bash scripts/init-env.sh                                    # once per machine: writes the git-ignored .env
docker compose up -d --build --wait                         # gateway on http://localhost:8080
docker compose --profile test run --rm --build test                 # monolith suite (services faked)
docker compose --profile test run --rm --build notifications-test   # real Postgres (test-db)
docker compose --profile test run --rm --build payments-test        # real Postgres (test-db)
bash deploy/keycloak/step3-evidence.sh   # stack must be up; real Keycloak tokens -> 200/401 table, ~70 s
PAYMENT_TIMEOUT_SECONDS=30 docker compose up -d --build --wait     # short saga timeout for the demo ...
PAYMENT_TIMEOUT_SECONDS=30 bash deploy/rabbitmq/step4-evidence.sh  # ... then RabbitMQ / DLQ / saga evidence, ~2-3 min
bash deploy/rabbitmq/amqp-robustness-evidence.sh   # consumers survive a broker restart mid-delivery + a DB blip, ~1-2 min
bash deploy/step5-evidence.sh                      # Step 5: faults 1-3 on POST /intents + the 5.3 race, ~30 s
bash deploy/step6-evidence.sh                      # Step 6: one trace across HTTP + RabbitMQ, logs, RED metrics, ~30-60 s
docker compose down -v
```

**Secrets live only in `.env`** (G3). `scripts/init-env.sh` writes it with random values and never
overwrites an existing one; `.env.example` (committed) lists the names. Every secret in
`docker-compose.yml` is `${NAME:?...}`, so compose refuses to start without `.env`. The realm import reads
`${KEYCLOAK_ADMIN_CLIENT_SECRET}` from the keycloak container's environment. In the apps, `secretEnv()` in
each `config.js` returns the env value; its fixed fallback is only for tests and `npm run dev`. With
`NODE_ENV=production` (the images) the services throw at start and the monolith exits from
`instrumentation.js` (not at import, because `next build` runs with `NODE_ENV=production` too). Postgres and
RabbitMQ take their password only when the volume is first created: after a new `.env`, `docker compose
down -v`. Evidence scripts read the RabbitMQ login from `.env` (or `RMQ_AUTH`). Never add a `${NAME:-default}`
for a secret.

## Evidence scripts

`step4-evidence.sh` is the Step 4 evidence: topology exists, events flow and queues drain, a booking
succeeds while RabbitMQ is stopped and its events arrive after the restart, a poison message lands in
`payments.events.dlq`, and an unpaid gateway booking is cancelled by the saga timeout (that case is
SKIPped unless the stack was started with a short `PAYMENT_TIMEOUT_SECONDS`); exit 0 = all PASS.
`SKIP_OUTAGE=1` skips the stop/start case.

`step5-evidence.sh` is the Step 5 evidence: the fault switch is not reachable through the gateway; a
gateway booking survives fault 1 (reply cut) and fault 2 (reply later than the timeout) with exactly one
intent; under fault 3 (down) it gets 503 after 3 retries, the order is compensated and the slot can be
booked again; and 10 copies of one `booking.completed` handled at once credit the wallet once (it warms
Payments' pool and pauses the payments container for ~1 s to make them race). It sets and always clears
the faults itself; exit 0 = all PASS. Its recorded output is in `docs/step5-resilience-evidence.md`.

`amqp-robustness-evidence.sh` checks the consumer hardening: with both service DBs paused (handlers
hang), RabbitMQ is restarted and the DBs resumed, so the handlers ack on closed channels — payments and
notifications must stay up and the events still be processed; then pay-db is stopped for a few seconds
while `booking.cancelled` arrives — it must be processed once the DB is back and nothing dead-lettered.
It pauses/stops containers itself; exit 0 = all PASS.

`step3-evidence.sh` is the Step 3 done-when evidence (forged / expired / wrong-audience tokens → 401
on both services, through the gateway); exit 0 = all PASS. Its recorded output and the rest of the
Step 3 report are in `docs/step3-security-evidence.md`. `.gitattributes` keeps `*.sh` at LF so the
script still runs from a Windows checkout.

## Compose services

Browse through the **gateway on :8080**. `:3000` is the monolith directly (debugging only — the
extracted routes don't exist there). Services: `gateway`, `edemand`, `notifications`, `payments`,
`notif-db`, `pay-db`, `keycloak` (:8081), `rabbitmq` (:5672, UI :15672), plus the `test` profile
(`test`, `test-db`, `notifications-test`, `payments-test`). `deploy/test-db-init.sql` creates
`notif_test` / `pay_test`.

Observability (Step 6, configs in `deploy/observability/`): `jaeger` (UI :16686; apps send OTLP/HTTP to
`http://jaeger:4318`, no OTel Collector), `prometheus` (:9090, scrapes `edemand:3000/api/metrics`,
`payments:4002/metrics`, `notifications:4001/metrics` every 5 s), `grafana` (:3001, `admin` / `GRAFANA_ADMIN_PASSWORD` from `.env`, anonymous Viewer; Prometheus + Jaeger datasources are
provisioned with uids `prometheus` / `jaeger`, dashboards load from
`deploy/observability/grafana/dashboards/*.json`). None of them is a `depends_on` of an app — tracing or
scraping being down must never fail a request. Grafana logs `plugin xychart is already registered` on
boot: a harmless Grafana 11.3 bug. Its Jaeger datasource "health" API says *Plugin unavailable* because
that datasource runs in the browser; use Explore, or `/api/datasources/proxy/uid/jaeger/api/services`.

## Tracing in the services (Step 6 / E2)

Both services start with
`node --import ./src/otel.js src/server.js` (Dockerfile `CMD` and `npm start`). `src/otel.js` — identical
in both services, keep it that way — registers OpenTelemetry's ESM loader hook (our code *imports*
express/pg, which a require-hook never sees) and starts the NodeSDK with the http, express and pg
instrumentations. Settings are the standard `OTEL_*` variables from the `x-otel-env` block in
`docker-compose.yml` (plus `OTEL_SERVICE_NAME` per service); `OTEL_SDK_DISABLED=true` turns it off.
`/health` and `/metrics` are not traced, and pg spans need a parent (`requireParentSpan`) so the
once-a-second outbox poll does not create a trace per tick. Tests import `src/app.js` directly and
never load `otel.js`. amqplib is deliberately **not** auto-instrumented: trace context crosses
RabbitMQ through the outbox and message headers (E4, below).

## Tracing in the monolith (Step 6 / E3)

`instrumentation.js` imports `lib/otel.js` first (nodejs
runtime only), which starts the NodeSDK with **no** auto-instrumentations: once a tracer is
registered, Next 14 itself makes the SERVER span per request (continuing an incoming `traceparent`),
the route-handler / render spans and a span per `fetch()`. Next does **not** put `traceparent` on
outgoing requests, so every call to a service goes through `withTraceHeaders()`
(`lib/http/trace.js`): `createIntent` and `getUpstreamJson()` (`lib/clients/upstream.js`). Without an
SDK (tests, `OTEL_SDK_DISABLED=true`) it writes nothing and the incoming `traceparent` is forwarded
as before. `createIntent` opens one CLIENT span per attempt (`POST /intents`, `edemand.attempt`,
ERROR status on a failed attempt), so Step 5 retries show up as sibling spans in Jaeger. A sampler
in `lib/otel.js` drops `/api/health`, `/api/metrics`, `/_next/*` and `favicon.ico`. better-sqlite3
has no instrumentation, so SQLite work is inside the route span, not its own. The three
`@opentelemetry/*` root deps must stay in `serverComponentsExternalPackages` (`next.config.js`):
bundled, they break, and Next's tracer must share the one `@opentelemetry/api` in `node_modules`.

## Tracing across RabbitMQ (Step 6 / E4)

One trace runs request → outbox → broker → consumer. The
outbox row keeps the W3C trace context of the transaction that wrote it: `events.trace_context`
(TEXT, JSON) via `insertEvent()` in the monolith, `outbox.trace_context` (JSONB) via
`repository.insertOutbox()` in Payments; NULL outside a trace (e.g. the saga sweeper). Because the
relay publishes later from a timer, the context must travel with the row. `publish()` in the shared
`amqp.js` opens a PRODUCER span `publish <type>` as a child of that stored context (a root span when
it is NULL) and puts its `traceparent` in the AMQP message `headers`. `handleDelivery()` opens one
CONSUMER span `process <type>` **per in-process attempt** (`edemand.attempt`, ERROR on a throw) as a
child of the header, and runs the handler inside it, so the handler's SQL spans and any event it writes
to its own outbox join the same trace (booking.cancelled → refund → `payment.refunded`). This is why
`instrumentation-amqplib` (suggested in `docs/STEPS.md`) is not used: it would parent the publish on
the relay's tick, not on the request. The envelope is unchanged — trace context is only in headers.
Without an SDK no header is written. Tests: `test/tracing.test.js` and
`services/payments/test/tracing.test.js` start a NodeSDK with an in-memory exporter
(`resourceDetectors: []`, or `SimpleSpanProcessor` exports late); `fakeBroker` messages carry
`properties.headers`.

## Log correlation (Step 6 / E5)

Every pino logger (`lib/logger.js`, `services/*/src/logger.js` —
same `correlation()` / `withRequestId()` logic in all three, the two service files identical) has a
`mixin` that adds `request_id`, `trace_id` and `span_id` from the active OpenTelemetry context; a
field the call passes itself wins. `request_id` is **W3C baggage**: `handle()` (monolith) and
`requestContext` (services) run the request inside `withRequestId()`, so it is injected with the trace
context into outgoing calls, the outbox `trace_context` column and the AMQP headers, and a consumer's
lines show the id of the request that caused the event. Log fields are snake_case (`request_id`); the
error **body** keeps `requestId` (API contract). One `"request"` line per HTTP request in all three
processes (the monolith writes it in `handle()`), except `/api/health`, `/api/metrics`, `/health`,
`/metrics`; one `"consumer: processed"` line per handled message. Responses carry **`X-Trace-Id`**
(open `http://localhost:16686/trace/<id>`) next to `X-Request-Id`. Lines outside a request or message
(boot, relay ticks) have neither; without an SDK only the explicit `request_id` fields remain.

## Metrics and the RED dashboard (Step 6 / E6)

`prom-client` (15.1.3, all three processes, default
registry). One histogram gives RED per service: `http_server_request_duration_seconds{method, route,
status_code}` — rate = `_count`, errors = `status_code=~"5..|aborted"`, duration = buckets. `route` is
a **pattern, never a raw path**: Express `req.baseUrl + req.route.path` in the services
(`measureRequests`, `src/metrics.js`, identical in both — keep it that way; no route matched →
`unmatched`; a reply that never finished, e.g. the Step 5 `drop_replies` fault → `aborted`), and the
App Router pattern rebuilt from path + params in the monolith (`routeOf()`, `lib/metrics.js`, recorded
by `handle()` — UI pages and Next's own 404s are not counted). `/health`, `/metrics`, `/api/health`,
`/api/metrics` are not counted. The consumers record `messaging_process_duration_seconds{queue, type,
outcome}` once per in-process attempt in the shared `amqp.js` (all three copies). Scrape targets:
services `GET /metrics` (never routed by the gateway), monolith `GET /api/metrics` (nginx answers 404
from outside). `prom-client` must stay in `serverComponentsExternalPackages` so the route bundles and
`instrumentation.js` (the consumer) share one registry; metrics are created with
`register.getSingleMetric(name) ?? new …` because a module can be evaluated once per Next bundle. The
dashboard is `deploy/observability/grafana/dashboards/red.json` (uid `edemand-red`,
`http://localhost:3001/d/edemand-red`, `$service` variable); the Prometheus datasource sets
`timeInterval: 5s` so `$__rate_interval` matches the 5 s scrape. Grafana provisioning is read-only
(`allowUiUpdates: false`): edit the JSON in the repo, then `docker compose restart grafana`. Tests:
`test/metrics.test.js`, `services/*/test/metrics.test.js`; `call()` takes a `path` option for code that
reads the pathname.

## Contract tests — Pact (Step 6 / E7)

Consumer-driven contracts edemand → payments and edemand →
notifications, no Pact Broker. **Consumer** (repo root): `npm run test:pact` runs
`test/contracts/*.pact.test.js` — the real `lib/clients/` functions against a Pact mock server on fixed
ports (4802 payments, 4801 notifications; `test/contracts/env.js` must be imported first because config
reads the URLs at import) — and writes `pacts/edemand-{payments,notifications}.json` (git-ignored; each
file is deleted and rewritten per run, since Pact merges into an existing file). A response lists only
the fields the monolith reads. Tokens in a contract are placeholders `Bearer <role>-<id>`. **Providers**:
`npm run test:pact` in `services/<name>` (needs `DATABASE_URL`, reads `PACT_DIR`, default `<repo>/pacts`)
replays the pact against `createApp()` on a real Postgres; `requestFilter` swaps the placeholder for
`tokenFor(role, id)` and sets the service's internal token; state handlers set the state up through the
service's own endpoints where possible (`/internal/events`, `POST /intents`). Pact only logs a state
handler that throws and verifies anyway, so the verify tests collect those errors and fail on them.
Provider state names are part of the contract — rename one on both sides. These tests open sockets and
are **not** in `npm test`. CI: `.github/workflows/contracts.yml` (consumer job → `pacts` artifact → one
job per provider with a Postgres service), every job in `container: node:20-bookworm`. Locally:
**`docker compose down` first** (STEPS 6.5: memory), then
`act pull_request -W .github/workflows/contracts.yml -P ubuntu-latest=node:20-bookworm --artifact-server-path /tmp/act-artifacts`.
**Pact is pinned to 16.5.0** (devDependency in all three packages, pact-core 19.2.0): 17.x requires
Node ≥ 22, like the OpenTelemetry pin below.

**OpenTelemetry versions are pinned to the last line that supports Node 20**: `@opentelemetry/api`
1.9.1, SDK packages 0.223.2, `instrumentation-express` 0.71.0, `instrumentation-pg` 0.76.0 — in the
monolith and both services. From SDK 0.300 on they require Node ≥ 22.15 — do not bump them without
moving every Dockerfile and `.nvmrc` to Node 22.

## Build & runtime notes

**Always pass `--build`.** There is no source bind-mount (only `gateway/nginx.conf` is mounted):
each Dockerfile `COPY`s the source into the image at build time. Without `--build`, an existing image
is reused and the container silently runs the **pre-edit code**. `edemand` is a production
`next build`, so there is no hot-reload. Note the root `.dockerignore` excludes `services/`,
`gateway/` and `deploy/` — the services build from their own context.

On Docker Desktop (Windows/macOS) the engine only runs while the app is open — a
`failed to connect to the docker API` error means Docker Desktop isn't running, not a broken CLI.

## Gotchas

- **Gateway 502 after rebuilding a service.** nginx resolves `edemand` / `payments` / `notifications`
  to container IPs once, at its own start. `docker compose up -d --build payments` recreates the
  container with a new IP and the gateway keeps proxying to the old one (`connect() failed (111:
  Connection refused)` in its log → 502). Fix: `docker compose restart gateway` after recreating any
  upstream (or bring the whole stack down and up).
