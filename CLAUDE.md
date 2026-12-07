# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

`des428-capstone-imppb` — "Bangkok Homeservice" (internally still `edemand` / eDemand), a
multi-vendor home-services marketplace for the DES428 course, being **migrated from a monolith to
services one step at a time** per `docs/STEPS.md`. It started as a single-process Next.js 14 App
Router monolith over one SQLite file; the eight bounded contexts are the deliberate extraction seams,
and several "monolith pains" were left in on purpose. `README.md` is the spec, not just docs — read
it before any architectural change (its "Step 2 — Area A" section documents the current split).

**Migration status:** Step 2 (Area A) is **merged** — Notifications and Payments & Wallet are
extracted behind an nginx gateway. Step 3 (Area B, security) is **done**: the BOLA fix on
`GET /api/jobs/:id`, the Keycloak realm, all three processes verifying Keycloak tokens, ownership
tests in the services, and curl evidence — summarised in `docs/step3-security-evidence.md`.
Step 4 (Area C, outbox / RabbitMQ / saga) is **done**: both relays publish to RabbitMQ with publisher
confirms, every consumer is idempotent (`processed_messages`), failing messages are dead-lettered, and
Booking runs the payment-timeout / late-payment saga — see the README's "Step 4" section and the
"Outbox + relay + RabbitMQ" section below. Step 5 (Area D, resilience) is **done** (README "Step 5" section,
`docs/step5-resilience-evidence.md`): `POST /intents`
has a per-attempt timeout and retries with jittered backoff, and Payments has the three fault switches
(`/internal/faults`). The race demo (STEPS.md 5.3, wallet credited twice when `booking.completed` is
delivered concurrently) is a broken-then-fixed commit pair in the Step 5 PR, guarded by
`services/payments/test/race.test.js`. The PR is squash-merged, so the broken commit is not on `main`:
see it in the PR's commit list, or `git fetch origin pull/<PR number>/head`. Step 6 (Area E, observability and contract tests) is
**done** (README "Step 6" section, `docs/step6-observability-evidence.md`): OpenTelemetry traces in all
three processes and across RabbitMQ, correlated logs, Prometheus RED metrics with a Grafana dashboard,
and Pact contracts edemand → payments / notifications in `.github/workflows/contracts.yml` (run with `act`).

```
Browser ──▶ nginx gateway :8080  (gateway/nginx.conf)
             ├─ = /api/notifications, ^~ /api/notifications/ ─▶ services/notifications :4001  Express + Postgres notif_db
             ├─ ^~ /api/payments/, = /api/provider/wallet,
             │  = /api/customer/transactions ─────────────────▶ services/payments      :4002  Express + Postgres pay_db
             ├─ ^~ /api/internal/  → 404 (service-to-service only)
             └─ everything else ───────────────────────────────▶ monolith (repo root)   :3000  Next.js + SQLite

RabbitMQ :5672 (management UI :15672, login from `.env`) — events between the three processes (Step 4);
the gateway is not involved. Only POST /intents (monolith → Payments) is still a direct HTTP call.
```

The monolith still owns Identity, Catalog, Providers, Booking, Bidding, Reviews, the `events`
outbox and a `processed_messages` inbox table. `lib/modules/` has **no `payments/` or `notifications/`** any
more — don't recreate them or reintroduce their tables (`test/schema-split.test.js` guards this).

ESM only (`"type": "module"`) — in the monolith and in both services.

**Node version matters more than `engines` says.** `engines` is `>=20`, but the pinned
`better-sqlite3@11.10.0` only publishes prebuilt binaries for ABI 108/115/127/131 — i.e. Node
18/20/22/23. On **Node 24+ `npm install` fails**: `prebuild-install` 404s, falls back to
`node-gyp rebuild`, and needs a full C++ toolchain. npm then *rolls the whole install back*, leaving
`node_modules` empty — which surfaces later as a confusing
`ERR_MODULE_NOT_FOUND: Cannot find package 'pino'`.

`.nvmrc` pins **Node 20** to match the Dockerfiles' `node:20-slim`. Check `node -v` before any
npm command; if it isn't v20, switch with the developer's version manager (nvm / fnm / volta) or use
Docker instead. Machine-specific setup (how Node 20 is selected on a given machine, shell quirks)
belongs in the git-ignored `CLAUDE.local.md`, not here.

