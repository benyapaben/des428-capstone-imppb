# CLAUDE.md — concurrency idioms (do not regress)

The whole point of several modules is that they are race-free. When touching them, keep the pattern:

- **Atomic conditional writes, never read-then-write.**
  `UPDATE ... SET status='x' WHERE status='y'` then check `.changes` / `rowsAffected`. Examples:
  `bidding/service.js#acceptBid` (two concurrent accepts ⇒ exactly one winner),
  `booking/service.js#completeBooking` (`WHERE status='started' AND otp=?` — the
  `booking.completed` event is written *inside* that update's transaction, so it is emitted exactly
  once; Payments credits the wallet when it consumes it).
- **`slot_holds` `UNIQUE(provider_id, service_date, slot_time)`** is the physical double-book guard.
  `get_available_slots` reads are advisory only; the uniqueness on the *write* is what makes a
  double-book impossible (one 201, one 409). Both the place-booking and bid-accept paths insert here.
- **`placeBooking` = one `.immediate()` transaction, then a sync call.** The transaction holds
  order + items + slot_holds + outbox event (a clash leaves zero partial rows). Only after it commits
  does a gateway booking call `POST /intents` (`Idempotency-Key = order_id`) and store
  `gateway_ref` on the order. The call (`lib/clients/payments.js#createIntent`) cuts each attempt off
  after `PAYMENTS_TIMEOUT_MS` and retries a network error, timeout or 5xx up to `PAYMENTS_MAX_RETRIES`
  times with full-jitter backoff (`backoffDelay`), always with the same `Idempotency-Key`, so a reply
  that was lost or late after the intent was written makes the retry get that intent back (200), not a
  second one; a 4xx is not retried. Only if every attempt fails is the order **cancelled again
  (compensation, `reason: "payment_unavailable"`)** — releasing its slots and emitting
  `booking.cancelled` so Payments voids any intent it did create — and the caller gets **503**
  (worst case about 4 × 2 s plus backoff).
- **Idempotency**: `withIdempotency()` (`lib/db/idempotency.js`) replays a stored `{statusCode, body}`.
  Keys are scoped to the actor (`${actor}:${key}`). Used by `POST /api/bookings`. A replay of a
  gateway booking that already has `gateway_ref` does not call Payments again.
- **Inbox dedupe (consumer side)**: every consumer inserts `processed_messages(message_id PRIMARY KEY)`
  **in the same transaction as the effect**, where `message_id = "<source>:<event id>"` (the AMQP
  `messageId`) — monolith via `lib/db/inbox.js#recordInbound` / `lib/outbox/inbound.js`, services via
  their repository. A redelivered message is a no-op and is acked.
- **Saga timeout and late payment** (Booking orchestrates): `expireUnpaidOrders()` cancels gateway
  orders that are still `payment_status = 'pending'` after `PAYMENT_TIMEOUT_SECONDS` through
  `cancelInTx(order, "system", { reason: "payment_timeout", onlyIfUnpaid: true })`; the guard re-reads
  the order **inside** the write lock so a payment that landed first wins. `applyPaymentSucceeded` on an
  already-cancelled order records it as paid and emits a second `booking.cancelled`
  (`reason: "late_payment"`) so Payments refunds; Payments' refund/void transitions are conditional, so
  repeated `booking.cancelled` is safe. The sweeper is `lib/outbox/saga.js`, started from
  `instrumentation.js`.
- **Webhook dedupe** now lives in Payments: `webhook_events.gateway_event_id UNIQUE`
  (`services/payments`). Payments emits `payment.succeeded`; **Booking** flips its own
  `orders.payment_status` (`applyPaymentSucceeded` / `applyPaymentRefunded`).
- **Intent idempotency** in Payments: `payment_intents.order_id UNIQUE`; a repeated `POST /intents`
  returns the existing intent (200) instead of creating a second (201).
