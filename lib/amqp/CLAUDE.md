# CLAUDE.md — outbox, relay, RabbitMQ topology & consumers (Step 4)

Every state change calls `insertEvent()` (`lib/db/events.js`) **inside the same transaction** as the
change. The relay is **`lib/outbox/relay.js`** (`startRelay()` from `instrumentation.js`, every
`RELAY_INTERVAL_MS`, default 1000 ms). For each unprocessed event, in id order, it **publishes** the
envelope `{ source, id, type, aggregate_type, aggregate_id, payload, occurred_at }` to the durable topic
exchange `edemand.events` on a **confirm channel** (routing key = event type, `persistent: true`,
`messageId = "<source>:<id>"`), and only after the broker confirms stamps `processed_at`. A failure stops
the pass (ordering is preserved) and the event is retried next tick — **at-least-once**; consumers
dedupe on `processed_messages`. If RabbitMQ is down, requests still succeed and events wait in the
outbox. Payments has its own `outbox` + relay (`services/payments/src/relay.js`) doing the same. The
publisher is injectable — `runRelayOnce({ publisher })` — so tests pass `fakeBroker.channel`.

**Topology** is declared by `assertTopology()` and every process runs it on start (so a message is never
published before its queue exists). It exists as **three identical copies** —
`lib/amqp/connection.js`, `services/payments/src/amqp.js`, `services/notifications/src/amqp.js` — keep
them in sync.

| Queue | Consumer | Bound routing keys |
|---|---|---|
| `payments.events` | payments | `booking.completed`, `booking.cancelled` |
| `booking.events` | monolith | `payment.succeeded`, `payment.refunded`, `review.created` |
| `notifications.events` | notifications | `booking.status_changed`, `booking.completed`, `bid.accepted`, `review.created`, `provider.approved`, `payment.succeeded`, `payment.refunded` |

All queues are **quorum queues** with `x-delivery-limit: 3`, `x-dead-letter-exchange: edemand.dlx` and a
dead-letter queue `<queue>.dlq`. Changing a queue argument makes RabbitMQ reject the declaration
(`PRECONDITION_FAILED`) — recreate the broker with `docker compose down -v` after editing the topology.

**Consumers** use `startConsumer(queue, handle, log)` (also in each `amqp.js`): `prefetch(10)`, manual
ack **after** `handle` has committed its DB transaction. Each delivery goes through `handleDelivery()`:
a throwing handler is first retried **in-process** (`CONSUMER_RETRIES` times, backoff
`CONSUMER_RETRY_BASE_MS` doubling, ~15.5 s by default) so a brief DB outage does not spend the delivery
limit; only then is it `nack`ed with requeue, and once the delivery limit is exceeded the broker moves
it to the `.dlq`. Unparseable JSON is dead-lettered at once. `ack`/`nack` on a channel that closed in the
meantime are logged, never thrown (the broker redelivers, the inbox dedupes). Losing the connection or
just the channel, or a broker-cancelled consumer, closes the connection and reconnects once after 2 s.
The relay's `publish()` fails after `PUBLISH_TIMEOUT_MS` without a confirm, and a failed publish drops
the cached publisher so the next tick reconnects — except while the broker has the connection
`blocked` (memory/disk alarm), when the channel is kept. Wiring:
monolith `lib/outbox/consumer.js` → `receiveEvent()` (`lib/outbox/inbound.js`, synchronous transaction),
Payments `src/consumer.js` → `service.handleEvent`, Notifications `src/consumer.js` →
`service.handleEvent`. Never `await` inside the monolith's SQLite transaction.

| Event | Producer | Consumers |
|---|---|---|
| `booking.status_changed`, `bid.accepted`, `provider.approved` | monolith | notifications |
| `review.created` | monolith | monolith (recomputes ratings), notifications |
| `booking.completed` | monolith | payments (wallet credit), notifications |
| `booking.cancelled` | monolith | payments (refund or void) — `reason` is `customer_cancelled`, `payment_unavailable`, `payment_timeout` or `late_payment` |
| `payment.succeeded`, `payment.refunded` | payments | monolith (mark paid / refunded), notifications |

**The rating aggregate on `services`/`provider_profiles` is recomputed by the monolith's own consumer of
`review.created`** (a handler in `lib/outbox/inbound.js`) — deliberately *not* inline in the review
handler. A fresh review leaves the aggregate stale until the event has been published and consumed. This
staleness is a tested, intentional teaching point; do not "fix" it by updating the aggregate inline.

## Gotchas

- Queue declarations are strict: change an argument (e.g. `x-delivery-limit`) and every process fails
  with `PRECONDITION_FAILED` until the broker is recreated (`docker compose down -v`).
- Management-UI / API counters refresh about every 5 s — poll, don't read once (the evidence script does).
- After a broker restart the exchange's counters start from 0.
- A poison message (handler always throws) is retried in-process, then by redelivery, and then
  dead-lettered — `x-delivery-limit: 3` means 4 deliveries, so with the defaults about 4 × 15.5 s
  (~1 min); inspect `*.dlq` in the UI, nothing replays them automatically.
- `lib/amqp/connection.js` is copied verbatim into `services/{payments,notifications}/src/amqp.js`
  (only the config import differs) — change all three; `test/amqp-copies.test.js` fails if they drift.
- Each service's `pg.Pool` needs its `'error'` listener (`src/db.js`): without it a Postgres restart
  kills the process.
