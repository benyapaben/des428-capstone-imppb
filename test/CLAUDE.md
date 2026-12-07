# CLAUDE.md — monolith test conventions

`node --test test/*.test.js`, no socket. The suite **imports the real
App Router route handlers and calls them in-process**. Conventions that matter:

- `test-helpers/boot.js` **must be the first import in every test file** — it sets
  `NODE_ENV=test` / `DB_PATH=:memory:` / the service URLs, installs the fakes, and *then*
  dynamically imports the DB layer, so the env is in place before any handler's static module graph
  (config, db) evaluates.
- **The extracted services are faked in-process** by `test-helpers/fakeServices.js`, which
  replaces `globalThis.fetch`: `POST http://payments.test/intents` is answered locally; anything else
  falls through to the real fetch. Flip `fake.paymentsDown` to exercise compensation; inspect
  `fake.intentCalls`; call `fake.reset()` between scenarios. Step 5 fault switches count down one call
  each: `fake.failNextCalls` (fails before storing), `fake.loseReplies` (stores, then the reply is lost)
  and `fake.slowReplies` (stores, then answers only after the caller's timeout). `boot.js` sets a 50 ms
  `PAYMENTS_TIMEOUT_MS` and a tiny backoff so these stay fast (`test/resilience.test.js`).
- **RabbitMQ is faked the same way** by `fakeBroker` (same file, re-exported from `boot.js`):
  `fakeBroker.channel.publish` has amqplib's confirm-channel signature, so the real relay and
  `publish()` run unchanged; `fakeBroker.down = true` simulates an outage; `fakeBroker.published` /
  `fakeBroker.queues` / `fakeBroker.dlq` show what happened; `await fakeBroker.consume(queue, handler)`
  plays the consumer loop (throw = nack + redelivery, then DLQ). `fake.reset()` resets it too.
- **Keycloak is faked the same way** (`test-helpers/fakeKeycloak.js`, host `http://keycloak.test`):
  token endpoint (password + client_credentials), JWKS and admin create-user, starting with the 7 seed
  users. So `test-helpers/auth.js` logins/registrations go through the real routes unchanged.
  `fakeKeycloak.down = true` → 503 paths; `tokenFor` / `forgedToken` / `expiredToken` /
  `wrongAudienceToken` / `hs256Token` build tokens directly (`test/keycloak-auth.test.js`).
- Each test *file* is its own process, so each gets an isolated `:memory:` DB. Call `freshBoot()` at
  module top level.
- `call(handler, { token, params, query, body, secret })` from `test-helpers/call.js` builds a real
  `Request` and invokes `handler(req, { params })`. `test-helpers/auth.js` provides
  `registerCustomer`, `loginSeededCustomer/Provider`, `loginAdmin`, `futureWeekday()` (returns a
  Mon–Sat date so bookings land inside seeded 09:00–18:00 hours).
- The relay is async: `await runRelayOnce({ publisher: fakeBroker.channel })` (from
  `lib/outbox/relay.js`) publishes pending events synchronously in a test instead of waiting for the
  interval, and `await fakeBroker.consume("booking.events", (e) => receiveEvent(e))` delivers them.
  `test/saga.test.js` covers the payment timeout (`expireUnpaidOrders(now)` takes a clock argument) and
  the late-payment path.
- `test/booking.test.js` uses **sequential subtests that share state** and asserts the first order is
  `8001`. Don't reorder them or add a booking before the first subtest.
- `test/schema-split.test.js` asserts the moved tables are gone from the SQLite schema.
