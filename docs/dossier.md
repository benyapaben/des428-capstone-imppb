# Bangkok Homeservice with Payments and Notifications moved out: our architecture dossier

**DES428 Web Services and Service Architecture · Capstone Technical Report · Team 5 (imppb)**

| Item | Detail |
|---|---|
| Team | Team 5 (imppb): Chatyapa, Phattharathida, Proud, Pornphawit, Benyapa |
| Repository | `benyapaben/des428-capstone-imppb`, submitted commit tagged `capstone-final` |
| System | Bangkok Homeservice (code name `edemand`), two parts moved out (Payments & Wallet, Notifications), eleven containers |
| One command | `bash scripts/init-env.sh && docker compose up -d --build --wait` |
| Length | about 9,000 words in the whole file, tables included, and about 7,030 in sections 1 to 8 (by `wc -w`, which also counts table pipes and symbols: about 10,150 and 7,930) |

**Who owns what.** Each owner built the area, can explain every line of it, and answers for it in the defence.

| Area | Owner (student ID) | Answers for | Main files |
|---|---|---|---|
| A. Extract and route | Chatyapa Maneesuwan (6622781399) | both extracted services and their databases, the gateway's routes, Booking's call to Payments and its compensation | `services/payments/`, `services/notifications/`, `gateway/nginx.conf`, `lib/http/upstream.js`, `lib/clients/notifications.js` |
| B. Secure | Phattharathida Yimphoung (6622772356) | the Keycloak realm, the token check in all three processes, ownership checks, the BOLA fix | `deploy/keycloak/edemand-realm.json`, `lib/http/auth.js`, `lib/http/jwks.js`, `services/*/src/http.js`, `deploy/keycloak/step3-evidence.sh` |
| C. Keep data correct | Proud Pitugkittikul (6622770665) | the outboxes, the relays, RabbitMQ topology, idempotent consumers, the DLQs, the saga | `lib/outbox/`, `lib/amqp/connection.js`, `services/*/src/amqp.js`, `services/payments/src/relay.js`, `test/saga.test.js`, `deploy/rabbitmq/step4-evidence.sh`, `deploy/rabbitmq/amqp-robustness-evidence.sh` |
| D. Survive failure | Pornphawit Sakunasing (6622770590) | the timeout and retries on `POST /intents`, the fault switches, the wallet race | `lib/clients/payments.js`, `services/payments/src/faults.js`, `services/payments/test/race.test.js`, `deploy/step5-evidence.sh` |
| E. Observe and ship | Benyapa Tawunwoot (6622770509) | traces, correlated logs, metrics, the RED dashboard, the Pact contracts | `lib/otel.js`, `lib/http/trace.js`, `lib/logger.js`, `lib/metrics.js`, `services/*/src/otel.js`, `deploy/observability/`, `test/contracts/`, `services/*/test/contracts/`, `.github/workflows/contracts.yml`, `deploy/step6-evidence.sh` |

## About this report

This is the architecture dossier of our final system: enough for a new engineer to run and operate it
without us. Sections 1 to 7 are the seven required sections. Section 8 compares our tools with industry,
Appendix A lists every piece of evidence, and Appendix B lists what we have not built.

**Scope.** We moved two parts out of the monolith, Payments & Wallet and Notifications. The monolith keeps
Identity (credentials moved to Keycloak), Catalog, Provider Profile, Booking, Bidding and Reviews.

**Evidence.** A tag such as (E7) points to row E7 of Appendix A, which says whether the number comes from a
recorded run or from the code. Paths are relative to the repository root.

---

## 1 System map

Bangkok Homeservice is a home-services marketplace. A customer books work from an approved provider, or posts
a custom job and accepts a bid. The provider confirms, starts, and closes the job only with a one-time code the
customer holds, and the provider's wallet is credited. We inherited a **monolith**: one Next.js process over
one SQLite file, in eight bounded contexts. We moved two out. Figure 1 is the system our one command starts.

```
                    ┌─────────────────────────────┐
 Browser / curl ─B1─▶  gateway  nginx :8080       │  the only door; routes by path, checks no token
                    │  /api/internal/ → 404  (B9)  │
                    └──┬──────────┬──────────┬────┘
                    B4 │       B2 │       B3 │
                       ▼          ▼          ▼
 ┌───────────────────────┐ ┌──────────────────┐ ┌──────────────────────┐
 │ monolith (edemand)    │ │ payments         │ │ notifications        │
 │ Next.js + SQLite      │─│ Express          │ │ Express              │
 │ Identity, Catalog,  B6│▶│ pay-db (B8)      │ │ notif-db (B8)        │
 │ Providers, Booking,   │ │ + outbox, relay  │ │                      │
 │ Bidding, Reviews      │ │ fault switches   │ │                      │
 │ events outbox, saga   │ │                  │ │                      │
 └──────────┬────────────┘ └────────┬─────────┘ └──────────┬───────────┘
            │ B7                    │ B7                   │ B7
 ┌──────────▼───────────────────────▼──────────────────────▼───────────┐
 │ rabbitmq  exchange edemand.events (topic) · edemand.dlx · 3 DLQs     │
 └──────────────────────────────────────────────────────────────────────┘
 keycloak :8081 ── B5: all three apps fetch its keys and check every token themselves
 jaeger :16686 · prometheus :9090 · grafana :3001 ── B10: spans pushed, /metrics pulled
 monolith pages ── B11: /provider/wallet, /provider/dashboard → payments; /notifications → notifications
                  (synchronous reads, direct inside the network, with the user's token)
```

*Figure 1. Our boundary map: eleven containers, one door, eleven boundaries (B1 to B11). Section 2 gives an
account of each.*

**1.1 Reading the map.** Every request from outside enters through one door, the **gateway**, on port 8080.
The gateway sends the payment and wallet addresses to the Payments service, the notification addresses to
the Notifications service, and everything else to the **monolith remnant**. Each part owns its own database.
Keycloak, the **identity provider**, issues tokens, and each application checks every token itself. Changes
other parts must react to travel as **events** through RabbitMQ, the **message broker**.

A **solid line** is a synchronous HTTP call: the caller waits, so a failure on the other side becomes the
caller's failure. We kept solid lines only where a person waits: browser to gateway, gateway to the route's
owner, Booking to Payments for the payment intent the booking response must contain (B6), and three pages that
show a service's data while the user waits (B11). Everything else
is an event (B7): wallet credits, refunds, "order paid", notifications and ratings wait in a queue if their
receiver is down.

Two arrows are missing on purpose: nothing joins the gateway to Keycloak, because the gateway never judges a
token (D4), and Notifications calls no other service; it only fetches Keycloak's public keys (D2).

**1.2 The containers.** Every container is named `edemand-<service>-1`. A **health check** is a command
Docker runs at a fixed interval to ask whether a container is ready; `--wait` returns when all pass.

| Container | Image | Its job | Port | Health check |
|---|---|---|---|---|
| gateway | nginx 1.27 (alpine) + `gateway/nginx.conf` | the only door: routes, blocks internal paths | 8080 | `/gateway/health`, 10 s |
| edemand | built from `./Dockerfile`: Next.js 14 standalone | the remnant: six contexts, SQLite, outbox, saga sweeper | 3000 (debugging only) | `/api/health`, 10 s |
| payments | built from `./services/payments`: Express on Node 20 | intents, wallet, its outbox; fault switches | none | `/health`, 10 s |
| notifications | built from `./services/notifications`: Express on Node 20 | messages per user, from events | none | `/health`, 10 s |
| pay-db, notif-db | PostgreSQL 16 (alpine) | one database each | none | `pg_isready`, 5 s |
| rabbitmq | RabbitMQ 3.13 with management | exchange, three queues, three DLQs | 5672, 15672 (UI) | `rabbitmq-diagnostics ping`, 10 s |
| keycloak | Keycloak 26.0, `start-dev --import-realm` | realm `edemand`: users, clients, signing keys | 8081 | `/health/ready` on port 9000, 10 s |
| jaeger | Jaeger all-in-one 1.62, 384 MB cap | receives spans | 16686 | admin port, 10 s |
| prometheus | Prometheus 2.55.1, 256 MB cap, 1-day retention | scrapes `/metrics` every 5 s | 9090 | `/-/ready`, 10 s |
| grafana | Grafana 11.3.1, 256 MB cap | the provisioned RED dashboard | 3001 | `/api/health`, 10 s |