## Personal setup: `CLAUDE.local.md`

This file (`CLAUDE.md`) is **shared by the whole team** and must stay true on every machine.
Each teammate also keeps a **`CLAUDE.local.md`** in the repo root. Claude Code loads it
automatically alongside this file, and it is **git-ignored** (`/CLAUDE.local.md` in `.gitignore`),
so it never reaches GitHub.

**What goes where:**

| `CLAUDE.md` (shared, committed) | `CLAUDE.local.md` (personal, ignored) |
|---|---|
| Architecture, rules, tests, gotchas | How Node 20 is selected on *this* machine (nvm / fnm / volta / Docker-only) |
| Commands in their plain form (`npm test`) | OS/shell quirks (e.g. `npm.cmd` on Windows, `docker` not on PATH) |
| Git workflow, team decisions | Local paths (Docker Desktop install location, etc.) |
| | Which `docs/STEPS.md` step/area *I* own right now |
| | Personal preferences (reply language, verbosity) |

**Rules:**
- If `CLAUDE.local.md` is missing, Claude should **offer to create it** from the template below,
  asking the developer for each value instead of guessing.
- Never put machine-specific commands, absolute paths or personal preferences in `CLAUDE.md`.
  Never commit `CLAUDE.local.md`.
- A fact that turns out true for everyone (a new gotcha, a team rule) moves *up* into `CLAUDE.md`
  via a PR, not into each person's local file.
- When `CLAUDE.local.md` and `CLAUDE.md` disagree on a command, the local file wins (it knows the
  machine); on project rules or architecture, `CLAUDE.md` wins.

**Template** — copy into `CLAUDE.local.md` and fill in:

```markdown
# CLAUDE.local.md — this machine only (git-ignored)

## Node / npm on this machine
<!-- How Node 20 is selected, e.g. "nvm use" / "fnm exec --using=20 --" / "Docker only".
     Exact command forms to use, and any shell quirks (npm vs npm.cmd). -->

## Docker on this machine
<!-- Docker Desktop version, where docker lives if it's not on PATH, anything odd. -->

## Language
<!-- e.g. "Reply in Thai. Code, commit messages and CLAUDE.md stay in English." -->

## My current work
<!-- Which Step / Area of docs/STEPS.md I own, who owns the areas I depend on,
     and which shared files I expect to touch. -->
```

## Commands

### Monolith (repo root) — no Postgres, no sockets

Verified with Node 20.20.2 — run `npm test` for the current counts (they change every step, so none are recorded here).

```bash
npm install
npm run dev                                   # http://localhost:3000 (monolith only, no gateway)
npm test                                      # = node --test test/*.test.js
node --test test/booking.test.js              # one test file
node --test --test-name-pattern "slot" test/*.test.js
```

⚠️ **`npm test` fails on Windows** with `Could not find '...\test\*.test.js'`: npm runs scripts
through `cmd.exe`, which doesn't expand globs, and Node 20's `--test` doesn't expand them either.
Run `node --test test/*.test.js` from a POSIX shell (Git Bash / WSL) instead, or use Docker. The
glob exists so a bare `node --test` doesn't also pick up `services/*/test/` (those need Postgres).

Without the services running, `npm run dev` still serves the monolith, but gateway bookings return
503 (Payments unreachable → compensation) and the notifications / wallet / dashboard pages show an
upstream error. Use Docker for the full system.

### Services (`services/notifications`, `services/payments`) — need Postgres

Each is its own npm package (own `package.json` / lockfile, Express 4, `pg`, `jose`,
`zod`, `pino`). Tests run against a **real Postgres** via `DATABASE_URL`, serially
(`--test-concurrency=1`). Easiest through Docker (below); otherwise
`cd services/<name> && npm install && DATABASE_URL=postgres://… npm test`.
Run them in Docker (below) and read the summary line; counts change as tests are added.

`docker compose --profile test run` starts `test-db` as a dependency and **leaves it running**
afterwards; clean up with `docker compose --profile test rm -sf test-db`.

### Docker — the full system (the path the course intends)

See [`deploy/CLAUDE.md`](deploy/CLAUDE.md) for all Docker commands, evidence scripts, compose
services, observability stack (Jaeger/Prometheus/Grafana), tracing (E2–E4), log correlation (E5),
metrics & RED dashboard (E6), and Pact contract tests (E7).

