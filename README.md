# Bangkok Homeservice — DES428 capstone, Team 5 (imppb)

> Formerly **eDemand**. Only the course-facing name changed: inside the code the service, the
> database file, the seed logins and the password below still say `edemand` / `eDemand`.

A home-services marketplace, migrated from one Next.js + SQLite monolith to three services behind an
nginx gateway: the monolith remnant, **Payments & Wallet** and **Notifications**, each with its own
database, Keycloak for tokens, RabbitMQ for events, and Jaeger / Prometheus / Grafana to watch it.
The architecture dossier is [`docs/dossier.md`](docs/dossier.md); who owns what is in
[`OWNERS.md`](OWNERS.md). The Step sections below explain each part; the original monolith's own
documentation follows from "What it is".

## Quick start

**One command** (Docker with Compose v2, about 8 GB for Docker; ports 8080, 8081, 3000, 3001, 5672,
15672, 9090 and 16686 free):

```bash
bash scripts/init-env.sh && docker compose up -d --build --wait
```

`scripts/init-env.sh` writes `.env` with fresh random secrets for this machine (internal token, webhook
secret, Keycloak client secret and admin password, Postgres, RabbitMQ and Grafana passwords). `.env` is
git-ignored: no secret is in a committed file, and `.env.example` lists the names only. Compose refuses to
start without it. Running the script again keeps the existing `.env`. `--wait` returns when every health
check passes. Always pass `--build`: the images contain a copy of the source, so without it an old image
runs old code.

**Reset to first boot** (every database, queue and trace starts empty; the first booking is order 8001
again):

```bash
docker compose down -v
docker compose up -d --build --wait
```

New secrets as well: `docker compose down -v && rm .env`, then the one command again (`down -v` matters:
Postgres and RabbitMQ take a password only when their volume is first created).

**Open it**

| Address | What | Login |
|---|---|---|
| http://localhost:8080 | the shop, through the gateway (the only way in) | seeded logins below |
| http://localhost:8081/admin | Keycloak console | `admin` / `KEYCLOAK_ADMIN_PASSWORD` from `.env` |
| http://localhost:15672 | RabbitMQ management | `RABBITMQ_USER` / `RABBITMQ_PASSWORD` from `.env` |
| http://localhost:16686 | Jaeger (traces) | none |
| http://localhost:3001/d/edemand-red | Grafana RED dashboard | none (viewer); `admin` / `GRAFANA_ADMIN_PASSWORD` from `.env` to edit |
| http://localhost:9090/targets | Prometheus scrape targets | none |

**Seeded logins** (password for all: `eDemand-2026!`)

| Role | Login |
|---|---|
| customer | `nong@example.com`, `somchai@example.com`, `aom@example.com` |
| provider (approved) | `sparkle@example.com`, `fixit@example.com` |
| provider (pending approval) | `glow@example.com` |
| admin | `admin@edemand.test` |

## The four demo scripts

Each script talks to the running stack through the gateway, prints one row per check, and ends with
`PASS` (exit 0) or `FAIL` (exit 1). Each books its own slots on a random future day, so they can be run
again and in any order. They need bash, curl, node and Docker Compose; beat 3 also needs openssl.