**1.3 What each part owns.** Figure 1's lines B1 to B11 are explained in the ledger (2.1). A part *owns* a fact when it is the only part allowed to change it.

| Part | Owns | Does not own |
|---|---|---|
| gateway | the route table; the 404 for internal paths; its own health line | any data; any token decision |
| monolith | users' rows, catalog, providers, orders and slots, jobs and bids, reviews; the outbox; a copy of `gateway_ref` and `payment_status` | intents, wallets, notifications: only by HTTP or events |
| payments | `payment_intents` (with `customer_id`, `provider_id`), `transactions`, `provider_wallets`, `webhook_events`, its `outbox` | orders: it learns of them only by event |
| notifications | `notifications` | everything else; it calls no other service, only fetches Keycloak's public keys |
| Keycloak | credentials, clients, signing keys, token lifetime (12 h) | what a token may do inside a service |
| RabbitMQ | messages in flight, in durable quorum queues | what a message means; retry rules are in the consumers |

`test/schema-split.test.js` asserts that the moved tables no longer exist in the monolith's schema, and a
search of the monolith's modules for them finds nothing (E10).

---

## 2 Boundary decisions

A **boundary decision** records where one part ends, what may cross, why, and at what cost.

**2.1 The boundary ledger.**

| Boundary | What crosses it | The decision: because ... | ... at the cost of |
|---|---|---|---|
| **B1** front door: client to gateway | every outside request, HTTP on 8080 | callers never learn which part answers, so a part can move out with its old URLs | one more hop; gateway down means nothing gets in |
| **B2** payments seam: gateway to payments | intents (sync), simulate, webhook, wallet, transactions | money has its own invariants (one intent per order, one credit per job) and transactions | Booking crosses the network to take a payment (B6) |
| **B3** notifications seam: gateway to notifications | list and mark-read of a user's notifications | notifications are written only from events, so producing them can live behind a queue; only reading the inbox is synchronous (B11) | a second service and database for a feature with no business rules |
| **B4** the remnant: gateway to monolith | everything not moved | strangler fig: old code serves until a part moves out | a new extracted route missing from `nginx.conf` lands on the monolith |
| **B5** token check in every app | a bearer token on every call; Keycloak's public keys into each app | no service trusts the hop in front; each checks signature, issuer, its audience, expiry | a check per call; a hard dependency on Keycloak's keys (6.1) |
| **B6** Booking to Payments, synchronous | `POST /intents` with `Idempotency-Key = order_id` | the booking response must carry a payment reference | a network call that needs timeout, retries and compensation (6.3) |
| **B7** events through RabbitMQ | eight event types in one envelope, with a message id and `traceparent` | a slow or stopped consumer cannot slow or fail the producer | copies disagree briefly; messages may arrive twice; a broker to run |
| **B8** one database per service | nothing: no service reads another's tables | a shared database would tie together again what the seam split | no join of orders with intents; the monolith copies payment status |
| **B9** internal routes closed at the door | nothing: `/api/internal/` and `/api/metrics` get 404 | a leaked internal token must not open them from the internet | operators call them from inside the network |
| **B10** observability | spans pushed; metrics pulled every 5 s | one request can be followed across all three apps | three more containers; traces kept in memory |
| **B11** monolith pages to services, synchronous reads | `GET /api/provider/wallet` for `/provider/wallet` and `/provider/dashboard`, `GET /api/notifications` for `/notifications`, called directly inside the network with the user's cookie as `Bearer` and `cache: 'no-store'` (`lib/clients/`) | a page that shows a service's data asks the service, never its tables | the page shows "temporarily unavailable" while the service is down; covered by the Pact contracts (E22) |
| **K1** kept: Booking and Bidding together | nothing: both write `slot_holds` | the double-book guard `UNIQUE(provider_id, service_date, slot_time)` needs one database | they still deploy with the monolith |
| **K2** kept: Catalog and Provider Profile in the monolith | nothing crosses; ratings already arrive by event | a third service would fix no pain we measured | catalog changes ship with the monolith |

**2.2 The boundaries we kept.** We did not start with the course's "Providers / Booking" seam, for two
reasons we can check. Booking and Bidding both insert into `slot_holds`, whose unique index is the
physical guard against a double-booking (one 201 and one 409 for the same slot, `test/booking.test.js`);
split them and that guarantee needs a reservation service. And our first cut already shrank the blast
radius: with Payments stopped, the catalog answered 200, 20 of 20 (E8).

Catalog and Provider Profile (K2) would be the next cut; their one coupling, the rating, already travels by
event (5.6).

**2.3 Defending the seams we cut.** Each decision has a claim, the real alternative we rejected, evidence
from our runs that would read differently under that alternative, and the tradeoff we accept.

**D1. Payments & Wallet out of the monolith (B2, B8).**

- *Claim.* Payments, its four tables and its webhook moved into their own service with their own Postgres,
  and Booking marks its own orders paid when it receives `payment.succeeded`.
- *Alternative we rejected.* Leave Payments inside the monolith. That is simpler: one deploy, one
  transaction for the booking and its intent, no event and no broker.
- *Evidence.* With the Payments container stopped, the catalog still answered 200, 20 times out of 20 (E8).
  Under the alternative, stopping Payments stops every page. The monolith's modules name none of the moved
  tables (E10).
- *Tradeoff.* Booking crosses the network to create an intent (D5). `payment_status` on an order is now a
  copy, updated by event.

**D2. Notifications out, fed only by events (B3, B7).**

