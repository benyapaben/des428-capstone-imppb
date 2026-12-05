# Step 6 (Area E, Observability and contract tests): evidence

This report covers the five things the brief asks of Area E for a team: traces across both seams,
structured logs with a correlation id, a RED dashboard per service, one Pact consumer-driven contract
per new boundary, and those contracts in a CI pipeline run locally with `act`. Every output below was
recorded on our own machine on 2026-12-05 against the stack built from `main` (Area E code from PR #16)
plus the Pact commit.

| Part | What | Status | PR |
|---|---|---|---|
| E1 | Jaeger, Prometheus, Grafana in compose | done | #16 |
| E2 | Services traced (http, express, pg) | done | #16 |
| E3 | Monolith traced (Next 14 spans, `withTraceHeaders()`, one span per `POST /intents` attempt) | done | #16 |
| E4 | Trace context across RabbitMQ (outbox `trace_context` → AMQP headers → consumer span) | done | #16 |
| E5 | `request_id` + `trace_id` + `span_id` on every log line, `X-Trace-Id` on every response | done | #16 |
| E6 | `prom-client` RED histograms, Grafana dashboard `edemand-red` | done | #16 |
| E7 | Pact edemand → payments, edemand → notifications; `.github/workflows/contracts.yml` | done | #17 (into `feature/area-e`), brought onto `main` by branch `feature/pact-to-main` |

---

## 1. Done-when: one request, one trace, across both seams

`deploy/step6-evidence.sh` drives real requests through the gateway with real Keycloak tokens and then
reads Jaeger's and Prometheus's own query APIs. It books its own slots on a random future day, so it
can be re-run. Exit 0 = all PASS.

```bash
docker compose up -d --build --wait
bash deploy/step6-evidence.sh            # ~30-60 s
```

Recorded output:

```text
gateway http://localhost:8080   jaeger http://localhost:16686   prometheus http://localhost:9090   day 2027-05-10

CASE                                                         RESULT DETAIL
----                                                         ------ ------
prometheus: all three apps scraped (up)                      PASS  edemand=1 notifications=1 payments=1
gateway does not expose /api/metrics                         PASS  404
booking = one trace: edemand -> POST /intents -> payments    PASS  order 8004, trace 955e76dcfc92e10f53af22741086597f, 23 spans
complete job = one trace across RabbitMQ                     PASS  order 8005, trace 0c3c9ebf6c941985d2e20d648e7d1460, edemand notifications payments
logs: that trace_id is in all three services' logs           PASS  edemand=1 payments=1 notifications=2
metrics: request counters for all three services             PASS  payments=7 edemand=23 notifications=2
metrics: routes are patterns, never raw ids                  PASS  /api/bookings/[id]/complete 3
metrics: consumer histogram, booking.completed in payments   PASS  3
grafana: RED dashboard provisioned                           PASS  http://localhost:3001/d/edemand-red

ALL PASS
```

### The HTTP seam: placing a gateway booking

Span tree of one booking, as stored in Jaeger (time from the start of the trace, then the span's own
duration). Recorded from trace `529bd1e49eb21922eac94c4d47a480f5`, an earlier run of the same script:

```text
    0.0ms edemand  POST /app/api/bookings/route  (319.3 ms)
   11.0ms   edemand  executing api route (app) /app/api/bookings/route  (305.4 ms)
  101.0ms     edemand  POST /intents  (213.3 ms)                         <- one CLIENT span per attempt (E3)
  102.0ms       edemand  fetch POST http://payments:4002/intents  (211.8 ms)
  213.0ms       payments  POST /intents  (103.8 ms)                       <- crosses the seam (E2)
  219.0ms         payments  middleware - jsonParser  (20.2 ms)
  241.0ms         payments  request handler - /intents  (77.4 ms)
  255.0ms           payments  pg.query:INSERT pay_db  (43.6 ms)
  317.0ms   edemand  start response  (0.0 ms)
  690.0ms     edemand  publish booking.status_changed  (68.4 ms)           <- relay, later, same trace (E4)
  810.0ms       notifications  process booking.status_changed  (175.0 ms)
  949.0ms         notifications  pg.query:INSERT notif_db  (18.6 ms)
```

(Express middleware and pool-connect spans trimmed; the trace has 23 spans.)

### The RabbitMQ seam: completing a job

Trace `103ae43d12790614faab95f173aea136`. The HTTP request ends after about 3 ms. The outbox relay
publishes `booking.completed` from its timer about 1 s later, and both consumers continue the same
trace:

```text
    0.0ms edemand  POST /app/api/bookings/[id]/complete/route  (2.7 ms)
  963.0ms     edemand  publish booking.completed  (6.5 ms)                <- PRODUCER, parent = context stored in events.trace_context
  970.0ms     edemand  publish booking.status_changed  (5.4 ms)
  973.0ms       notifications  process booking.completed  (25.5 ms)       <- CONSUMER, parent = AMQP header traceparent
  983.0ms         notifications  pg.query:INSERT notif_db  (0.6 ms)
  991.0ms       payments  process booking.completed  (21.4 ms)            <- wallet credit
  994.0ms         payments  pg.query:INSERT pay_db  (4.2 ms)
 1000.0ms         payments  pg.query:INSERT pay_db  (5.7 ms)
 1005.0ms         payments  pg.query:INSERT pay_db  (5.2 ms)
 1011.0ms         payments  pg.query:COMMIT pay_db  (0.7 ms)
```

The gap of about 1 s between the request and the publish matches the relay interval
(`RELAY_INTERVAL_MS`, default 1000 ms).

---

## 2. Logs carry the correlation id

Case "logs" above greps `"trace_id":"<id of the complete-job trace>"` in the last 5 minutes of each
container's log: the id appears in edemand (the request line), payments and notifications (the
`consumer: processed` lines). Every line also has `request_id`; for consumer lines it is the id of the
HTTP request that caused the event (W3C baggage through the outbox and the AMQP headers).

