\# Step 2 (Area A): extraction evidence



Owner: Area A (Chatyapa Maneesuwan). This file is the evidence for `docs/STEPS.md` Step 2:

Notifications and Payments \& Wallet are separate services with their own Postgres databases,

behind the nginx gateway, and the system still works for a user at the old URLs.



\## How to reproduce



From a clean clone, on a fresh stack (case 4 needs the first booking after a boot):



```bash

docker compose down -v

docker compose up -d --build --wait            # or: ... --wait gateway (only what the script needs)

bash deploy/step2-evidence.sh                  # about 1 minute; exit 0 = every row PASS

```



The script stops and starts `payments` and `notifications` itself, and always starts them again on exit.



\## What each case shows



| # | Done-when item (STEPS.md Step 2) | How the script checks it |

|---|---|---|

| 1 | The monolith no longer owns the moved tables | `git grep` for the five table names under `lib/modules` gives 0, and there is no `lib/modules/payments` or `lib/modules/notifications` |

| 2 | Each moved URL is served by its new owner through the gateway | status code plus the `upstream=` field nginx logs for that request (4001 Notifications, 4002 Payments, 3000 monolith); `/api/internal/` and `/api/metrics` are answered 404 by nginx itself; the monolith on :3000 no longer has `/api/provider/wallet` |

| 3 | The old UI URLs still work | the pages answer 200 through :8080; the three pages that read a service over HTTP (`fetchUpstream`) show its data, not the "temporarily unavailable" notice |

| 4 | Booking still works across the new seam | the first booking on a fresh boot is order 8001, its response carries the intent's `gateway\_ref` from Payments, `pay\_db.payment\_intents` has exactly one row for it, and the monolith's SQLite file holds no `CREATE TABLE` for a moved table (while `orders` is there) |

| 5 | A Payments outage is contained | while Payments is stopped the catalog answers 20 of 20, the wallet fails fast at the gateway, a gateway booking gets 503 and is compensated: once Payments is back the same slot books again |

| 6 | A Notifications outage is contained | while Notifications is stopped the catalog and bookings work; only the inbox fails, fast, at the gateway |



\## Recorded run



2026-12-04 19:08, `main` at `00caaa3`, Windows with Docker Desktop (engine 29.9.2), Git Bash.

Started with `docker compose up -d --wait gateway` after `docker compose down -v`: the gateway and the

seven containers it depends on were healthy after 37.2 s (images already built; the first build of the

three apps took 81 s).



```text

Step 2 evidence - 2026-12-04 19:08:22 - commit 00caaa3 - booking day 2027-02-22



== 1. Done-check: no moved table is named under lib/modules ==

git grep (payment\_intents|transactions|...|notifications) lib/modules PASS  0 matches

no lib/modules/payments or lib/modules/notifications             PASS  0 dirs



== 2. Gateway routing (no token unless stated) ==

GET  /api/notifications          -> Notifications                PASS  401 from notifications

POST /api/notifications/1/read   -> Notifications                PASS  401 from notifications

GET  /api/notifications (customer token)                         PASS  200 from notifications

POST /api/payments/simulate      -> Payments                     PASS  401 from payments

GET  /api/provider/wallet        -> Payments                     PASS  401 from payments

GET  /api/provider/wallet (provider token)                       PASS  200 from payments

GET  /api/customer/transactions  -> Payments                     PASS  401 from payments

GET  /api/services               -> monolith                     PASS  200 from monolith

GET  /api/bookings (customer)    -> monolith                     PASS  200 from monolith

POST /api/internal/events        closed at gateway               PASS  404 from gateway

GET  /api/metrics                closed at gateway               PASS  404 from gateway

monolith :3000 has no /api/provider/wallet any more              PASS  404



== 3. Old UI URLs through the gateway ==

/                    (home, monolith in-process)                 PASS  200, shows "eDemand"

/services/2          (catalog page)                              PASS  200, shows "Book this service"

/bookings            (customer)                                  PASS  200, shows "My bookings"

/notifications       (reads Notifications over HTTP)             PASS  200, shows "Notifications"

/provider/wallet     (reads Payments over HTTP)                  PASS  200, shows "Balance"

/provider/dashboard  (reads Payments over HTTP)                  PASS  200, shows "Dashboard"



== 4. First booking on a fresh boot, intent created in Payments ==

POST /api/bookings (gateway payment)                             PASS  201, order 8001

first order id is 8001 (config.firstOrderId)                     PASS  8001

order carries gateway\_ref from Payments                          PASS  SIM-PI-2d6a7369-dc02-41c1-8bab-161853305b44

pay\_db.payment\_intents rows for order 8001                       PASS  1

SQLite schema has none of the moved tables                       PASS  0 (orders: present)



== 5. Payments stopped ==

GET /api/services x20 while Payments is down                     PASS  20/20 x 200

GET /api/provider/wallet while Payments is down                  PASS  504 after 2 s (gateway time limit)

gateway booking while Payments is down -> 503 (compensated)      PASS  503 after 10 s

same slot books again once Payments is back (slot released)      PASS  201, order 8003



== 6. Notifications stopped ==

GET /api/services while Notifications is down                    PASS  200

GET /api/notifications while Notifications is down               PASS  504 (gateway time limit)

gateway booking while Notifications is down                      PASS  201, order 8004



ALL PASS

```



\## Earlier runs, and what they taught us



The same day, three runs led to the one above. We keep them because one failure was real.



| Run | Commit | Result | Cause | Fix |

|---|---|---|---|---|

| 1, 18:55 | `cf8d23f` (before PR #18) | 26 PASS, 3 FAIL | (a) the script read `order.gateway\_ref`, but the booking response carries it in `payment\_intent.gateway\_ref`; (b) the script's SQLite check could not open the file and printed nothing; (c) \*\*real:\*\* with Payments stopped, `GET /api/provider/wallet` got no answer within curl's 30 s (`000`) - nginx had no proxy timeouts and waited its default 60 s | (a), (b) script fixed; (c) fixed in the system by PR #18 (`proxy\_connect\_timeout 2s`, `proxy\_read\_timeout 15s`) |

| 2, 19:00 | `00caaa3` (after PR #18) | 28 PASS, 1 FAIL | the wallet now failed fast (504 after 2 s), but the Notifications row still expected only 502; nginx answers 504 when it cannot connect to a stopped container within 2 s | the row accepts 502 or 504, like the wallet row |

| 3, 19:08 | `00caaa3` | ALL PASS | - | - |



Run 1 row (c) is the before/after evidence for the gateway time limits: the same request went from no

answer in 30 s to a 504 in 2 s.



\## Notes



\- The gateway routes by exact or prefix match (`gateway/nginx.conf`): `= /api/notifications`,

&#x20; `^\~ /api/notifications/`, `^\~ /api/payments/`, `= /api/provider/wallet`,

&#x20; `= /api/customer/transactions`. Everything else goes to the monolith, so a moved route missing

&#x20; from that file would land on the monolith and 404 - case 2 would show it.

\- The monolith reaches Payments' data only over HTTP: `lib/clients/payments.js#createIntent`

&#x20; (internal token) for the intent, `fetchUpstream()` for the wallet and dashboard pages, and its own

&#x20; copy `orders.gateway\_ref` / `orders.payment\_status`. Since Step 4 the rest travels as events over

&#x20; RabbitMQ.

\- The 503 in case 5 comes after the Step 5 retries on `POST /intents` (2 s timeout per attempt, three

&#x20; retries with backoff), hence about 10 s; the booking is then cancelled (`payment\_unavailable`) and

&#x20; its slot released, which the next row proves by booking the same slot again.

