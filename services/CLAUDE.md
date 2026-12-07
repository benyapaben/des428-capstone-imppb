# CLAUDE.md — service test conventions

Each service has `test/helpers.js` + one suite, run against a real Postgres (`DATABASE_URL`),
mounting the Express app from `createApp()` (`src/app.js`, no `listen`) on an ephemeral port.

- **User tokens come from `test/fakeKeycloak.js`**: an RS256 key pair whose public half is served as
  a JWKS over real HTTP; `helpers.js` points `JWKS_URL` / `KEYCLOAK_ISSUER` at it, so `requireAuth`
  runs its production code path. `tokenFor(role, appId)` signs Keycloak-shaped tokens (sync);
  `forgedToken` / `expiredToken` / `wrongAudienceToken` / `hs256Token` build the ones that must 401.
- The Payments relay test passes its own fake `publisher` (a `publish(exchange, key, content, options,
  cb)` object) to `runRelayOnce`; no RabbitMQ is needed for any service test.
- **Payments fault switches (Step 5)** — `src/faults.js`, driven by `GET` / `POST` / `DELETE
  /internal/faults` (internal token; not routed by the gateway) or the `FAULT_*` env at boot:
  `down_ms` answers `POST /intents` with 503 before writing; `drop_replies` commits the intent then
  destroys the socket; `delay_replies` + `delay_ms` commit it then answer late. The last two act after
  the write on purpose. `test/resilience.test.js` clears them after each subtest.
- **A race test must warm the pg pool first** — `await warmPool(n)` from `test/helpers.js`, as
  `race.test.js` does. A cold pool opens its connections in parallel, but the handshakes finish at
  different times, so "concurrent" requests reach Postgres staggered and the test can pass against a
  broken guard. `n` must not exceed the pool max (10, `src/db.js`); `warmPool` throws if it does.
- **Never import `../src/*` statically in a test file** — ESM evaluates it (and `config.js`) before
  `helpers.js` has set the env, and every user token then fails with 503. Import `src/` dynamically
  after `helpers.js` (see `payments.test.js` → `runRelayOnce`).