## 3. RED metrics and the dashboard

- Prometheus scrapes `edemand:3000/api/metrics`, `payments:4002/metrics` and
  `notifications:4001/metrics` every 5 s; all three are `up`. The gateway answers 404 for
  `/api/metrics`, so the scrape targets are not public.
- `http_server_request_duration_seconds_count` has series for all three services. No series has a
  numeric id in its `route` label; the complete-job route is recorded as
  `/api/bookings/[id]/complete`.
- `messaging_process_duration_seconds_count{queue="payments.events",type="booking.completed"}` counts
  each consumer attempt.
- Grafana serves the provisioned dashboard `edemand-red` (http://localhost:3001/d/edemand-red): rows per
  service, per route, and per RabbitMQ consumer.

## 4. Automated tests

| Suite | Command | Result (2026-12-05) |
|---|---|---|
| Monolith, incl. tracing and metrics | `node --test test/*.test.js` | 119 / 119 pass |
| Tracing + metrics only | `node --test test/tracing.test.js test/metrics.test.js` | 10 / 10 pass |
| Pact consumer (edemand) | `npm run test:pact` | 5 / 5 pass, writes `pacts/edemand-payments.json`, `pacts/edemand-notifications.json` |
| Pact provider, payments | `npm run test:pact` in `services/payments` (Postgres `pay_test`) | pass |
| Pact provider, notifications | `npm run test:pact` in `services/notifications` (Postgres `notif_test`) | pass |

The providers were run in a `node:20-bookworm` container on the compose network against the
`test-db` service, the same image the CI jobs use.

## 5. Contracts in CI with act

`.github/workflows/contracts.yml`: job `consumer` runs `npm run test:pact` and uploads `pacts/` as an
artifact; jobs `provider-payments` and `provider-notifications` download it and verify against the real
app with a Postgres service container. No Pact Broker.

```bash
docker compose down        # act needs the memory
act pull_request -W .github/workflows/contracts.yml \
  -P ubuntu-latest=node:20-bookworm --artifact-server-path /tmp/act-artifacts
```

Recorded on 2026-12-05 with act 0.2.99 on an Apple Silicon Mac (stack down first; the run below also
passed `--container-architecture linux/arm64`). Exit 0, all three jobs green:

```text
[contracts/consumer (edemand)]   | # tests 5
[contracts/consumer (edemand)]   | # pass 5
[contracts/consumer (edemand)]   | # fail 0
[contracts/consumer (edemand)]   ✅  Success - Main npm run test:pact
[contracts/consumer (edemand)]   ✅  Success - Main actions/upload-artifact@v4
[contracts/consumer (edemand)] 🏁  Job succeeded
[contracts/provider (notifications)]   | #   a request for customer 1's notifications (1ms loading, 100ms verification)
[contracts/provider (notifications)]   | #   a request for customer 1's notifications when there are none (1ms loading, 18ms verification)
[contracts/provider (notifications)]   | # pass 1
[contracts/provider (notifications)] 🏁  Job succeeded
[contracts/provider (payments)     ]   | #   a repeated request to create the payment intent for order 8001 (8ms loading, 471ms verification)
[contracts/provider (payments)     ]   | #   a request for provider 1's wallet (8ms loading, 51ms verification)
[contracts/provider (payments)     ]   | #   a request to create the payment intent for order 8001 (8ms loading, 24ms verification)
[contracts/provider (payments)     ]   | # pass 1
[contracts/provider (payments)     ] 🏁  Job succeeded
```

### The contract catches a breaking change

To show the pipeline would stop a breaking change, we renamed one field in Payments' intent response
(`gateway_ref` → `gatewayRef` in `services/payments/src/service.js`, the field `lib/clients/payments.js`
reads), ran the same `act` command, and reverted the change afterwards. Exit 1: the consumer job still
passes (the monolith did not change), the payments provider job fails on exactly the two `POST /intents`
interactions, the wallet interaction and the notifications job stay green:

```text
[contracts/consumer (edemand)] 🏁  Job succeeded
[contracts/provider (payments)     ]   | #   1) ... Given a payment intent exists for order 8001 - a repeated request to create the payment intent for order 8001
[contracts/provider (payments)     ]   | #        1.1) has a matching body
[contracts/provider (payments)     ]   | #            $ -> Actual map is missing the following keys: gateway_ref
[contracts/provider (payments)     ]   | #   2) ... Given no payment intent exists for order 8001 - a request to create the payment intent for order 8001
[contracts/provider (payments)     ]   | #        2.1) has a matching body
[contracts/provider (payments)     ]   | #            $ -> Actual map is missing the following keys: gateway_ref
[contracts/provider (payments)     ]   | not ok 1 - Payments honours the edemand -> payments contract
[contracts/provider (payments)     ]   ❌  Failure - Main npm run test:pact
[contracts/provider (payments)     ] 🏁  Job failed
[contracts/provider (notifications)] 🏁  Job succeeded
```

After the revert, `git diff services/payments/src/service.js` was empty and the green run above is
the state of the branch.