There is **no linter, formatter, or TypeScript** configured. Don't invent `npm run lint`/`typecheck`.
`jsconfig.json` is for editor resolution only.

## Git workflow

This is a team repo. The full team convention (in Thai, written for teammates) is
`docs/GIT-WORKFLOW.md`. Rules that apply when working here:

- **Never commit or push to `main` directly.** Branch from an up-to-date `main` first:
  `git switch main && git pull && git switch -c <type>/<short-name>`.
- Branch prefixes: `feature/`, `fix/`, `docs/`, `refactor/`, `test/`, `chore/` (lowercase, `-`
  between words). One branch = one task; branches are short-lived and deleted after merge — never
  reuse a merged branch.
- Commit messages: English, imperative verb first (`Add …`, `Fix …`), ≤ ~70 chars.
- Before pushing: `git fetch && git rebase origin/main`, then tests must pass.
  After a rebase use `git push --force-with-lease` (own branch only — never force-push `main`).
- Changes land via a **Pull Request** with ≥ 1 approval, merged with **Squash and merge** only.
  After a squash merge the local branch needs `git branch -D` (not `-d`).
- On a `package-lock.json` conflict, don't hand-edit: take theirs and re-run `npm install` (there
  are three lockfiles: root + one per service).
- Shared hot-spot files — flag to the team before editing: `lib/db/schema.js`, `lib/db/seed.js`,
  `openapi.yaml`, `package.json`/`package-lock.json`, `app/globals.css`, `test/booking.test.js`,
  `docker-compose.yml`, `gateway/nginx.conf`, `lib/http/auth.js`, `lib/config.js`,
  `test-helpers/*`, and the three copies of the RabbitMQ topology (`lib/amqp/connection.js`,
  `services/payments/src/amqp.js`, `services/notifications/src/amqp.js` — they must stay identical).
- Keep `docs/GIT-WORKFLOW.md` in step if any of these rules change.

Seed logins (all share `SEED_PASSWORD` = `eDemand-2026!`, exported from `lib/db/seed.js`):
`nong@example.com` (customer), `sparkle@example.com` (approved provider), `glow@example.com`
(pending provider), `admin@edemand.test`.

## Architecture — monolith

Detailed guidance for specific subsystems lives in subdirectory `CLAUDE.md` files,
loaded automatically when you work in those directories:

- [`lib/CLAUDE.md`](lib/CLAUDE.md) — concurrency idioms (do not regress)
- [`lib/http/CLAUDE.md`](lib/http/CLAUDE.md) — auth & Keycloak (Step 3)
- [`lib/amqp/CLAUDE.md`](lib/amqp/CLAUDE.md) — outbox, relay, RabbitMQ topology & consumers (Step 4)
- [`test/CLAUDE.md`](test/CLAUDE.md) — monolith test conventions
- [`services/CLAUDE.md`](services/CLAUDE.md) — service test conventions
- [`deploy/CLAUDE.md`](deploy/CLAUDE.md) — Docker, observability, tracing, metrics, Pact (Step 6)

### The layering rule

`route handler → service → repository → db`

- **No SQL outside `lib/modules/*/repository.js`** (plus the `lib/db/` primitives: `events.js`,
  `inbox.js`, `idempotency.js`). No business logic in `app/api/**/route.js`.
- Route handlers only: zod-validate, role-gate, call a service, shape the response.
- A **bounded context owns its tables** (`README.md` has the table). Never read another context's
  tables from your own repository — go through the owning context's repository/service. That
  ownership *is* the extraction seam; violating it destroys the point of the codebase.
- Data owned by an **extracted service is reached only over HTTP**, never by SQL:
  - **every** call from the monolith to a service is a function in `lib/clients/` — that is what the
    Pact contracts (Step 6 / E7) exercise: `payments.js#createIntent` (sync, shared `INTERNAL_TOKEN`),
    `payments.js#getWallet` and `notifications.js#listNotifications` (as the user);
  - Server Component pages that show service-owned data call those clients with
    `upstreamContext()` (`lib/http/upstream.js`: the `edemand_token` cookie as `Bearer`,
    `X-Request-Id`, `traceparent`); they go through `getUpstreamJson()` (`lib/clients/upstream.js`,
    `cache: 'no-store'`, never throws: `{ ok, status, data }`). A new call to a service gets a client
    function **and** a Pact interaction, not an inline `fetch` in a page;
  - the monolith keeps a **local copy** where it needs one (e.g. `orders.gateway_ref`,
    `orders.payment_status`) instead of reading Payments' tables.

