# CLAUDE.md — auth & Keycloak (Step 3)

Keycloak alone signs tokens (RS256); there is no shared JWT secret any more. All three processes
verify the same way with `jose`: signature against the realm's JWKS, then `iss` (pinned, below),
`aud` (each checks its own: monolith `edemand-api`, services `payments-api` / `notifications-api`)
and `exp`. Bad token → **401**; Keycloak/JWKS unreachable → **503**. The token's `app_id` claim is
normalised to **`auth.sub`** (Keycloak's own user id → `auth.kcSub`), so every owner check is still
`(role, sub)` — ids are **not unique across roles** (customer#1, provider#1, admin#1 all exist).

**Monolith** (`lib/http/auth.js`): **`await getAuth(req, roles)`** — async since Step 3; forgetting
the `await` gives you a Promise, not an identity. JWKS is fetched with `fetch` by
`lib/http/jwks.js` (cached; re-fetched on an unknown `kid`, at most every 10 s — Keycloak makes new
keys each time it re-imports the realm) instead of jose's `createRemoteJWKSet`, which uses
`node:http` and couldn't be faked in the socket-free suite. **Login** (`identity/service.js`) is a
Direct Access Grant through `lib/clients/keycloak.js#passwordGrant`; the endpoint's role must match
the token's (a provider at `/api/auth/customer/login` → 401). **Registration** inserts the monolith
row first (its id = `app_id`), then `createUser()` via the `edemand-backend` service account; if
Keycloak says 409 or is down, the row is **deleted again (compensation)** → 409 / 503. Keycloak's
username is the email, so **one email = one account across all roles**. `password_hash` is still
written (legacy NOT NULL column) but never read.

**Services** (`services/*/src/http.js#requireAuth`): same rules, `jose` `createRemoteJWKSet`.

**Keycloak setup.** Compose service `keycloak` (`quay.io/keycloak/keycloak:26.0`,
`start-dev --import-realm`) imports `deploy/keycloak/edemand-realm.json` — realm `edemand`, the 7 seed
users (same `SEED_PASSWORD`), login client `web` (Direct Access Grant), audiences `edemand-api` /
`payments-api` / `notifications-api`, the confidential `edemand-backend` service account
(`manage-users`, used only by registration), and two evidence-only clients: `aud-test` (no API
audience) and `expiry-test` (same as `web`, but 60 s tokens — to show an expired real token).
**The import only happens in a fresh container:** `docker compose restart keycloak` logs
"Realm 'edemand' already exists. Import skipped", so after editing the realm JSON use
`docker compose up -d --force-recreate --wait keycloak` (or `down` / `up`). Tell teammates in the
PR — after pulling a realm change they must recreate too. Access tokens carry `app_id` (number — the
monolith DB id of *that role's* table, so compare `(role, app_id)`) and `role`, and live 12 h like the
cookie. The issuer is pinned with `KC_HOSTNAME`, so it is
**`http://localhost:8081/realms/edemand` everywhere**, even for tokens fetched inside the network;
containers fetch JWKS from `http://keycloak:8080/realms/edemand/protocol/openid-connect/certs`.
Admin console: http://localhost:8081/admin (`admin` / `KEYCLOAK_ADMIN_PASSWORD` from `.env`). `edemand`, `payments` and
`notifications` `depends_on` it (healthy) and get `KEYCLOAK_ISSUER` / `JWKS_URL` from
`x-keycloak-env`; `edemand` also gets `KEYCLOAK_URL` (token + admin API) and the service-account
secret. Users registered at runtime live only as long as the Keycloak container (they survive a
`restart`, not a recreate) — while the monolith's rows for them vanish on *every* monolith boot, so
after an `edemand` restart such a Keycloak user is left with an `app_id` that no longer exists — or
that the next registration reuses for someone else.
Nothing is durable; recreate both together (`docker compose down` / `up`).
