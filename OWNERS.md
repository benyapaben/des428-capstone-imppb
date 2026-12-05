# OWNERS

Team 5 (imppb), Bangkok Homeservice. Each area of the brief has one owner, who built it, can explain
every line of it, and answers for it in the defence. Links go to the pull requests (PRs) and commits on
GitHub where the work was done.

Repository: https://github.com/benyapaben/des428-capstone-imppb

| Area | Owner (student ID) | GitHub | Main work |
|---|---|---|---|
| A. Extract and route | Chatyapa Maneesuwan (ไหม), 6622781399 | `6622781399` | Notifications + Payments & Wallet services, nginx gateway, Booking → Payments call with compensation |
| B. Secure | Phattharathida Yimphoung (Impact), 6622772356 | `ptrtdimpxct` | Keycloak realm, per-service token checks, ownership checks, BOLA fix |
| C. Keep data correct | Proud Pitugkittikul (Proud), 6622770665 | `ProudP` | Outbox relays to RabbitMQ, idempotent consumers, DLQ, payment saga |
| D. Survive failure | Pornphawit Sakunasing (Cooper), 6622770590 | `6622770590-bot` | Fault switches, retries with backoff + jitter, idempotency key, race test |
| E. Observe and ship | Benyapa Tawunwoot (Ben), 6622770509 | `benyapaben` | OpenTelemetry traces, log correlation, Prometheus + Grafana, Pact contracts in CI |


## A. Extract and route — ไหม

| Link | What |
|---|---|
| [#1](https://github.com/benyapaben/des428-capstone-imppb/pull/1) | Extract Notifications and Payments services behind the nginx gateway |
| [#2](https://github.com/benyapaben/des428-capstone-imppb/pull/2) | Notifications page: forward the cookie as `Bearer`, `cache: 'no-store'` |
| [#18](https://github.com/benyapaben/des428-capstone-imppb/pull/18) | Proxy timeouts on the nginx gateway |
| [#19](https://github.com/benyapaben/des428-capstone-imppb/pull/19) | Step 2 extraction evidence (`docs/step2-extraction-evidence.md`, `deploy/step2-evidence.sh`) |
| [#20](https://github.com/benyapaben/des428-capstone-imppb/pull/20) | Postgres statement timeout on both service pools |

## B. Secure — Impact

| Link | What |
|---|---|
| [#4](https://github.com/benyapaben/des428-capstone-imppb/pull/4) | Seam choice: Notifications and Payments first |
| [#5](https://github.com/benyapaben/des428-capstone-imppb/pull/5) | BOLA fix on `GET /api/jobs/:id` |
| [#6](https://github.com/benyapaben/des428-capstone-imppb/pull/6) | Keycloak realm and container (B1) |
| [#7](https://github.com/benyapaben/des428-capstone-imppb/pull/7) | Services verify Keycloak tokens via JWKS (B2) |
| [#8](https://github.com/benyapaben/des428-capstone-imppb/pull/8) | Monolith on Keycloak, HS256 removed (B3) |
| [#9](https://github.com/benyapaben/des428-capstone-imppb/pull/9) | Ownership checks in the services, with tests (B4) |
| [#10](https://github.com/benyapaben/des428-capstone-imppb/pull/10) | Step 3 evidence against real Keycloak (`docs/step3-security-evidence.md`) |

## C. Keep data correct — Proud

| Link | What |
|---|---|
| [`4518aa5`](https://github.com/benyapaben/des428-capstone-imppb/commit/4518aa54d147f3668f124605b0973fc576f73acd) | RabbitMQ outbox relays, idempotent consumers, DLQ and the payment saga |
| [#14](https://github.com/benyapaben/des428-capstone-imppb/pull/14) | Step 4 evidence report (`docs/step4-evidence.md`) |

## D. Survive failure — Cooper

| Link | What |
|---|---|
| [#11](https://github.com/benyapaben/des428-capstone-imppb/pull/11) | Fault switches (`faults.js`), resilience tests for Booking and `POST /intents`, concurrent `booking.completed` test |
| [#15](https://github.com/benyapaben/des428-capstone-imppb/pull/15) | Step 5: timeout + retries on `POST /intents`, `/internal/faults`, race demo (broken-then-fixed commits in the PR) |

## E. Observe and ship — Ben

| Link | What |
|---|---|
| [`b767623`](https://github.com/benyapaben/des428-capstone-imppb/commit/b7676235cdd6389acbd0161fae97301b2f629c95) | Baseline: the inherited monolith, unmodified |
| [#16](https://github.com/benyapaben/des428-capstone-imppb/pull/16) | E1–E6: Jaeger / Prometheus / Grafana, traces in all three processes and across RabbitMQ, log correlation, RED metrics |
| [#17](https://github.com/benyapaben/des428-capstone-imppb/pull/17), [`69139aa`](https://github.com/benyapaben/des428-capstone-imppb/commit/69139aa9796a3225968f3e1b49022e7ddd722924) | E7: Pact contracts and the `contracts.yml` workflow (#17 merged into `feature/area-e`; the same commit reached `main` as `69139aa`) |
| [`7a87d84`](https://github.com/benyapaben/des428-capstone-imppb/commit/7a87d84c06d1e066ce9b5bd6b3406b36013d7842) | Step 6 evidence (`deploy/step6-evidence.sh`, `docs/step6-observability-evidence.md`), README Steps 3 and 6 |

## Shared work

| Link | What | By |
|---|---|---|
| [#3](https://github.com/benyapaben/des428-capstone-imppb/pull/3) | Team docs: `CLAUDE.md`, Git workflow, step plan | Impact |
| [#12](https://github.com/benyapaben/des428-capstone-imppb/pull/12), [#13](https://github.com/benyapaben/des428-capstone-imppb/pull/13) | Step 4 fixes: test regressions, consumers / publisher / DB pools hardened against outages | Impact |
| [`a290aaa`](https://github.com/benyapaben/des428-capstone-imppb/commit/a290aaa11e990c2db26d3bad341a858e1ebc65fe) | Step 4 evidence report draft (in #14) | ไหม |