### Imports

`package.json` `imports` maps `#lib/*` → `./lib/*`. Everything under `app/` imports via
`#lib/http/...`, `#lib/modules/...`. Inside `lib/`, modules use **relative** paths (`../../db/index.js`).
Follow whichever convention the file you're in already uses.

### Route handler shape

Every file in `app/api/**` follows this exactly:

```js
export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export const POST = handle(async (req, { params }) => {
  const auth = await getAuth(req, "customer");    // throws 401/403 (async!)
  const input = parse(schema, await readJson(req)); // throws 400 + field details
  return json(body, { status: 201 });
});
```

- `handle()` (`lib/http/handle.js`) is mandatory — it derives the request id, stamps
  `X-Request-Id`, and funnels thrown errors through `toResponse`.
- **Throw typed errors** (`BadRequestError`/`UnauthorizedError`/`ForbiddenError`/`NotFoundError`/
  `ConflictError`/`ServiceUnavailableError` from `lib/errors.js`). Never construct an error
  `Response` by hand — `lib/http/respond.js` is the only place errors become HTTP. Error shape is
  always `{ error, requestId, details? }`; 5xx bodies are scrubbed.
- Responses use the **global web `Response`**, not `NextResponse` — that's what keeps handlers
  importable under plain `node --test`.
- Service-to-service routes live under `app/api/internal/**` (today: `POST /api/internal/events`).
  They authenticate with the `x-internal-token` header (`config.internalToken`), **never a user
  JWT**, and nginx blocks `/api/internal/` from outside. Since Step 4 events travel over RabbitMQ:
  the `/internal/events` HTTP endpoints (monolith and both services) are no longer called by any
  relay and remain only as a token-protected test / ops entry point.

### UI

Pages are **Server Components that call the service layer directly, in-process** (the honest
monolith read path) — e.g. `app/(customer)/services/[id]/page.js` imports
`#lib/modules/catalog/service.js`. Exceptions since Step 2: `/notifications`, `/provider/wallet`
and `/provider/dashboard` read from the extracted services via `lib/clients/` + `upstreamContext()`. Route groups
`(customer)` / `(provider)` / `(admin)` carry the three personas. Server-side identity comes from
**`await getSession()`** (`lib/http/session.js`, async since Step 3 — so a page that uses it is an
`async` Server Component), which verifies the httpOnly `edemand_token` cookie via `next/headers`;
it is UI-only and must never be used on the API path.

All **mutations** go through `fetch` to route handlers from the shared client components in
`app/_ui/client.js` (`Form`, `ActionButton`, `BookingForm`, …). Prefer extending those over writing
a new one-off client component. Styling is one hand-written `app/globals.css` with plain class names
(`panel`, `row`, `stack`, `muted`, `err`) — no CSS framework.

Auth tokens verify identically from either `Authorization: Bearer` (API + tests) or the
`edemand_token` cookie (browser) — see `lib/http/auth.js`.

### Database (monolith)

- One `better-sqlite3` connection, **synchronous**, cached on a `globalThis` Symbol
  (`lib/db/index.js`) so dev hot-reload can't open a second one. Because it's one shared sync
  connection, a service in one context can open `db.transaction()` and write through *another*
  context's repository atomically. That is relied on throughout.
- **Never `await` inside a `better-sqlite3` transaction** — it's synchronous. Network calls to a
  service happen *after* the transaction commits (see `placeBooking`).