- *Claim.* Notifications is its own service that only consumes events and writes its own table. It calls
  no other service (it only fetches Keycloak's public keys), and no part calls it while handling a booking
  or a payment; only the inbox page reads it while the user waits (B11).
- *Alternative we rejected.* Keep notifications inside the monolith as a table written in the same
  transaction as each change. That is immediate and needs no broker.
- *Evidence.* With Payments stopped for about 160 s, Notifications kept consuming its own queue, and its
  queue stayed at 0 while `payments.events` held 2 (E3). Under the alternative, a fault in the notification
  write fails the booking itself.
- *Tradeoff.* A notification appears a moment after the change, and a second service and database to run.

**D3. Events through a broker with an outbox, not the Step 2 HTTP relay (B7).**

- *Claim.* Each change writes its event to an outbox in the same transaction. A relay publishes it to
  RabbitMQ with publisher confirms, and each consumer reads its own durable queue.
- *Alternative we rejected.* Keep the Step 2 relay, which POSTed each event to every subscriber over HTTP.
  It had no broker to run and no queues to declare.
- *Evidence.* With RabbitMQ stopped, a booking still got 201, and its event was published after the restart
  (E2, row "outage"), and a poison message landed in `payments.events.dlq` while the queue kept draining (E2,
  row "DLQ"). Under the HTTP relay, one subscriber down, or one message that always failed, blocked the line.
- *Tradeoff.* A broker to run and watch, duplicates every consumer must drop (5.3), and messages in a DLQ
  that wait until someone reads them.

**D4. The token is checked in every app, not only at the gateway (B5).**

- *Claim.* The gateway checks no token. Each of the three apps verifies every token itself, against its own
  audience.
- *Alternative we rejected.* One lock: the gateway verifies the token fully, and the services trust whatever
  reaches them. It saves a signature check per call and keeps token code out of the services.
- *Evidence.* Through the gateway, forged, wrong-audience and expired tokens each got 401 from all three apps,
  21 rows out of 21 (E1). Calling an Express app directly, as a program inside the network could, with a token
  for the *other* service also gets 401 (E15). Under one lock at the gateway, that call would be accepted.
- *Tradeoff.* A token check on every call, three places to keep in step, and Keycloak's keys as a hard
  dependency: keys unreachable means 503 (6.1).

**D5. One synchronous call, made safe, instead of an asynchronous intent (B6).**

- *Claim.* Booking creates the payment intent with a synchronous `POST /intents` after its transaction
  commits: a 2 s timeout per attempt, up to 3 retries with full-jitter backoff, the same `Idempotency-Key`
  every time, and compensation if every attempt fails.
- *Alternative we rejected.* Make the intent an event, like everything else. Nothing would ever wait on
  Payments.
- *Evidence.* The customer needs the `gateway_ref` in the booking response to pay, and an event cannot
  return one. The call is safe: with the reply cut after the write, and with a reply slower than the timeout,
  the booking still got 201 and Payments still held exactly 1 intent. With Payments down, the caller got 503
  after about 1 s, the order was cancelled with 0 intents, and the slot could be booked again (E4). The same
  script against the code without retries failed all three fault rows (E5).
- *Tradeoff.* In the worst case a booking waits about 9.4 s before 503. A timed-out attempt can still commit
  in Payments after Booking has given up (G8).

---

## 3 Contracts

A **contract** is what a part promises its callers: the requests it accepts and the answers it gives. A
**consumer** calls a service and reads its answers; the **provider** is the service that answers. All three
apps answer errors in one shape, `{ "error", "requestId", "details"? }`, scrub 5xx bodies, and set
`X-Request-Id` on every response. `openapi.yaml` documents the 46 public paths; the extracted routes kept their
old URLs.

**3.1 The Payments API, through the gateway.**

| Method and path | Caller | Success | Errors |
|---|---|---|---|
| `POST /api/payments/simulate` `{ "order_id" }` | customer token | 200 `{ "ok": true, ... }`; the intent succeeds and `payment.succeeded` is written to the outbox | 401; 403 when the caller is not the intent's customer; 409 when the booking has no gateway payment |
| `POST /api/payments/webhook` | header `x-webhook-secret` | 200 `{ "received": true, ... }`, also for a replay | 401 wrong secret; 400 bad body |
| `GET /api/provider/wallet` | provider token | 200 `{ provider_id, balance_cents, commission_owed_cents, transactions[] }` for the caller only | 401; 403 for another role |
| `GET /api/customer/transactions` | customer token | 200, the caller's transactions | 401; 403 |

**3.2 The Notifications API, through the gateway.**

| Method and path | Caller | Success | Errors |
|---|---|---|---|
| `GET /api/notifications` | any user token | 200, the caller's notifications, keyed by `(role, app_id)` | 401 |
| `POST /api/notifications/{id}/read` | any user token | 200 | 401; 403 when it is someone else's; 404 unknown |

**3.3 The monolith remnant, through the gateway.** Everything else in `openapi.yaml`: auth, catalog, provider
profile, bookings, jobs and bids, reviews, admin. `POST /api/bookings` replays its stored answer for a repeated
`Idempotency-Key`.

**3.4 Answers the gateway writes itself.**

| Status | When | Recorded |
|---|---|---|
| 404 | any path under `/api/internal/`, and `/api/metrics` | E9 (`/api/internal/events` → 404) |
| 200 `{"status":"ok"}` | `GET /gateway/health` | read, `gateway/nginx.conf` |
| 502 / 504 | 502 when the upstream is not listening (connect limit 2 s); 504 when it does not answer within 15 s | E19 (502 in 0.002 s; 504 at 15.0 s; a 9.5 s answer still 200) |

**3.5 The internal contract: `POST /intents`.** This is the only synchronous call from the monolith that
changes data in a service, made after the booking transaction commits (`lib/clients/payments.js`). The other
synchronous calls are the page reads of B11, which use the public endpoints in 3.1 and 3.2.

```
POST http://payments:4002/intents
x-internal-token: <INTERNAL_TOKEN>
idempotency-key: 8001                  # must equal order_id, on every attempt
traceparent: 00-<trace id>-<span id>-01
{ "order_id": 8001, "amount_cents": ..., "customer_id": 1, "provider_id": 1 }
```

| Answer | Meaning | Retried? |
|---|---|---|
| 201 + intent | created | no |
| 200 + the same intent | the key was seen before; the stored intent is returned | no |
| 400 | bad body, or `Idempotency-Key` ≠ `order_id` | no |
| 409 | the same key with a different body: amount or customer differ from the stored intent (`services/payments/src/service.js`) | no |
| 401 | missing or wrong internal token | no |
| 5xx, timeout, network error | Payments down, slow or cut off | yes, up to 3 times |

The promise behind "200 on a repeat" is `payment_intents.order_id UNIQUE` plus the rule that the key equals
the order id: the same guarantee Step 5's primary key gives, without a schema change.

**3.6 The events.** Every producer publishes the same envelope to the durable topic exchange
`edemand.events`, with the event type as routing key, `persistent: true`, `messageId = "<source>:<id>"`
(the consumers' dedupe key), and a `traceparent` header.

```json
{ "source": "monolith", "id": 42, "type": "booking.completed", "aggregate_type": "order",
  "aggregate_id": 8001, "occurred_at": "...",
  "payload": { "order_id": 8001, "total_cents": ..., "commission_cents": ..., "provider_earnings_cents": ...,
               "customer_id": 1, "provider_id": 1, "payment_method": "gateway" } }
```

| Event | Producer | Consumers and effect |
|---|---|---|
| `booking.completed` | monolith | payments credits the wallet (gateway) or books commission owed (cash); notifications messages the customer |
| `booking.cancelled` | monolith | payments refunds or voids; `reason` is `customer_cancelled`, `payment_unavailable`, `payment_timeout` or `late_payment` |
| `payment.succeeded`, `payment.refunded` | payments | monolith marks its order paid or refunded; notifications |
| `review.created` | monolith | monolith recomputes ratings; notifications messages the provider |
| `booking.status_changed`, `bid.accepted`, `provider.approved` | monolith | notifications |

Each consumer has one queue (`payments.events`, `booking.events`, `notifications.events`) bound to the event
types above, and drops duplicates through a `processed_messages` primary key in the effect's transaction (5.3).
All three are quorum queues with `x-delivery-limit: 3` and dead-letter exchange `edemand.dlx`, each with a
`<queue>.dlq`. Every process declares the whole topology on start, so no event is dropped if a consumer
starts late; `test/amqp-copies.test.js` keeps the three copies of that code identical.

**3.7 Changing a contract.** A **compatible change** is one every existing consumer survives untouched; a
**breaking change** forces at least one consumer to change.

- *Adding a field* to an event payload or a response is compatible: consumers read the fields they need and
  ignore the rest.
- *Renaming or removing a field* is breaking. We would ship the new field beside the old one, or a new event
  type, and remove the old one only when no consumer reads it.

Every HTTP endpoint validates its input with zod and answers 400 to an unknown shape, so a broken sender
fails loudly. Pact consumer-driven contracts for monolith → Payments (`POST /intents` 201 and 200,
`GET /api/provider/wallet`) and monolith → Notifications (`GET /api/notifications`) run in
`.github/workflows/contracts.yml`: the consumer job writes the pact files, and one job per provider verifies
them against the real service on a real Postgres. Run locally with `act`, all three jobs pass; with one field
of Payments' intent renamed on purpose, the payments provider job fails on exactly the two `POST /intents`
interactions (E22).

---

## 4 Security model

**4.1 Who the callers are.** A **token** is a signed **JWT** from Keycloak that says who the caller is;
whoever holds it may use it (**bearer**). Our callers are people: they log in by **password grant** through the
monolith's login routes, which set the same httpOnly `edemand_token` cookie as before.

| Setting | Value | Where |
|---|---|---|
| Realm | `edemand`, 7 seed users | `deploy/keycloak/edemand-realm.json` |
| Login client | `web`, Direct Access Grant | realm |
| Audiences | `edemand-api`, `payments-api`, `notifications-api` | realm |
| Claims | `app_id` (the monolith id in that role's table), `role` | realm mappers |
| Registration | confidential client `edemand-backend`, `manage-users` only | realm, `lib/clients/keycloak.js` |
| Token life | 12 hours, like the cookie | realm |
| Signature | RS256; no shared secret anywhere (HS256 and `JWT_SECRET` are gone) | all three apps |

**4.2 Three locks.** The first lock is the gateway, and it is deliberately weak: it only routes, and it closes
the internal paths (B9). The second lock is each app's token check. The third is each data access's ownership
check (4.3).

| Check (every app) | What a failure looks like | Recorded |
|---|---|---|
| Signature against Keycloak's public keys | forged payload or attacker's key → 401 `signature verification failed` | E1 |
| Audience must contain *this* app's API | `aud-test` token → 401 `missing required "aud" claim` | E1 |
| Expiry (no clock tolerance: `jose` default, none configured) | the same 60 s token, after the script waited 52 s for it to expire → 401 `"exp" claim timestamp check failed` | E1 |
| Issuer pinned to `http://localhost:8081/realms/edemand` | wrong issuer → 401 | E15 (tests) |
| Keycloak's keys unreachable | 503, never a silent pass | `test/keycloak-auth.test.js` |

The monolith checks in `lib/http/auth.js#getAuth` (keys cached by `lib/http/jwks.js`, re-fetched on an
unknown key id at most every 10 s); the services in `services/*/src/http.js` with `jose`. Inside the network
the apps reach Keycloak as `keycloak:8080`, so `KC_HOSTNAME=http://localhost:8081` pins one issuer for every
token wherever it was fetched.

**4.3 Ownership: `(role, app_id)`, and the BOLA fix.** Ids are not unique across roles: customer #1,
provider #1 and admin #1 all exist. Every owner check therefore compares the pair, never the id alone.

| Rule | Enforced in | Test |
|---|---|---|
| A provider sees only their own wallet; the id comes only from the token | `GET /api/provider/wallet` → `getWallet(req.auth.sub)`; `?provider_id=2` is ignored | `payments.test.js`: admin #1 (same `app_id`) gets 403 |
| Only the intent's customer may simulate | `simulateSucceeded` compares `payment_intents.customer_id` | customer #2, provider #1 and admin #1 get 403; the intent stays unpaid |
| Mark-read only your own notification | `markRead` checks role and id, and the `UPDATE` repeats both | customer #1 cannot mark provider #1's message read |
| A customer reads only their own custom job | `bidding/service.js#getJob` | `test/bola.test.js`, 7 tests |

The last row is our **broken object-level authorization** fix. In the given code, `GET /api/jobs/:id` only
required a login, so any customer could read another customer's job: title, description, budget and
`customer_id`. We wrote the attack test first, saw it return 200, fixed `getJob`, and saw the same test return
403 (E16). With the role comparison removed from `markRead`, the ownership test fails with `expected 403, got
200` (E15), so the tests catch a regression.

**4.4 What is open, and why.**

| Surface | Who can reach it | Why it is open | Risk we accept |
|---|---|---|---|
| `/api/payments/webhook` | anyone who holds the webhook secret | the payment gateway calls it server to server | one shared secret; replays are harmless (`gateway_event_id UNIQUE`) |
| `POST /intents`, `/internal/*`, `/metrics` on the services | containers inside the network | service-to-service and scraping | one shared `INTERNAL_TOKEN` for all callers (G4) |
| Keycloak admin, RabbitMQ UI, Grafana admin (Grafana also lets anyone view) | whoever has this machine's `.env` | operators need them | their passwords, like every secret, are random per machine in the git-ignored `.env`; none is in a committed file (E28) |

The fault switches are internal-only and bounded (at most a 60 s delay or a 10-minute outage).

---

## 5 Consistency model

A **transaction** is a group of writes that all happen or none do. We have them inside each part, not
across the seams, where a copy catches up a little later: **eventual consistency**.

**5.1 Strong inside each part.**

- **Place booking is one `BEGIN IMMEDIATE` transaction**: order, items, `slot_holds` and the outbox event
  commit together or not at all. A slot clash leaves zero partial rows.
- **No double-booking**: the unique index on `slot_holds` gives one 201 and one 409 for two concurrent
  bookings of one slot. The availability read is only advisory.
- **Bid accept and completion are conditional writes**, never read-then-write:
  `UPDATE ... WHERE status='open'` and `UPDATE ... WHERE status='started' AND otp=?`, then check how many rows
  changed. `booking.completed` is written inside the completion's transaction, so it is emitted exactly once.
- **Network calls never happen inside a transaction.** `placeBooking` calls Payments only after it commits.

**5.2 Eventual across the seams.** Every change writes its event in the **same transaction** as the change:
the monolith to `events`, Payments to `outbox`. So an event exists exactly when its change exists. A **relay**
in each producer (`lib/outbox/relay.js`, `services/payments/src/relay.js`) wakes every 1 s, reads unsent rows
in id order, publishes each on a **confirm channel**, and marks it sent **only after the broker confirms**.
The first failure stops the pass, so order is kept. For one gateway booking that is paid and completed:

| Moment | monolith (SQLite) | broker | payments (`pay_db`) |
|---|---|---|---|
| booking saved, 201 returned | order `awaiting`, `payment_status` `pending`, intent ref copied | nothing yet | intent `requires_payment` |
| customer pays (simulate) | `payment_status` still `pending` | `payment.succeeded` in `booking.events` | intent succeeded, outbox row |
| monolith consumer applies it | `payment_status` `paid`, message id recorded | queue empty | unchanged |
| provider completes with the OTP | order `completed`, `booking.completed` in outbox | event in `payments.events` and `notifications.events` | wallet unchanged |
| payments consumer applies it | unchanged | queue empty | wallet credited once, message id recorded |

The 1 s relay interval bounds this window; after a ~160 s Payments outage both waiting events were applied
once it was back (E3).

**5.3 At least once in, exactly once in effect.** RabbitMQ promises **at-least-once delivery**: a message
may arrive more than once. Every consumer is **idempotent**: it inserts the message id into
`processed_messages(message_id PRIMARY KEY)` **in the same transaction** as the effect, and acks only after
the commit. A copy hits the primary key, changes nothing, and is acked. In the manual outage run, orders 8001
and 8002 each had exactly one `payout_credit` row after the outage (E3).

**5.4 Why the primary key, and not a check: the race we broke and fixed.** Step 5 asked us to show one race
broken, then fixed. The monolith's own races were already guarded, so we used one that exists only **after**
the split: the same `booking.completed` delivered to Payments several times at once.

| Commit | Dedupe | 10 concurrent deliveries, 3 runs |
|---|---|---|
| "Race demo (5.3), step 1" | `SELECT` the id; if absent, `INSERT` it (no primary key) | wallet credited 5×, 6×, 6× (E6) |
| "Race demo (5.3), step 2" | `INSERT ... ON CONFLICT (message_id) DO NOTHING` on a primary key, in the credit's transaction | credited 1×, 1×, 1× (E6) |

Under READ COMMITTED every `SELECT` runs before the others commit, so all see "not processed yet". The fix puts
the uniqueness in the write, so a racing copy waits on the first row and inserts nothing.
With a cold connection pool the test passed against the broken code (E18); it now warms the pool first.

**5.5 The saga: Booking orchestrates.** A **saga** is a chain of local steps across services, each with a
**compensating action** that undoes it.

| Step | Action | Compensation |
|---|---|---|
| 1 | create the order and its `slot_holds`, one transaction | cancel the order, release the slots |
| 2 | `POST /intents` (sync, same key every attempt) | every attempt failed: cancel (`payment_unavailable`), release the slots, emit `booking.cancelled` so Payments voids any intent it did create; the caller gets 503 |
| 3 | `payment.succeeded` marks the order paid | a later cancel emits `booking.cancelled`, and Payments refunds |
| timeout | unpaid after `PAYMENT_TIMEOUT_SECONDS` (900 by default): the sweeper `lib/outbox/saga.js` cancels (`payment_timeout`) | slots released, intent voided |
| late payment | `payment.succeeded` after the cancel: recorded as paid, then a second `booking.cancelled` (`late_payment`) | Payments refunds; the order stays `cancelled` with `payment_status` `refunded` |

With a 30 s timeout, the sweeper cancelled the unpaid order 8003 and its slot was booked again (E2). The timeout re-reads
the order inside the write lock (`onlyIfUnpaid`), so a payment that lands first wins; Payments' refund and void
are conditional, so a repeated `booking.cancelled` is harmless.

**5.6 Deliberately stale: the rating aggregate.** A review does not update the rating inline. The monolith's
own consumer of `review.created` recomputes it, so a fresh review leaves the rating stale until its event has
been relayed and consumed (`test/reviews-outbox.test.js`). This keeps Catalog decoupled from Reviews (K2).

**5.7 Edge cases.** A relay that dies after publishing but before marking publishes again, and a consumer that
dies before acking gets a redelivery; the inbox drops both. A body that is not JSON is dead-lettered at
once, and a publish the broker never confirms fails after 5 s and stays unsent (`lib/amqp/connection.js`).

---

## 6 Failure model

**6.1 What fails, and what happens.** "Recorded" means produced on the running stack; "read" means traced in
the code and tests only.

| What fails | What a caller sees | What the system does | How it recovers | Evidence |
|---|---|---|---|---|
| payments, briefly | gateway booking still 201 | retries `POST /intents` with the same key | automatic | recorded, E4 |
| payments answers 503 for longer than the retries (fault 3) | gateway booking 503 after ~1 s | cancels the order, releases the slot | book again once Payments is back | recorded, E4 |
| payments container stopped | gateway booking 503 after ~10 s; catalog still 200, 20 of 20; wallet 504 after 2 s | cancels the order, releases the slot | book again once Payments is back | recorded, E8 |
| payments as a consumer | nothing | `booking.completed` waits in `payments.events` | drained on restart, credited once each | recorded, E3 |
| notifications | inbox 504 after ~2 s; bookings and catalog unaffected | its events wait in `notifications.events` | drained on restart | recorded, E8 |
| the broker | requests still 201 | events wait in the outboxes | relays publish on reconnect | recorded, E2 |
| the broker restarts mid-delivery | nothing | handlers ack on a closed channel; logged, not thrown | redelivery; the inbox drops copies | recorded by `amqp-robustness-evidence.sh` (E12) |
| a service database, a few seconds | nothing | the handler is retried in-process for about 15.5 s | processed when the DB is back; nothing dead-lettered | recorded by `amqp-robustness-evidence.sh` (E12) |
| a poison message | nothing | retried, redelivered, then moved to `<queue>.dlq`; the queue keeps draining | someone reads the DLQ | recorded, E2 |
| the customer never pays | the slot is held | the saga cancels after the timeout | slot released, intent voided | recorded, E2 |
| a payment arrives after the order was cancelled | nothing | Booking records it as paid and emits a second `booking.cancelled` (`late_payment`) | Payments refunds; the order stays `cancelled` with `payment_status` `refunded` | read, `test/saga.test.js` |
| Keycloak | new logins and registrations 503; requests 503 once the cached keys are needed again | the monolith keeps its cached keys until an unknown key id; the services follow `jose`'s cache | start Keycloak | read, `lib/http/jwks.js`, tests |
| Jaeger or Prometheus | nothing: bookings, payments and notifications all work | no app depends on them; the apps hold finished spans and, after a ~40 s outage, delivered them once Jaeger was back; metrics are simply not scraped meanwhile | start them; traces stored before the stop are gone (memory storage), how long the apps can hold spans we did not measure | recorded, E24 |

**6.2 Every retry, wait and limit in the system.**

| Where | Setting | Value | Source |
|---|---|---|---|
| `POST /intents` | timeout per attempt; retries; backoff base and cap | 2 s; 3; 200 ms and 2 s, full jitter | `lib/config.js`, `lib/clients/payments.js` |
| relays | pass interval | 1 s | `RELAY_INTERVAL_MS` |
| publish | wait for a broker confirm | 5 s | `PUBLISH_TIMEOUT_MS` |
| consumers | prefetch; in-process retries; first backoff, doubling | 10; 5; 500 ms (~15.5 s per delivery) | each `amqp.js` |
| queues | delivery limit before the DLQ | 3 (so 4 deliveries; a poison message reached the DLQ after 62 s in our run, E26) | topology |
| consumers | reconnect after losing connection or channel | 2 s | each `amqp.js` |
| saga | payment timeout; sweep interval | 900 s; 5 s | `PAYMENT_TIMEOUT_SECONDS`, `SWEEP_INTERVAL_MS` |
| gateway to upstreams | connect; send and read time limits | 2 s; 15 s each (above the slowest booking, ~9.4 s) | `gateway/nginx.conf`, PR #18 (E19) |

**6.3 Surviving a failing Payments.** Our one synchronous call has a **timeout**, **retries with backoff and
jitter** (a growing, random pause) and an **idempotency key** (D5). Payments has three **fault switches**, set
by `FAULT_*` variables or `/internal/faults` (internal token, not routed by the gateway):

| Fault | What `POST /intents` does | Required outcome | Our run (E4) |
|---|---|---|---|
| 1 drop | saves the intent, then cuts the connection | one intent | 201, 1 intent, 1 retry |
| 2 delay | saves, then answers later than the 2 s timeout | one intent | 201, 1 intent, retry after the 2000 ms timeout |
| 3 down | answers 503 before writing anything | compensation, nothing stuck | 503 after 1 s, order cancelled, 0 intents, 3 retries; the slot booked again once Payments was back |

Drop and delay act **after** the write on purpose: the intent exists but the caller does not know it. The log
shows jittered waits such as 136, 373 and 438 ms (E7). Against code without the fixes, the same script failed
faults 1 to 3 and the race case (E5).

**6.4 Hardening the event path.** In our first Step 4 runs a few seconds of database outage sent real events to
the DLQ, because every exception was an immediate nack (E13). Since PR #13:

- A **failing handler** is retried in-process first: 5 times with doubling backoff (500 ms base, about 15.5 s
  total), so a brief database outage does not spend the broker's delivery limit. Only after all in-process
  retries fail is the message nacked for redelivery.
- **`ack`/`nack` on a closed channel** is caught and logged, never thrown: the broker redelivers, and the inbox
  deduplicates.
- A **failed publish** (no broker confirm within 5 s) drops the cached connection so the next relay tick
  reconnects — except when the broker has the connection blocked (memory/disk alarm), because a new connection
  would be blocked too.
- A **lost connection, closed channel or cancelled consumer** triggers a reconnect after 2 s.

With both service databases paused and RabbitMQ restarted mid-delivery, Payments and Notifications stayed up,
reconnected by themselves, and drained their queues once the databases resumed; a `booking.cancelled` that
arrived during a pay-db outage was processed once the database was back, with nothing dead-lettered (E12).

**6.5 What we chose not to build, and why.** A **circuit breaker** stops calling a service that keeps failing.
We have none. Our one synchronous call already fails fast when Payments answers 503 (about 1 s in fault 3),
and the event paths need none because queues absorb outages. Inside each service, every pooled Postgres
connection carries a `statement_timeout` (`DB_STATEMENT_TIMEOUT_MS`, default 5 s), so a stuck query fails
with error 57014 and frees its connection instead of holding it forever (E20, PR #20). Known gaps are in Appendix B
(G5, G8).

---

## 7 Operate and run

This is the section to open when something is broken and we are not there.

**7.1 Before you start.** You need Docker with Compose v2 (Docker Desktop running, on Windows or macOS), and
bash, curl and node for the evidence and demo scripts, plus openssl for beat 3 (Git Bash on Windows). Ports 8080, 8081, 3000, 3001, 5672, 15672,
9090 and 16686 must be free. Outside Docker the monolith needs **Node 20** (`.nvmrc`): the pinned
`better-sqlite3` does not install on Node 24. Memory is not the constraint: with Docker given 3.8 GiB, the
eleven containers peaked at 1,215 MiB through a fresh boot and all four demo scripts, and at 1,463 MiB after
three hours up, well inside the brief's 8 GB (E23). Keycloak alone is about half of it.

**7.2 Start it.**

```bash
git clone https://github.com/benyapaben/des428-capstone-imppb.git capstone-clean
cd capstone-clean
bash scripts/init-env.sh && docker compose up -d --build --wait
```

`scripts/init-env.sh` writes `.env` (git-ignored) with random secrets; compose refuses to start without it.

`--wait` returns only when every health check passes. **Always pass `--build`**: the images contain a copy of
the source, so without it an old image runs old code, which is how our first Step 3 run failed (E14).

**7.3 Prove it with a real booking.** `/health` only says a program is up. The proof is one booking across
every seam: as `nong@example.com` book with gateway payment (order
**8001** on a fresh boot) and pay; as `sparkle@example.com` confirm, start and complete it with the customer's
OTP. The wallet then shows the credit and the customer's notifications show the messages (7.8).

**7.4 Reset to first boot.** `docker compose down -v`. The monolith reseeds SQLite on every boot, so the first
booking is 8001 again. For new secrets, also `rm .env` before the one command.

**7.5 Screens, ports and seeded logins.**

| Address | What it is | Login |
|---|---|---|
| `http://localhost:8080` | the application, through the gateway | `nong@example.com` (customer), `sparkle@example.com` (provider), `admin@edemand.test`; password `eDemand-2026!` |
| `http://localhost:8081/admin` | Keycloak console | `admin` / `KEYCLOAK_ADMIN_PASSWORD` in `.env` |
| `http://localhost:15672` | RabbitMQ management | `RABBITMQ_USER` / `RABBITMQ_PASSWORD` in `.env` |
| `http://localhost:16686` | Jaeger | none |
| `http://localhost:9090/targets` | Prometheus targets | none |
| `http://localhost:3001` | Grafana, "eDemand RED: rate, errors, duration" | anonymous viewer, or `admin` / `GRAFANA_ADMIN_PASSWORD` in `.env` |

**7.6 The four demo scripts.** These are the four beats the brief asks for, in `scripts/`. Each talks to the
running stack only through the gateway, prints one row per check, and ends with `PASS` (exit 0) or `FAIL`
(exit 1). Each books its own slots on a random future day, so they can be run again and in any order. Their
expected output is in the README ("The four demo scripts").

| Beat | Command | What it proves | Our run (E25) |
|---|---|---|---|
| 1 happy path | `bash scripts/beat1-happy-path.sh` | one gateway booking paid and completed, each row naming the boundary it crosses (B1 to B8): login, catalog, booking with its intent in `pay_db`, payment, `payment.succeeded` marking the order paid, completion with the OTP, the wallet credited once, the customer's notifications | PASS, 10 rows, about 5 s; order 8001 on a fresh boot |
| 2 failure recovery | `bash scripts/beat2-failure-recovery.sh` | `POST /intents` survives the three fault switches: drop and delay give 201 with exactly one intent after a retry; down gives 503 after the retries, the order cancelled with 0 intents, and the same slot booked again once Payments is back | PASS, 5 rows, about 11 s |
| 3 auth rejection | `bash scripts/beat3-auth-rejection.sh` | no token, two forged tokens, a wrong-audience token and an expired token each get 401 from payments, notifications and the monolith; the BOLA attack on `GET /api/jobs/:id` gets 403 | PASS, 23 rows, about 65 s (`SKIP_EXPIRY=1`: about 5 s) |
| 4 find the trace | `bash scripts/beat4-find-the-trace.sh [trace id]` | a booking is one trace from edemand through `POST /intents` to payments; completing a job is one trace through `publish booking.completed` to both consumers; the same `trace_id` is in all three apps' logs; Prometheus counts the route as a pattern | PASS, 4 checks, about 11 s, with both span trees printed |

All four passed again on a clean clone of `main` (E27). Beat 4 also takes a trace id, for example the one
beat 1 prints, and shows that trace. The longer evidence
scripts behind each step stay as they were: `deploy/step2-evidence.sh` (E8–E10),
`deploy/keycloak/step3-evidence.sh` (E1), `deploy/rabbitmq/step4-evidence.sh` (E2; start the stack with
`PAYMENT_TIMEOUT_SECONDS=30` or its saga-timeout row is skipped), `deploy/rabbitmq/amqp-robustness-evidence.sh`
(E12), `deploy/step5-evidence.sh` (E4) and `deploy/step6-evidence.sh` (E21).

**7.7 When it will not start, and the tests.** Read the logs, last lines first: `docker compose logs <service>`.

| What you see | Cause | Fix |
|---|---|---|
| a token check fails with `invalid algorithm`, or old behaviour | an image from an earlier step is still running | `docker compose up -d --build --wait` from a fresh clone (E14) |
| every process logs `PRECONDITION_FAILED` | a queue argument changed while RabbitMQ kept the old declaration | `docker compose down -v`, then start again |
| logins fail after editing the realm | `Realm 'edemand' already exists. Import skipped` | `docker compose up -d --force-recreate --wait keycloak` |

```bash
docker compose --profile test run --rm --build test                 # monolith: in-memory, services faked
docker compose --profile test run --rm --build payments-test        # real Postgres
docker compose --profile test run --rm --build notifications-test   # real Postgres
docker compose --profile test rm -sf test-db
```

Observability and contracts (Area E). The evidence script needs the stack up; the Pact consumer runs without
it; the providers need Postgres (the `test-db` above); `act` needs the memory, so stop the stack first:

```bash
bash deploy/step6-evidence.sh                                       # one trace per seam, logs, RED metrics (E21)
node --test test/tracing.test.js test/metrics.test.js               # trace across the outbox, log fields, metrics
npm run test:pact                                                   # consumer: writes pacts/edemand-*.json
(cd services/payments && DATABASE_URL=postgres://postgres:postgres@localhost:<test-db port>/pay_test npm run test:pact)
(cd services/notifications && DATABASE_URL=postgres://postgres:postgres@localhost:<test-db port>/notif_test npm run test:pact)
docker compose down
act pull_request -W .github/workflows/contracts.yml \
  -P ubuntu-latest=node:20-bookworm --artifact-server-path /tmp/act-artifacts   # the CI pipeline (E22)
```

On an Apple Silicon Mac add `--container-architecture linux/arm64` to `act`.

The monolith suite (real route handlers, Payments, Keycloak and RabbitMQ faked) passes 119 of 119 on `main`
(E11); the service suites, against real Postgres, passed 36/36 and 14/14 on the Step 5 branch (E17) and
44/44 and 19/19 with the statement timeout (E20).

**7.8 Finding one booking.** A **trace** is the record of one request's whole journey; each timed step in it is
a **span**. To follow one booking:

1. **The ids.** The gateway mints an `X-Request-Id` (or keeps the caller's) and forwards it with
   `traceparent`. Every response carries both ids back: `X-Request-Id` and `X-Trace-Id`, so
   `http://localhost:16686/trace/<X-Trace-Id>` opens the request's trace directly.
2. **The logs.** Every log line inside a request or message handler carries `request_id`, `trace_id` and
   `span_id`, added by one `mixin` in each app's pino logger (`lib/logger.js`, `services/*/src/logger.js`).
   The `request_id` travels as W3C baggage next to `traceparent`: in the HTTP headers of calls between the
   apps, in the outbox row's `trace_context` column (`events.trace_context`, `outbox.trace_context`), and in
   the AMQP message headers. So a consumer's log line shows the id of the request that caused the event, and
   `docker compose logs edemand payments notifications | grep <request_id>` finds the booking in all three
   apps (E21).
3. **The trace.** In Jaeger, open the `trace_id`. Under the booking's server span in `edemand` there is one
   `POST /intents` client span **per attempt** (attribute `edemand.attempt`), each with Payments' server span
   and its SQL. Completing the job gives one trace across the broker (`publish booking.completed`, then the
   wallet credit and the message), because the outbox row stores the trace context.
4. **The dashboard.** Grafana's RED dashboard shows rate, 5xx share and p50/p95 latency per service and per
   route (`http_server_request_duration_seconds`), and the same for the event consumers
   (`messaging_process_duration_seconds`). Prometheus reads them every 5 s.

---

## 8 Industrial landscape

A **cross-cutting concern** is a job every service needs done. For each: what we ran, what carries it at
scale, its price, and the answer at our size.

| Concern, and what we ran | At scale, with its documentation | Running cost | At our size |
|---|---|---|---|
| **Front door.** nginx 1.27, one container, path routing | Kong or Envoy, several copies behind a load balancer (konghq.com, envoyproxy.io) | one more thing to run; every request passes it, so if it is down everything is down | not yet: nginx already routes our three apps, and now has time limits (E19) |
| **Identity.** Keycloak 26.0, one realm, `start-dev` | a Keycloak cluster with a real database, or a hosted service such as Auth0 or Okta (keycloak.org, auth0.com, okta.com) | every login needs it up, and every app needs its keys; hosted means a bill that grows with users | keep Keycloak; production mode and a database only once real users sign in |
| **Messaging.** RabbitMQ 3.13, one node, quorum queues | a RabbitMQ cluster, or Kafka for event streams (rabbitmq.com, kafka.apache.org) | a broker to run and watch; duplicates every consumer must handle | not Kafka: three queues, one consumer each; one node is enough |
| **Data consistency.** outboxes, 1 s relays, idempotent consumers, a sweeper-run saga | change data capture reading the database log (Debezium, debezium.io); a workflow engine such as Temporal for sagas (temporal.io) | a capture pipeline or an engine with its own database to run and upgrade | not at our size: two compensation steps do not need an engine |
| **Resilience.** timeout, retries, jitter and an idempotency key in one client; fault switches | the same policies in a service mesh such as Istio or Linkerd, plus circuit breakers (istio.io, linkerd.io) | a proxy beside every service: memory, settings, and one more thing to debug at night | no mesh: one synchronous call; gateway time limits are set (E19); an overall retry deadline next (G5) |
| **Observability.** OpenTelemetry straight to Jaeger all-in-one; Prometheus and Grafana | an OpenTelemetry Collector, clustered long-term storage, or a hosted service (opentelemetry.io, jaegertracing.io, grafana.com) | storage that grows with traffic and retention | yes at our size, but Jaeger keeps traces in memory and Prometheus keeps one day: a restart loses them |
| **Delivery.** one `docker compose up` on one laptop | a CI pipeline with a contract gate, deploying to Kubernetes (github.com/features/actions, pact.io, kubernetes.io) | a cluster to run and upgrade, and pipelines and contracts to keep current | not Kubernetes for eleven containers; the pipeline and the Pact gate already run, with `act` (E22) |

---

## Appendix A. Evidence register

Every number in this report and where it comes from. Recorded rows were produced by a team member on the
running stack; full output is in the named file or, for screenshots, our defence slides.

| ID | What | Value | Source |
|---|---|---|---|
| E1 | `step3-evidence.sh`, real Keycloak, fresh clone | 21 rows ALL PASS: valid → 200; no token, forged, wrong audience, expired → 401 on all three apps | `docs/step3-security-evidence.md`; slide "Area B · evidence" |
| E2 | `step4-evidence.sh`, `PAYMENT_TIMEOUT_SECONDS=30`, fresh clone of `main` at `3de725e`, 2026-11-14 | ALL PASS: topology; flow; outage (published after restart); DLQ = 1; saga cancels the unpaid order 8003 after the 30 s timeout; slot booked again | `docs/step4-evidence.md` (merged in PR #14) |
| E3 | Payments stopped as a consumer, by hand, 2026-11-12 (before PR #13) | stopped ~160 s; `payments.events` = 2, others 0; after restart orders 8001, 8002 one `payout_credit` each | `docs/step4-evidence.md` §2 |
| E4 | `step5-evidence.sh` on the Step 5 branch, 2026-11-14, five runs all PASS; rerun on `main` at `19baf6b`, 2026-12-04, ALL PASS | switch 404 at gateway; baseline, drop, delay: 201, 1 intent; down: 503 after 1 s, order cancelled, 0 intents, slot rebooked; race: 1 `payout_credit` (main run: wallet +54570) | `docs/step5-resilience-evidence.md` §1 (both runs) |
| E5 | the same script against code without the fixes | old client: faults 1–3 FAIL; broken dedupe: race FAIL 3 of 3 (2 `payout_credit`) | `docs/step5-resilience-evidence.md` §1 |
| E6 | `race.test.js`, 10 concurrent deliveries, 3 runs each | broken: credited 5×, 6×, 6× (suite 33/36); fixed: 1×, 1×, 1× (36/36) | `docs/step5-resilience-evidence.md` §3 |
| E7 | retry log lines of the down case | delays 136, 373, 438 ms; 100, 92, 327 ms; 33, 249, 179 ms; "unavailable after 4 attempts" | `docs/step5-resilience-evidence.md` §1 |
| E8 | `step2-evidence.sh` on `main` at `00caaa3`, 2026-12-04, ALL PASS: Payments, then Notifications, stopped | Payments down: 20 × `/api/services` all 200; wallet 504 after 2 s; gateway booking 503 after 10 s, same slot rebooked 201. Notifications down: catalog 200, booking 201, inbox 504 | `docs/step2-extraction-evidence.md` |
| E9 | gateway routing, same run | 11 public routes each answered by the expected upstream (nginx `upstream=`); `/api/internal/events` and `/api/metrics` 404 from nginx; 6 old UI URLs 200 with service data | `docs/step2-extraction-evidence.md` |
| E10 | moved tables, same run | `git grep` of `lib/modules` for the five table names: 0; no `CREATE TABLE` for them in the SQLite file; first booking 8001 with 1 intent in `pay_db` | `docs/step2-extraction-evidence.md`; `test/schema-split.test.js` |
| E11 | monolith suite on `main` at `cf8d23f`, rerun at `439a82d` | 119 tests, 119 pass, 0 fail (2026-12-02; again 2026-12-07) | `node --test test/*.test.js` |
| E12 | `amqp-robustness-evidence.sh`, fresh clone of `main` at `9993886`, 2026-12-05 | ALL PASS, 6 rows: after a RabbitMQ restart payments and notifications keep running, reconnect by themselves, process both events and drain their queues; after a `pay-db` outage payments keeps running, `booking.cancelled` is processed once the database is back (retried in-process), and `payments.events.dlq` stays 0 | `docs/step4-evidence.md` §5.1 |
| E13 | a database blip dead-lettered real events before PR #13 | found in Step 4 runs; fixed by in-process retries | PR #13; `docs/step4-evidence.md` §3 (4.5) |
| E14 | first Step 3 run failed | `invalid algorithm` from stale images; fresh clone passed 21/21 | team run log; slide "Our judgement" |
| E15 | token and ownership tests | wrong issuer, other audience, HS256, no `app_id`, unknown role → 401; role check removed → `expected 403, got 200` | `docs/step3-security-evidence.md` §1–2 |
| E16 | BOLA on `GET /api/jobs/:id` | attack test 200 before the fix, 403 after; 7 tests | `docs/step3-security-evidence.md` §3 |
| E17 | suites on the Step 5 branch, 2026-11-14 | monolith 109/109, payments 36/36, notifications 14/14 | `docs/step5-resilience-evidence.md` §5 |
| E18 | the race test with a cold pool | passed against the broken dedupe (`credited 1x`) until the pool was warmed | `docs/step5-resilience-evidence.md` §3 |
| E19 | gateway time limits, `nginx.conf` at `00caaa3`, nginx 1.24, stub upstreams | hung → 504 at 15.0 s; 9.5 s answer → 200; not listening → 502 in 0.002 s; on the stack, the wallet with Payments stopped: no answer in 30 s before, 504 in 2 s after (E8) | PR #18; `docs/step2-extraction-evidence.md` |
| E20 | service suites on `fix/db-statement-timeout` (PR #20, merged as `c9bf24b`), 2026-12-04 | payments 44/44, notifications 19/19; new `db-timeout.test.js`: `SHOW statement_timeout` = `300ms`, `pg_sleep(2)` cancelled with 57014, pool usable afterwards | `services/*/test/db-timeout.test.js` |
| E21 | `deploy/step6-evidence.sh` on `main` with the Area E code, 2026-12-05, two runs ALL PASS | 3 scrape targets up; `/api/metrics` 404 at the gateway; one booking = one trace edemand → `POST /intents` → payments (23 spans); one completed job = one trace through `publish booking.completed` to `process booking.completed` in payments and notifications; that `trace_id` in all three apps' logs; RED series for all three; routes as patterns; Grafana `edemand-red` provisioned | `docs/step6-observability-evidence.md` §1–3 |
| E22 | Pact in `.github/workflows/contracts.yml` with `act` 0.2.99, 2026-12-05 | consumer 5/5, provider payments and provider notifications pass, exit 0; with `gateway_ref` renamed in Payments: payments provider job fails on the two `POST /intents` interactions (`missing the following keys: gateway_ref`), exit 1 | `docs/step6-observability-evidence.md` §4–5 |
| E23 | memory, `docker stats` every ~2 s, summed over the eleven containers, Docker Desktop VM with 3.8 GiB (4,106,604,544 bytes), 2026-12-05 | fresh boot (`down -v`, `up --build --wait`, 184 s): peak 1,134 MiB; all four demo scripts right after: peak 1,215 MiB, of which keycloak 679, rabbitmq 177, payments 101, grafana 89, notifications 73, edemand 71, prometheus 56, notif-db 40, pay-db 30, jaeger 25, gateway 12; stack up 3 h, beats 1, 2, 4: peak 1,463 MiB (keycloak 773). The image build itself is not in these numbers | our run (`docker stats` samples, not stored in the repository) |
| E24 | Jaeger and Prometheus stopped, 2026-12-05 21:23 | `scripts/beat1-happy-path.sh` PASS in 5 s (order 8008 booked, paid, completed, wallet credited once, 4 notifications); catalog 200; 0 exporter error lines in the three apps' logs; both healthy again 11 s after `start`; the trace made during the outage was in Jaeger afterwards with 27 spans from edemand, payments and notifications; a trace from before the stop was not (in-memory storage); a new request's trace arrived within ~4 s; Prometheus targets all `up` again | our run |
| E25 | `scripts/beat1-happy-path.sh` to `beat4-find-the-trace.sh`, 2026-12-05, after `docker compose down -v` and a fresh boot | beats 1 to 3 in order, all PASS (beat 1: order 8001; beat 2: drop and delay 1 intent each, down 503 after 1 s with order 8004 cancelled and 0 intents, slot rebooked; beat 3: 23 rows); beat 4 PASS as the fourth run of that sequence; the README shows a later beat 4 run, made after the script was changed to retry printing the span trees (Jaeger once answered empty for a moment right after the check had found the trace); all four PASS again in the memory run (E23) | README "The four demo scripts" (recorded output) |
| E26 | a poison `booking.completed` (no payload) published to `edemand.events` on a fresh stack, `main` at `9993886`, 2026-12-05 | `payments.events.dlq` = 1 after 62 s, polled every 2 s; this matches 4 deliveries × about 15.5 s of in-process retries | `docs/step4-evidence.md` §5.2 |
| E27 | clean-clone rehearsal, 2026-12-05 21:56–21:59: `docker compose down -v --rmi local` removed every container, volume and locally built image of the project, then `git clone` of `main` at `9993886` into a new folder | `docker compose up -d --build --wait` exit 0 in 83 s, all 11 containers healthy; beats 1 to 4 PASS in 4, 11, 63 and 11 s (beat 1 order 8001, beat 2 orders 8002 to 8005, beat 4 order 8006). Base images and Docker's build cache were still on the machine, so a first-ever build takes longer (184 s in E23) | our run |
| E28 | secrets only in `.env`, branch `fix/secrets-env`, 2026-12-07 | without `.env` compose refuses (`required variable … is missing a value`); `scripts/init-env.sh` writes 7 random secrets and the RabbitMQ user name, mode `-rw-------`, git-ignored, and keeps an existing `.env`; after `down -v` the stack boots healthy in 100 s; Keycloak `edemand-backend` with the `.env` secret 200, with the old committed one 401 (so the realm placeholder is filled); registration 201; Keycloak `admin/admin` 401, RabbitMQ `guest/guest` 401, Grafana `admin/admin` only the anonymous viewer (admin API 403); beats 1 to 4, `step4` (SKIP_OUTAGE), `step5` and `amqp-robustness` evidence all PASS; suites: monolith 119/119, payments 44/44, notifications 19/19; with one secret emptied, payments and notifications stop at start (`INTERNAL_TOKEN is not set`) and edemand exits 1 (`FATAL: WEBHOOK_SECRET not set`) | our run |

## Appendix B. What we have not built

Known gaps, measured against the brief. IDs are kept stable because the text refers to them, so closed gaps
leave holes in the numbering; the closed ones are listed after the table.

| ID | Gap | What the brief asks | What we would do |
|---|---|---|---|
| G4 | one shared `INTERNAL_TOKEN` for every internal caller | least privilege between services | a client-credentials token per service, or mTLS |
| G5 | no overall deadline across the retries of `createIntent` (the gateway's own time limits were added in PR #18, E19) | area D: a timeout on every call across a seam | a total budget in `createIntent` |
| G7 | nothing replays or alerts on the DLQs | operating the event path | a replay tool and a Grafana alert on DLQ depth |
| G8 | a timed-out `POST /intents` attempt can commit after Booking compensated | area D: no stuck state | void intents of cancelled orders on a sweep |

**Closed since the first draft:** G1, the Pact contracts and their workflow are on `main` and pass under
`act` (E22); G2, one booking and one completed job recorded as single traces, with the dashboard (E21); G10,
`docs/step4-evidence.md` merged in PR #14; G3, every secret now comes from a git-ignored `.env` (E28).

## AI-use statement

We used an AI assistant (Claude) to help write and review code and tests, to write the evidence scripts
and the README sections, to explain concepts back to us, and to check this report's grammar and its facts
against the repository. The boundary decisions and the four-part defences (D1 to D5) are our own reasoning,
and every number and trace comes from our own recorded runs (Appendix A).