| Beat | Command | Shows | Time |
|---|---|---|---|
| 1 happy path | `bash scripts/beat1-happy-path.sh` | one booking paid and completed, across every boundary (B1–B8 on the dossier's map) | ~15 s |
| 2 failure recovery | `bash scripts/beat2-failure-recovery.sh` | `POST /intents` survives a cut reply, a late reply and a down Payments, with exactly one intent each time | ~30 s |
| 3 auth rejection | `bash scripts/beat3-auth-rejection.sh` | forged, wrong-audience and expired tokens get 401 from all three apps; the BOLA attack gets 403 | ~65 s (`SKIP_EXPIRY=1`: ~5 s) |
| 4 find the trace | `bash scripts/beat4-find-the-trace.sh [trace id]` | one request as one trace in Jaeger across HTTP and RabbitMQ, the same id in all three apps' logs | ~20 s |

**Expected output.** Recorded on 2026-12-05 after `docker compose down -v` and a fresh boot, running
beats 1 → 3 in order (beat 1 gets order 8001); beat 4 is from a second run on the same stack. Days, order
ids after 8001, request ids, trace ids and times differ on every run; the rows and their `PASS` do not.

<details><summary>Beat 1 · happy path</summary>

```text
== Beat 1 · happy path: one booking across every boundary   (gateway http://localhost:8080, day 2027-02-06)

B1 B4  customer logs in (monolith asks Keycloak)               PASS  nong@example.com
B1 B4  provider logs in                                        PASS  sparkle@example.com
B4     catalog: service 2                                      PASS  Sofa Shampoo
B5 B6  book with gateway payment: order + intent               PASS  201, order 8001, gateway_ref SIM-PI-f7f4d09a-b2…
B8     the intent lives in pay_db, exactly once                PASS  1 row in payment_intents
B2 B5  customer pays (Payments checks they own the intent)     PASS  payment.succeeded → outbox
B7     payment.succeeded → monolith marks the order paid     PASS  order 8001 payment_status=paid
B4     provider confirms, starts, completes with the OTP       PASS  confirm 200, start 200, complete 200
B2 B7  booking.completed → RabbitMQ → wallet credited once PASS  1 payout_credit for 8001, balance 54570
B3 B7  customer's notifications for the order                  PASS  4 message(s) about order 8001

   booking trace:   http://localhost:16686/trace/8f494e8587573301080e5200f3a242f9
   complete trace:  http://localhost:16686/trace/65751dadddc2b849c71abafff1a8e7d6
   (or: bash scripts/beat4-find-the-trace.sh 65751dadddc2b849c71abafff1a8e7d6)

PASS
```
</details>

<details><summary>Beat 2 · failure recovery</summary>

```text
== Beat 2 · failure recovery: POST /intents survives three faults   (gateway http://localhost:8080, day 2027-01-28)

the fault switch is not reachable through the gateway          PASS  404
   fault 1: Payments will save the next intent, then cut the connection
fault 1 drop: retried with the same key, saved once            PASS  201, order 8002, 1 intent, 1 retry
   fault 2: Payments will save the next intent, then answer after 3 s (the timeout is 2 s)
fault 2 delay: timed out, retried, saved once                  PASS  201, order 8003, 1 intent, 1 retry
   fault 3: Payments will answer 503 to every POST /intents for 30 s
fault 3 down: 503 after the retries, order compensated         PASS  503 after 1s, order 8004 cancelled, 0 intents, 3 retries
   Payments is back
fault 3 down: the released slot is booked again                PASS  201, order 8005, the same 13:00 slot on 2027-01-28

PASS
```
</details>

<details><summary>Beat 3 · auth rejection</summary>

```text
== Beat 3 · auth rejection: every app checks the token itself   (gateway http://localhost:8080, user sparkle@example.com)

   valid token        aud=["edemand-api","payments-api","notifications-api"]
   wrong-audience     aud=(none)
   forged (payload)   app_id 1 → 2, original signature kept
   forged (key)       same claims, signed by an attacker's RSA key

payments      valid token (control)                            PASS  200
notifications valid token (control)                            PASS  200
monolith      valid token (control)                            PASS  200
payments      no token                                         PASS  401 missing bearer token
notifications no token                                         PASS  401 missing bearer token
monolith      no token                                         PASS  401 missing bearer token
payments      forged: payload edited                           PASS  401 invalid token: signature verification failed
notifications forged: payload edited                           PASS  401 invalid token: signature verification failed
monolith      forged: payload edited                           PASS  401 invalid token: signature verification failed
payments      forged: attacker's key                           PASS  401 invalid token: signature verification failed
notifications forged: attacker's key                           PASS  401 invalid token: signature verification failed
monolith      forged: attacker's key                           PASS  401 invalid token: signature verification failed
payments      wrong audience                                   PASS  401 invalid token: missing required "aud" claim
notifications wrong audience                                   PASS  401 invalid token: missing required "aud" claim
monolith      wrong audience                                   PASS  401 invalid token: missing required "aud" claim

   BOLA (broken object-level authorization) on GET /api/jobs/:id, fixed in PR #5
monolith      owner reads their own job 1                      PASS  200
monolith      another customer reads job 1                     PASS  403 you do not own this job

payments      60 s token, still valid                          PASS  200
notifications 60 s token, still valid                          PASS  200
monolith      60 s token, still valid                          PASS  200
   waiting 61s for that token to expire ...
payments      the same token, expired                          PASS  401 invalid token: "exp" claim timestamp check failed
notifications the same token, expired                          PASS  401 invalid token: "exp" claim timestamp check failed
monolith      the same token, expired                          PASS  401 invalid token: "exp" claim timestamp check failed

PASS
```
</details>

<details><summary>Beat 4 · find the trace</summary>

```text
== Beat 4 · find the trace   (gateway http://localhost:8080, jaeger http://localhost:16686, day 2027-03-26)

   POST /api/bookings → 201, order 8008
   X-Request-Id: 909b6ffe86242ef1fb87700a6001b007
   X-Trace-Id:   a0e74d81dc8d3c78c989836b4d13d2b0

     0 ms  edemand  POST /app/api/bookings/route  (43.6 ms)
     6 ms    edemand  executing api route (app) /app/api/bookings/route  (36.1 ms)
    16 ms      edemand  POST /intents  (24.6 ms)
    16 ms        edemand  fetch POST http://payments:4002/intents  (23.7 ms)
    25 ms        payments  POST /intents  (14.3 ms)
    34 ms          payments  request handler - /intents  (5.9 ms)
    35 ms            payments  pg.query:INSERT pay_db  (2.9 ms)
   831 ms      edemand  publish booking.status_changed  (13.2 ms)

seam 1 (HTTP): booking = one trace, edemand → payments       PASS  http://localhost:16686/trace/a0e74d81dc8d3c78c989836b4d13d2b0

   POST /api/bookings/8009/complete → 200
   X-Trace-Id:   2524f5ed5e470ceb12de74d3dedc8724

     0 ms  edemand  POST /app/api/bookings/[id]/complete/route  (3.9 ms)
     2 ms    edemand  executing api route (app) /app/api/bookings/[id]/complete/route  (2.0 ms)
   366 ms      edemand  publish booking.completed  (4.7 ms)
   369 ms        notifications  process booking.completed  (7.6 ms)
   369 ms          notifications  pg.query:BEGIN notif_db  (0.5 ms)
   370 ms          notifications  pg.query:INSERT notif_db  (2.6 ms)
   371 ms      edemand  publish booking.status_changed  (2.9 ms)
   373 ms          notifications  pg.query:INSERT notif_db  (1.1 ms)
   374 ms          notifications  pg.query:COMMIT notif_db  (2.8 ms)
   375 ms        notifications  process booking.status_changed  (13.6 ms)
   376 ms        payments  process booking.completed  (9.0 ms)
   378 ms          payments  pg.query:BEGIN pay_db  (0.4 ms)
   379 ms          payments  pg.query:INSERT pay_db  (1.1 ms)
   380 ms          payments  pg.query:INSERT pay_db  (1.0 ms)
   382 ms          payments  pg.query:INSERT pay_db  (2.1 ms)
   384 ms          payments  pg.query:COMMIT pay_db  (0.7 ms)
   388 ms          notifications  pg.query:INSERT notif_db  (0.5 ms)
   388 ms          notifications  pg.query:INSERT notif_db  (0.4 ms)
   388 ms          notifications  pg.query:BEGIN notif_db  (0.1 ms)
   389 ms          notifications  pg.query:COMMIT notif_db  (0.2 ms)

seam 2 (RabbitMQ): complete = one trace into both consumers    PASS  http://localhost:16686/trace/2524f5ed5e470ceb12de74d3dedc8724

   docker compose logs edemand payments notifications | grep '"trace_id":"2524f5ed5e470ceb12de74d3dedc8724"'
   edemand       request_id=64221cdcf1fcc9f73bce9e8a1e2f603e msg="request" POST /api/bookings/8009/complete
   payments      request_id=64221cdcf1fcc9f73bce9e8a1e2f603e msg="consumer: processed" type=booking.completed
   notifications request_id=64221cdcf1fcc9f73bce9e8a1e2f603e msg="consumer: processed" type=booking.status_changed
the trace id is in the logs of all three apps                  PASS
Prometheus counts the route as a pattern                       PASS  /api/bookings/[id]/complete: 3 request(s)
   RED dashboard: http://localhost:3001/d/edemand-red

PASS
```
</details>

The longer evidence scripts behind each step (`deploy/step2-evidence.sh`, `deploy/keycloak/step3-evidence.sh`,
`deploy/rabbitmq/step4-evidence.sh`, `deploy/step5-evidence.sh`, `deploy/step6-evidence.sh`) are described in
the Step sections below.

---

## Step 6 — Area E: Observability and contract tests

One request can now be followed across every service, as one trace and one id in the logs, and each
service has a RED dashboard. Consumer-driven contracts pin the monolith → service boundaries in CI.
Full report: [`docs/step6-observability-evidence.md`](docs/step6-observability-evidence.md).

```
apps ──OTLP/HTTP──▶ jaeger :16686          (traces; no OTel Collector)
apps ◀──scrape 5 s── prometheus :9090 ◀── grafana :3001 (RED dashboard, anonymous Viewer)
```

| | What it does |
|---|---|
| Traces (E2, E3) | Both services: OpenTelemetry NodeSDK with http, express and pg instrumentation (`src/otel.js`). Monolith: Next 14's own spans plus `withTraceHeaders()` on every call to a service; `createIntent` opens one CLIENT span **per attempt**, so Step 5 retries show as sibling spans |
| Across RabbitMQ (E4) | The outbox row stores the W3C trace context of the transaction that wrote it (`events.trace_context`, `outbox.trace_context`); `publish()` opens a PRODUCER span from it and puts `traceparent` in the AMQP headers; each consumer attempt is a CONSUMER span. request → outbox → broker → consumer is one trace |
| Logs (E5) | Every log line in all three processes carries `request_id`, `trace_id`, `span_id`; `request_id` travels as W3C baggage, so a consumer's lines show the id of the request that caused the event. Responses carry `X-Trace-Id` |
| Metrics (E6) | `prom-client` in all three: `http_server_request_duration_seconds{method, route, status_code}` (route is a **pattern**, never a raw path) and `messaging_process_duration_seconds{queue, type, outcome}` per consumer attempt. Dashboard `edemand-red`: per service, per route, per consumer |
| Contracts (E7) | Pact: edemand → payments (`POST /intents` 201 then 200 for the same order, `GET /api/provider/wallet`) and edemand → notifications (`GET /api/notifications`, with and without data). Providers verify against the real app on real Postgres. No Pact Broker: pact files pass between CI jobs as an artifact |

**Open it**

| | URL |
|---|---|
| Jaeger | http://localhost:16686 — or `http://localhost:16686/trace/<X-Trace-Id>` from any response |
| Grafana | http://localhost:3001/d/edemand-red (no login; `admin` / `GRAFANA_ADMIN_PASSWORD` from `.env` to edit) |
| Prometheus | http://localhost:9090/targets — three targets, all `UP` |

Tracing and scraping are best-effort: no app `depends_on` Jaeger or Prometheus, and
`OTEL_SDK_DISABLED=true` turns tracing off. Jaeger keeps at most 5,000 traces in memory, Prometheus one
day; both start empty after `docker compose down`.

**Evidence script** (one booking and one completed job through the gateway; checks each is one trace
in Jaeger across HTTP and RabbitMQ, that the trace id is in all three services' logs, the RED metrics in
Prometheus and the Grafana dashboard; exit 0 = all PASS):

```bash
docker compose up -d --build --wait
bash deploy/step6-evidence.sh          # ~30-60 s
```

**Tests and contracts**

```bash
node --test test/tracing.test.js test/metrics.test.js      # trace across the outbox, log fields, metrics
npm run test:pact                                          # consumer: writes pacts/edemand-*.json
docker compose --profile test up -d --wait test-db         # providers need Postgres:
(cd services/payments      && DATABASE_URL=postgres://postgres:postgres@localhost:<port>/pay_test   npm run test:pact)
(cd services/notifications && DATABASE_URL=postgres://postgres:postgres@localhost:<port>/notif_test npm run test:pact)
```

**CI with act** (`.github/workflows/contracts.yml`: consumer job → `pacts` artifact → one job per
provider with a Postgres service). Stop the stack first, it needs the memory:

```bash
docker compose down
act pull_request -W .github/workflows/contracts.yml \
  -P ubuntu-latest=node:20-bookworm --artifact-server-path /tmp/act-artifacts
```

---

## Step 5 — Area D: Resilience

The one synchronous call left, Booking → Payments `POST /intents`, now survives a slow, cut-off or
down Payments. Payments has fault switches to prove it, and the race on the wallet credit is shown
broken, then fixed. Full report: [`docs/step5-resilience-evidence.md`](docs/step5-resilience-evidence.md).

| | What it does |
|---|---|
| `lib/clients/payments.js` | each attempt times out after 2 s; network error, timeout or 5xx is retried up to 3 times with full-jitter exponential backoff, **always with the same `Idempotency-Key` (= `order_id`)**, so a retry after a lost reply gets the stored intent (200) instead of a second one. A 4xx is not retried. All attempts failed ⇒ Booking compensates (order cancelled, slots released, `booking.cancelled`) and answers 503 |
| Payments fault switches | `drop` (commit the intent, then cut the connection), `delay` (commit, then answer late), `down` (503 before writing). Set by `FAULT_*` env at boot or `GET`/`POST`/`DELETE /internal/faults` (internal token, not routed by the gateway, values bounded) |
| 5.3 race | `booking.completed` delivered concurrently: check-then-insert dedupe credits the wallet 5–6× (commit "Race demo (5.3), step 1" in the Step 5 PR); the PRIMARY KEY + `ON CONFLICT` in the credit's transaction credits it once ("… step 2"). Guarded by `services/payments/test/race.test.js` |

**Configuration**

| Variable | Where | Default | Meaning |
|---|---|---|---|
| `PAYMENTS_TIMEOUT_MS` | monolith | `2000` | per-attempt timeout of `POST /intents` |
| `PAYMENTS_MAX_RETRIES` | monolith | `3` | retries after the first attempt |
| `PAYMENTS_BACKOFF_BASE_MS` / `PAYMENTS_BACKOFF_CAP_MS` | monolith | `200` / `2000` | full-jitter backoff |
| `FAULT_DROP_REPLIES`, `FAULT_DELAY_REPLIES`, `FAULT_DELAY_MS`, `FAULT_DOWN_MS` | payments | `0` (off) | fault switches at boot |

**Evidence script** (fault switch hidden from the gateway, faults 1–3 on a real gateway booking, the
5.3 race over RabbitMQ; exit 0 = all PASS):

```bash
docker compose up -d --build --wait
bash deploy/step5-evidence.sh          # ~30 s
```

---

## Step 4 — Area C: Outbox, RabbitMQ and saga

Step 2 moved events between services with an HTTP relay. Step 4 replaces that transport with
**RabbitMQ**: every service still writes its event to its own outbox in the same transaction as the
state change, a relay **publishes it with publisher confirms**, and every consumer reads from its own
durable queue and applies each message **exactly once**.

```
 monolith (SQLite)            payments (pay_db)          notifications (notif_db)
 state change + events row    state change + outbox row
        │ relay: publish + confirm, THEN mark processed       │
        ▼                                ▼                    │
   ┌────────────────── RabbitMQ  exchange "edemand.events" (topic) ──────────────────┐
   │  routing key = event type                                                       │
   └──┬───────────────────────────┬──────────────────────────┬───────────────────────┘
      ▼                           ▼                          ▼
 booking.events             payments.events          notifications.events
 (monolith consumer)        (payments consumer)      (notifications consumer)
      │ fails 3×                  │ fails 3×                 │ fails 3×
      ▼                           ▼                          ▼
 booking.events.dlq         payments.events.dlq      notifications.events.dlq
```

**What changed**

| | Before (Step 2, HTTP) | After (Step 4, RabbitMQ) |
|---|---|---|
| Relay | `POST /internal/events` to every subscriber, then mark processed | `publish` on a **confirm channel** (`persistent: true`), mark processed only after the broker confirms — at-least-once, in outbox order |
| Delivery config | `EVENT_SUBSCRIBERS` (list of URLs) | `AMQP_URL` |
| Consumers | HTTP handler per service | one durable queue per service, **manual ack after the DB transaction commits** |
| Dedupe | `inbox_events` / `processed_events` keyed by `(source, event_id)` | `processed_messages(message_id PRIMARY KEY)` in all three databases, `message_id = "<source>:<event id>"` (the AMQP `messageId`) |
| Ratings | recomputed inside the monolith's relay | recomputed by the monolith's own consumer of `review.created` |
| Poison messages | blocked the relay / retried forever | dead-lettered once the delivery limit (`x-delivery-limit: 3`) is exceeded |

The HTTP `/internal/events` endpoints still exist (service tests use them), but no relay calls them
any more. `INTERNAL_TOKEN` is still used by the synchronous `POST /intents` call.

### Topology

Every process asserts the whole topology on start-up (`assertTopology` in `lib/amqp/connection.js`
and each service's `src/amqp.js`), so a message is never published before its queue exists.

| Queue | Consumer | Bound routing keys |
|---|---|---|
| `payments.events` | payments | `booking.completed`, `booking.cancelled` |
| `booking.events` | monolith (Booking + Catalog/Provider rating) | `payment.succeeded`, `payment.refunded`, `review.created` |
| `notifications.events` | notifications | `booking.status_changed`, `booking.completed`, `bid.accepted`, `review.created`, `provider.approved`, `payment.succeeded`, `payment.refunded` |

All queues are **quorum queues** with `x-delivery-limit: 3` and `x-dead-letter-exchange: edemand.dlx`.
Each has a dead-letter queue named `<queue>.dlq`, bound to the `edemand.dlx` direct exchange with the
queue name as routing key.

| Event | Producer | Effect |
|---|---|---|
| `booking.completed` | monolith | **Payments** credits the provider wallet (gateway) or books commission owed (COD); Notifications messages the customer |
| `booking.cancelled` | monolith | **Payments** refunds a settled intent or voids an unpaid one; `reason` is `customer_cancelled`, `payment_unavailable`, `payment_timeout` or `late_payment` |
| `payment.succeeded`, `payment.refunded` | payments | **Booking** flips `orders.payment_status`; Notifications messages the customer |
| `review.created` | monolith | the monolith consumer recomputes the service and provider rating aggregates; Notifications messages the provider |
| `booking.status_changed`, `bid.accepted`, `provider.approved` | monolith | Notifications |

### Relay and consumers

- **Relay** (`lib/outbox/relay.js`, `services/payments/src/relay.js`): reads unprocessed outbox rows in
  id order, publishes each and waits for the broker's confirm, then marks it processed. The first
  failure stops the pass, so order is preserved and nothing is marked sent that the broker did not
  accept. If RabbitMQ is down, requests still succeed and events wait in the outbox.
- **Consumer** (`startConsumer` in each `amqp.js`): `prefetch(10)`, manual ack. The handler runs one
  transaction that inserts the `processed_messages` row **and** applies the effect; a duplicate hits the
  primary key, is a no-op and is acked. Any thrown error is a `nack` with requeue; once the delivery limit
  is exceeded the broker moves the message to the `.dlq`. (The evidence script and
  `docs/step4-evidence.md` record the observed number of attempts.) The consumer reconnects every 2 seconds if the connection drops.

### Saga (Booking orchestrates)

| Step | Action | Compensation | Status |
|---|---|---|---|
| 1 | Create the order and `slot_holds` (one transaction) | cancel the order, release the slots | done |
| 2 | Payments `POST /intents` (sync, `Idempotency-Key = order_id`) | Payments down ⇒ order cancelled, slots released, 503 | done |
| 3 | `payment.succeeded` marks the order paid | `booking.cancelled` makes Payments refund or void | done |
| timeout | not paid within `PAYMENT_TIMEOUT_SECONDS` (default 900) ⇒ the sweeper (`lib/outbox/saga.js`, every `SWEEP_INTERVAL_MS`) cancels the order, releases the slots and emits `booking.cancelled` (`reason: payment_timeout`) so Payments voids the intent | cancel + release slots | done |
| late payment | `payment.succeeded` arrives after the order was cancelled ⇒ Booking records it as paid and emits `booking.cancelled` (`reason: late_payment`); Payments' conditional refund then emits `payment.refunded` and the order ends `refunded` | automatic refund | done |

The timeout only fires while `payment_status = 'pending'`, and the guard re-reads the order inside the
write lock, so a payment that lands first always wins over the timeout. Payments' refund and void
transitions are conditional, so a repeated `booking.cancelled` is harmless.

### Run it

```bash
docker compose up -d --build --wait      # now also starts RabbitMQ
# RabbitMQ management UI: http://localhost:15672   (RABBITMQ_USER / RABBITMQ_PASSWORD from .env)
npm test                                 # monolith suite: in-memory DB, fake broker, no sockets
docker compose --profile test run --rm --build payments-test
docker compose --profile test run --rm --build notifications-test
docker compose down -v
```

**Configuration**

| Variable | Where | Default | Meaning |
|---|---|---|---|
| `AMQP_URL` | monolith, payments, notifications | `amqp://guest:guest@localhost:5672` (`…@rabbitmq:5672` in compose) | RabbitMQ connection |
| `PAYMENT_TIMEOUT_SECONDS` | monolith | `900` | unpaid gateway bookings are cancelled after this long |
| `SWEEP_INTERVAL_MS` | monolith | `5000` | how often the saga sweeper looks for expired bookings |
| `RELAY_INTERVAL_MS` | monolith, payments | `1000` | how often each relay publishes pending outbox rows |

**Evidence script** (topology, event flow, broker outage, poison message → DLQ, saga timeout; exit 0 =
all PASS):

```bash
PAYMENT_TIMEOUT_SECONDS=30 docker compose up -d --build --wait
PAYMENT_TIMEOUT_SECONDS=30 bash deploy/rabbitmq/step4-evidence.sh     # ~2-3 minutes
```

`SKIP_OUTAGE=1` skips the stop/start-RabbitMQ case; the timeout case is skipped unless the stack was
started with a short `PAYMENT_TIMEOUT_SECONDS`.

**Try it: events survive a broker outage**

```bash
docker compose stop rabbitmq        # book a service at http://localhost:8080 — it still succeeds
docker compose start rabbitmq       # within seconds the queued events are published and consumed
```

In the management UI the **Ready** count of each queue returns to 0 once its consumer has applied the
messages.

### Tests added or changed in Step 4

- `test-helpers/fakeServices.js` provides `fakeBroker`: an in-memory stand-in whose `channel.publish`
  has the same signature as amqplib's confirm channel (so the real relay and `publish()` run
  unchanged) and a `consume()` that simulates ack / nack / redelivery / dead-lettering.
- `test/reviews-outbox.test.js`: a broker outage leaves events in the outbox; the relay publishes but the
  rating stays stale until the **consumer** runs; a redelivered `review.created` is a no-op; a second
  relay pass publishes nothing.
- `test/saga.test.js`: an unpaid gateway booking is cancelled after the timeout (slots released,
  `booking.cancelled` with `reason: payment_timeout`, the slot can be booked again); a paid booking is
  never expired; a late `payment.succeeded` after a cancel is recorded as paid, triggers a second
  `booking.cancelled` (`late_payment`), is a no-op when redelivered, and ends `refunded`.
- `services/payments/test/payments.test.js`: relay publishes in order, once, with
  `messageId = "payments:<id>"`, and publishes nothing while the broker is down.
- The existing duplicate and race tests for the wallet credit (`booking.completed` delivered more than
  once, even concurrently) keep covering exactly-once effects in Payments.

---

## Step 3 — Area B: Security (Keycloak, per-service token checks, BOLA)

Keycloak is the only token issuer; the shared HS256 secret is gone. Every process checks every token
itself — the gateway only routes. Full report: [`docs/step3-security-evidence.md`](docs/step3-security-evidence.md).

| | What it does |
|---|---|
| Keycloak (:8081) | realm `edemand` imported from `deploy/keycloak/edemand-realm.json`: the 7 seed users (same password), login client `web`, audiences `edemand-api` / `payments-api` / `notifications-api`, and the evidence-only clients `aud-test` (no API audience) and `expiry-test` (60 s tokens) |
| Token check, all three processes | RS256 signature against the realm's JWKS, `iss`, **its own** `aud`, `exp`. Bad token → **401**; Keycloak unreachable → **503** |
| Login / registration | the existing login routes and `edemand_token` cookie are kept; login is a Direct Access Grant to Keycloak. Registration inserts the monolith row, then creates the Keycloak user; if Keycloak refuses, the row is deleted again (compensation) |
| Ownership | every owner check compares `(role, app_id)` — ids repeat across roles. A provider reads only their own wallet; a customer only their own transactions, intents and notifications |
| BOLA fix (3.5) | `GET /api/jobs/:id` returned any job to any logged-in user. Now: a customer sees only their own jobs, a provider open jobs or jobs they bid on, an admin all; anything else is **403**. Attack and fix in `test/bola.test.js` |

**Evidence script** (real Keycloak, through the gateway: valid, missing, forged ×2, wrong-audience and
expired tokens on all three processes; 21 cases, exit 0 = all PASS):

```bash
docker compose up -d --build --wait
bash deploy/keycloak/step3-evidence.sh   # ~70 s (waits for the 60 s token to expire)
```

---

## Step 2 — Area A: Notifications + Payments extracted, behind a gateway

```
Browser / curl ──▶ nginx gateway :8080
                     ├─ = /api/notifications, ^~ /api/notifications/ ───────────▶ notifications svc :4001 (Express, Postgres notif_db)
                     ├─ ^~ /api/payments/, = /api/provider/wallet,
                     │  = /api/customer/transactions ───────────────────────────▶ payments svc :4002 (Express, Postgres pay_db + outbox)
                     ├─ ^~ /api/internal/  → 404 (service-to-service only)
                     └─ everything else ─────────────────────────────────────────▶ monolith :3000 (Next.js, SQLite + events outbox)
```

The gateway forwards `X-Request-Id` (minting one if absent) and `traceparent`; every service echoes
and logs them, and the monolith passes them on when it calls Payments or renders a page that reads a
service.

**What moved**

| | Before (monolith) | After |
|---|---|---|
| `notifications` table | SQLite | `notif_db` (notifications svc) |
| `payment_intents` (+ new `customer_id`, `provider_id`), `transactions`, `provider_wallets`, `webhook_events` | SQLite | `pay_db` (payments svc) |
| place gateway booking | intent inserted in the booking tx | booking tx commits, then **sync** `POST /intents` (`Idempotency-Key = order_id`); `gateway_ref` copied onto `orders`. Step 5: 2 s timeout per attempt, up to 3 retries with jittered backoff, same key every time. Payments still down ⇒ order cancelled again (compensation) + 503 |
| `GET /api/bookings/:id` | read `payment_intents` | reads its own copy (`orders.gateway_ref`, `orders.payment_status`) |
| complete booking | wallet credit inside the OTP-gated tx | OTP-gated `UPDATE` kept; emits `booking.completed`; **Payments** credits the wallet (upserting it on first credit) |
| cancel booking | refund inserted inline | emits `booking.cancelled`; Payments refunds (→ `payment.refunded`) or voids an unpaid intent |
| webhook | Payments wrote `orders.payment_status` | Payments emits `payment.succeeded`; **Booking** marks its own order paid |
| provider approval | inserted a notification | writes `provider.approved` to the outbox |
| provider register | created a wallet row | no wallet (removed `insertProviderWallet`) |
| `/notifications`, `/provider/wallet`, `/provider/dashboard` pages | in-process service calls | HTTP to the service, cookie forwarded as `Bearer`, `cache: 'no-store'` |

**Event transport in Step 2 (superseded by RabbitMQ — see Step 4 above).** Each side keeps an outbox (`events` in
SQLite, `outbox` in pay_db). A relay POSTs every event, in order, to each subscriber's
`/internal/events` (monolith: `/api/internal/events`) with the shared `INTERNAL_TOKEN`, and marks it
processed only after every subscriber answered 2xx — at-least-once. Each consumer records
`(source, id)` in an inbox table in the same transaction as the effect, so it is applied exactly once.

| Event | Producer | Consumers |
|---|---|---|
| `booking.status_changed`, `bid.accepted`, `review.created`, `provider.approved` | monolith | notifications (`review.created` is also consumed by the monolith itself to recompute ratings) |
| `booking.completed` | monolith | payments (wallet credit / commission owed), notifications |
| `booking.cancelled` | monolith | payments (refund or void) |
| `payment.succeeded`, `payment.refunded` | payments | monolith (Booking: mark paid / refunded), notifications |

**Run it**

```bash
docker compose up -d --build --wait            # http://localhost:8080 — every old URL still works
docker compose --profile test run --rm test                 # monolith suite (in-memory; services faked)
docker compose --profile test run --rm notifications-test   # real Postgres (test-db)
docker compose --profile test run --rm payments-test
docker compose down -v
```

Without Docker: run Postgres locally, then `npm test` in the repo root, and
`DATABASE_URL=postgres://… npm test` in `services/notifications` and `services/payments`.

**Done-check:** `grep -rE "payment_intents|transactions|provider_wallets|webhook_events|notifications" lib/modules`
prints nothing, and `test/schema-split.test.js` asserts those tables are gone from the SQLite schema.

---

## What it is

- **One deployable.** Next.js 14 App Router. UI pages are Server Components that call the service
  layer **directly, in-process** (the honest monolith read path). Mutations POST to **route
  handlers** under `app/api/**`. The same code, one `node server.js`.
- **One database.** `better-sqlite3`, one file `data/edemand.db` (`:memory:` under test). WAL,
  `foreign_keys=ON`. Dropped, migrated and **reseeded on every boot** — a fresh `docker compose up`
  is always identical. `sqlite_sequence` for `orders` is primed to 8000, so the **first booking on a
  fresh boot is always id 8001**.
- **Layered.** `route handler → service → repository → db`. No SQL outside repositories; no business
  logic in route files. Every route is zod-validated, typed-error-mapped, JWT+role-gated where
  required, and request-id + pino logged.

### Run it

```bash
npm install
npm run dev            # http://localhost:3000  (dev)
# or
npm run build && npm start
npm test               # node --test, in-memory DB, no server needed

# Docker
docker compose up -d --wait edemand      # boots healthy on :3000 (fresh DB, first booking 8001)
docker compose run --rm test             # runs the suite in-memory
docker compose down -v
```

**Seed logins** (password for all: `eDemand-2026!`):
`nong@example.com` / `somchai@example.com` / `aom@example.com` (customers),
`sparkle@example.com` / `fixit@example.com` (approved providers), `glow@example.com` (pending),
`admin@edemand.test` (admin).

---

## The eight bounded contexts

Each context **owns its tables** — that ownership is the seam. Nothing reads another context's
tables through its own repository; it goes through the owning context's service/repository.

| # | Context | Owns (tables) | Responsibility |
|---|---------|---------------|----------------|
| 1 | **Identity** | `customers`, `providers`, `admins` | Registration, login (bcrypt), JWT issuance, `/me`. |
| 2 | **Catalog** | `categories`, `services` | Provider-owned services, browse/search, rating aggregate (recomputed by a `review.created` consumer). |
| 3 | **Provider Profile** | `provider_profiles`, `provider_timings` | Approval, commission, 30-min weekly availability. |
| 4 | **Booking** | `orders`, `order_items`, `slot_holds`, `addresses` | The place-booking transaction, the status machine, OTP-gated completion, slots. |
| 5 | **Bidding** | `job_requests`, `bids` | Custom jobs + provider bids; the bid-accept race that spins up a booking. |
| 6 | **Payments & Wallet** | `payment_intents`, `transactions`, `provider_wallets`, `webhook_events` | Gateway intents, the idempotent webhook, the commission split. |
| 7 | **Reviews** | `reviews` | One review per completed booking; emits `review.created`. |
| 8 | **Notifications** | `notifications` + the **outbox relay** | Drains the shared `events` table, recomputes aggregates, writes notifications. |

Shared infra (under `lib/db`, not a context): `events` (the outbox) and `idempotency_keys`.

Directory shape:

```
app/                 UI pages ((customer) (provider) (admin) groups) + api/** route handlers
lib/
  config.js logger.js errors.js
  http/              handle, respond, auth, validate, pagination, requestId, session
  db/                index, schema, migrate, seed, bootstrap, idempotency, events
  modules/<context>/ repository.js + service.js  (+ booking/slots.js, booking/availability.js,
                                                   payments/gateway.js, notifications/relay.js)
test/ test-helpers/  node:test suite driving the real route handlers in-process
```

---

## Seam analysis — what extracts first, and why

The boundaries are drawn so a context can be lifted into its own service with a known, small set of
cross-context calls to replace with network calls. Ranked by *how cleanly it detaches today*:

1. **Notifications (extract first).** It already behaves like a separate service: it consumes the
   `events` outbox and only ever **writes** its own `notifications` table. Nothing calls into it
   synchronously on a request's hot path. Swap the in-process relay for a broker consumer (SQS/Kafka)
   and the monolith doesn't notice. Lowest-risk, highest-teaching-value first cut.
2. **Payments & Wallet (extract second).** The webhook is already an async, idempotent,
   secret-authenticated boundary — exactly what a payments service exposes. Its one inward coupling is
   writing `orders.payment_status='paid'` at settlement (a Booking-owned column). That single
   cross-context write becomes a `booking.mark_paid` call or a `payment.succeeded` event Booking
   subscribes to. Clear seam, one wire to cut.
3. **Catalog / Provider Profile (extract together).** Read-heavy, mostly independent. The catch is
   the rating aggregate on `services`/`provider_profiles` is recomputed by a **consumer** of
   `review.created` — so extraction means Catalog subscribes to that event instead of sharing the
   table. The outbox already models this dependency, which is the point.
4. **Booking + Bidding (extract last / together).** The hardest, because they share the physical
   double-book guard: **both** the place-booking path and the bid-accept path insert into
   `slot_holds` (the `UNIQUE(provider_id, service_date, slot_time)` index). In one database that
   uniqueness is free; split them and the availability/slot-hold invariant becomes a distributed
   concurrency problem (a reservation service, or sagas). Extract these last, and only once you have a
   deliberate answer for cross-service slot reservation. Identity is a shared dependency of everything
   and is best pulled out early as an IdP, but it has no owned business logic worth arguing about.

### Seam choice for this migration

We follow the ranking above: **Notifications first, then Payments & Wallet** (both done in Step 2),
with Identity moving to an external IdP in Step 3. The course overview (`docs/README.md`) lists
"Providers / Booking" as this case study's first seam; we deliberately did not start there, because
Booking and Bidding share the `slot_holds` double-book guard, which turns into a distributed
reservation problem the moment they are split (see *Known monolith pains*). Provider Profile is the
natural next candidate (rank 3) if the team extracts a third service.

---

## The teaching hooks (all real, all tested)

Each is a genuine mechanism, not a stub, and each has a test proving it.

- **Place-booking = ONE transaction** (`booking/service.js#placeBooking`, `test/booking.test.js`).
  Order + items + `slot_holds` + optional payment intent + outbox event commit or roll back as a
  single `BEGIN IMMEDIATE` transaction. A slot clash leaves **zero** partial rows.
- **Slot double-book guard** — `UNIQUE(provider_id, service_date, slot_time)` on `slot_holds`. Two
  concurrent bookings for the same slot ⇒ **one 201, one 409** (`slot no longer available`). The
  read-side `get_available_slots` is advisory; the *write* is what makes a double-book physically
  impossible. (Contrast: the real product does an unguarded read-then-insert — two customers both pass.)
- **Bid-accept race** (`bidding/service.js#acceptBid`). `UPDATE job_requests SET status='booked'
  WHERE status='open'` then `UPDATE bids SET status='accepted' WHERE status='pending'` — both
  conditional. Two concurrent accepts ⇒ exactly one winner; accept-vs-withdraw ⇒ exactly one succeeds.
  No read-then-write gap.
- **OTP-gated completion** (`booking/service.js#completeBooking`). The provider closes a job only by
  entering the **6-digit OTP the customer holds** (proof of presence). The wallet credit lives inside
  the `UPDATE ... WHERE status='started' AND otp=?` — so a replay (or a second provider) matches zero
  rows and **the balance is credited exactly once**. Commission split: gateway → provider balance;
  COD → commission owed to the platform (`total*pct/100`).
- **Payment-webhook idempotency** (`payments/service.js#handleWebhook`). The gateway's
  `gateway_event_id` is the dedupe key (`webhook_events.gateway_event_id UNIQUE`). A replayed callback
  short-circuits and credits nothing twice. (Contrast: the real product has no idempotency and
  double-processes retries.)
- **Outbox + relay** (`db/events.js`, `outbox/relay.js`). Every state change writes an `events`
  row **in the same transaction**. A relay drains it (`setInterval` in `instrumentation.js`, or
  `runRelayOnce()` in tests): it **publishes to RabbitMQ and waits for the confirm, then** sets
  `processed_at`, so delivery is at-least-once. Consumers dedupe on `processed_messages`, so the
  effect is applied **exactly once**.
- **Eventual consistency of ratings.** The service/provider rating aggregate is recomputed **by the
  monolith's consumer of `review.created`** — *not inline* in the review handler. So a fresh review
  leaves the aggregate momentarily stale until the event has been published and consumed. This is the deliberate contrast with Ride
  (which updates the aggregate inline) and the whole reason the outbox exists here.
- **Idempotency-Key** (`db/idempotency.js`). `POST /api/bookings` replays the stored `{status, body}`
  for a repeated key; the `idempotency_keys.key` PRIMARY KEY makes two racing writes on one key
  impossible.

---

## Known monolith pains (deliberately left in — this is the migration target)

- **One database, shared by all eight contexts.** Cross-context writes are just function calls
  (Payments writes `orders.payment_status`; the relay writes `services.rating_avg`). Cheap and atomic
  now; each one becomes a network call + a consistency decision after extraction.
- **The relay is still in-process.** `setInterval(runRelayOnce, 1000)` dies with its process. Step 4
  added the durable broker, publish-then-mark at-least-once delivery, idempotent consumers and a
  dead-letter path, so a crash now only delays events; it no longer loses them.
- **Shared deploy + blast radius.** A migration, a slow query, or a crash in any context stops all of
  them. There is no independent scaling: the read-heavy Catalog scales with the write-heavy Booking.
- **`slot_holds` is a single-DB invariant.** The strongest coupling. It is free in one SQLite file and
  becomes distributed reservation the moment Booking and Bidding live apart — which is exactly why
  they are the *last* thing to split.
- **Auth secret is process-local.** Fine for one process; an extracted fleet needs a shared IdP /
  JWKS. Not built here (out of scope) — the shape is left obvious.

Out of scope by design (course adds later): API gateway, external IdP, broker, tracing/metrics, real
gateways, service extraction, chat, cart, subscriptions. `SOAP`/`WSDL` appear nowhere.

---

## Tests

`node --test`, no socket — the suite imports the real App Router route handlers and drives them
in-process against per-file in-memory databases; the two extracted services and RabbitMQ are faked
in-process (`test-helpers/fakeServices.js`, including `fakeBroker`). Test files:

`health` · `identity` (auth, 401/403/400/409) · `catalog` (pagination, ownership) · `booking`
(id 8001, the slot double-book race, idempotency, the full status machine, OTP-gated complete +
exactly-once `booking.completed`, cancel, reschedule) · `slots` · `bidding` (accept race,
accept-vs-withdraw) · `payments-integration` (POST /intents with Idempotency-Key = order_id, the
order's payment copy, compensation when Payments is down, inbound `payment.succeeded` /
`payment.refunded` deduped) · `reviews-outbox` (stale-then-consumer-recomputed, publish retried after a
broker outage, relay idempotent, duplicate delivery is a no-op) · `schema-split` · `admin`.

Each service has its own suite against a real Postgres: `services/notifications` (12 tests: auth,
cookie auth, inbox dedupe, every event → message mapping) and `services/payments` (20 tests: intent
idempotency + race, webhook replay + race, simulate auth, exactly-once wallet credit under concurrent
redelivery, refund/void on cancel, relay ordering + retry against a fake broker channel).