- The DB is **dropped, migrated and reseeded on every boot** (`lib/db/bootstrap.js`, called from
  `instrumentation.js`). There is no migration history: to change the schema, edit
  `lib/db/schema.js` and `lib/db/seed.js`. **Data is not durable** — never write code or advice that
  assumes persistence across restarts. (The services' Postgres schemas are in
  `services/*/src/schema.js`; Payments seeds wallets for `SEED_PROVIDER_IDS`, matching the
  monolith's provider ids.)
- `sqlite_sequence` for `orders` is primed so the **first booking on a fresh boot is always id 8001**
  (`config.firstOrderId`). Tests assert this.
- Money is **integer cents** everywhere. Tax is one flat `config.taxPercent` (7%), snapshotted onto
  each `order_item` at booking time.
- `lib/config.js` is the only place that reads `process.env` (plus `db/index.js` resolving
  `DB_PATH`). Add new settings there. Step 2 added `PAYMENTS_URL`, `NOTIFICATIONS_URL`,
  `INTERNAL_TOKEN`, `RELAY_INTERVAL_MS`. Step 3 removed `JWT_SECRET` /
  `JWT_EXPIRES_IN` and added `KEYCLOAK_URL`, `KEYCLOAK_REALM`, `KEYCLOAK_ISSUER`, `JWKS_URL`,
  `JWT_AUDIENCE`, `KEYCLOAK_CLIENT_ID`, `KEYCLOAK_ADMIN_CLIENT_ID`, `KEYCLOAK_ADMIN_CLIENT_SECRET`.
  Step 4 removed `EVENT_SUBSCRIBERS` (HTTP delivery is gone) and added `AMQP_URL` (all three
  processes; default `amqp://guest:guest@localhost:5672`), plus, in the monolith,
  `PAYMENT_TIMEOUT_SECONDS` (default 900) and `SWEEP_INTERVAL_MS` (default 5000) for the saga timeout.
  The RabbitMQ hardening added, to all three processes, `PUBLISH_TIMEOUT_MS` (default 5000),
  `CONSUMER_RETRIES` (default 5) and `CONSUMER_RETRY_BASE_MS` (default 500).
  Step 5 added, in the monolith, `PAYMENTS_TIMEOUT_MS` (default 2000), `PAYMENTS_MAX_RETRIES` (3),
  `PAYMENTS_BACKOFF_BASE_MS` (200) and `PAYMENTS_BACKOFF_CAP_MS` (2000) for `POST /intents`, and, in
  Payments, the fault switches `FAULT_DROP_REPLIES`, `FAULT_DELAY_REPLIES`, `FAULT_DELAY_MS` and
  `FAULT_DOWN_MS` (all default 0 = off). New integer settings use `intEnv()`: 0 is accepted, an empty or
  malformed value falls back to the default.

## Gotchas

- `better-sqlite3` is a native addon and must stay in `next.config.js`
  `experimental.serverComponentsExternalPackages`, or `output: "standalone"` traces the wrong binary.
- `experimental.instrumentationHook: true` is required for `instrumentation.js` on Next 14.2 — the
  DB bootstrap and relay won't run without it.
- `openapi.yaml` documents the full API surface; keep it in step when adding or changing a route.
  The extracted routes keep their old public URLs — nginx decides who serves them.
- Adding a route that an extracted service should serve means **editing `gateway/nginx.conf`**
  too, or the request silently lands on the monolith (404). Anything under `/api/internal/` must
  stay unreachable from outside.
- The product name changed (eDemand → Bangkok Homeservice) **only** course-facing. Identifiers, the
  DB file (`data/edemand.db`), the cookie (`edemand_token`), and the package names still say
  `edemand` — leave them alone.
- **Do not run `npm audit fix --force`.** `npm audit` reports advisories (critical `next`; high
  `nanoid`/`postcss`/`source-map-js`/`zod`; moderate `uuid`). The deps are pinned on purpose as the
  course baseline, and `--force` would bump `next`, `zod`, `postcss` and `uuid` across majors — zod 4
  alone would break every route's validation. Left as-is deliberately (team decision, 2026-11-02).
- **Migration work in scope** (per `docs/STEPS.md`): Step 2 extraction + nginx gateway, Step 3
  (Keycloak, per-service JWT verification, ownership, BOLA), Step 4 (outbox, RabbitMQ, idempotent
  consumers, DLQ, saga), Step 5 (timeouts, retries, fault switches, the race demo) and Step 6
  (OpenTelemetry, Prometheus/Grafana, Pact) are done. What is left is assembly (STEPS 7–11): the
  combined clean-clone boot, the four demo scripts, the dossier, OWNERS.md. All of this is **in scope**
  — don't refuse or second-guess it; follow `docs/STEPS.md` for each step's "done when" criteria.
- Still out of scope: real payment gateways, chat, cart, subscriptions, SOAP/WSDL.
