#!/usr/bin/env bash
# Step 2 / Area A evidence: Notifications and Payments & Wallet are out of the monolith, behind the
# nginx gateway, and the system still works (STEPS.md, Step 2 "done when").
#
#   docker compose down -v && docker compose up -d --build --wait     # a FRESH boot (case 4 needs it)
#   bash deploy/step2-evidence.sh                                      # ~1 min
#
# Cases:
#   1. the done-check grep: no Payments / Notifications table name left under lib/modules
#   2. routing: each moved public URL is answered by the right upstream (status + nginx upstream=),
#      the rest stays on the monolith, /api/internal/ and /api/metrics are closed at the gateway
#   3. the old UI URLs still work through the gateway, and the pages that now read another
#      service over HTTP (fetchUpstream) show its data, not the "temporarily unavailable" notice
#   4. the first booking on a fresh boot is order 8001; a gateway booking gets its intent from
#      Payments over HTTP (gateway_ref on the order, exactly one row in pay_db.payment_intents)
#   5. Payments stopped: the catalog still answers, a gateway booking gets 503 and is compensated
#      (its slot is free again once Payments is back); Payments is started again
#   6. Notifications stopped: the catalog and a booking still work; the inbox is 502 at the gateway
#
# Needs bash, curl, node, git and docker compose. Exit 0 = every row PASS, 1 = something failed.
# It always starts payments and notifications again on exit.
set -u
cd "$(dirname "$0")/.." || exit 2

GW="${GW:-http://localhost:8080}"
KC="${KC:-http://localhost:8081}"
PASSWORD='eDemand-2026!'                          # SEED_PASSWORD (lib/db/seed.js)
PROVIDER_ID=1                                     # sparkle@example.com
SERVICE_ID=2

FAILS=0
row()  { printf '%-64s %-5s %s\n' "$@"; }
pass() { row "$1" PASS "${2:-}"; }
fail() { row "$1" FAIL "${2:-}"; FAILS=$((FAILS + 1)); }
die()  { echo "ERROR: $*" >&2; exit 2; }
check() { if [ "$2" = "$3" ]; then pass "$1" "${4:-$2}"; else fail "$1" "got $2, want $3 ${4:-}"; fi; }

jget() {
  node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{let v=JSON.parse(s);for(const k of process.argv[1].split("."))v=v?.[k];console.log(v??"")}catch{console.log("")}})' "$1"
}
token() {
  curl -s --max-time 15 -d grant_type=password -d client_id=web -d "username=$1" \
    --data-urlencode "password=$PASSWORD" "$KC/realms/edemand/protocol/openid-connect/token" | jget access_token
}
pay_sql() { docker compose exec -T pay-db psql -U postgres -d pay_db -tAc "$1" 2>/dev/null | tr -d '[:space:]'; }
code()    { curl -s -o /dev/null --max-time 30 -w '%{http_code}' "$@"; }

# upstream_of <METHOD> <path>: the upstream nginx logged for the latest such request
# (127.0.0.1-style address -> service name via the port in gateway/nginx.conf).
upstream_of() {
  local line port
  line=$(docker compose logs --no-color --tail 200 gateway 2>/dev/null | grep -F "\"$1 $2 " | tail -1)
  port=$(printf '%s' "$line" | grep -oE 'upstream=[^ ]*' | grep -oE '[0-9]+$')
  case "$port" in
    3000) echo monolith ;; 4001) echo notifications ;; 4002) echo payments ;;
    "")   echo gateway ;;  *) echo "port:$port" ;;
  esac
}
route() {   # route <label> <METHOD> <path> <want status> <want upstream> [curl args...]
  local label=$1 method=$2 path=$3 want=$4 wantup=$5; shift 5
  local got up
  got=$(code -X "$method" "$@" "$GW$path")
  sleep 0.3; up=$(upstream_of "$method" "$path")
  if [ "$got" = "$want" ] && [ "$up" = "$wantup" ]; then pass "$label" "$got from $up"
  else fail "$label" "got $got from $up, want $want from $wantup"; fi
}
page() {    # page <label> <path> <must contain> [cookie]
  local html c
  html=$(curl -s --max-time 30 ${4:+-b "edemand_token=$4"} -w '\n%{http_code}' "$GW$2")
  c=$(printf '%s' "$html" | tail -n1)
  if [ "$c" != 200 ]; then fail "$1" "HTTP $c"
  elif printf '%s' "$html" | grep -q 'temporarily unavailable'; then fail "$1" "200 but upstream notice shown"
  elif printf '%s' "$html" | grep -qF "$3"; then pass "$1" "200, shows \"$3\""
  else fail "$1" "200 but \"$3\" not found"; fi
}

DAY_OFF=$(( (RANDOM % 150) + 20 ))
book() {    # book <token> <HH:MM> -> "<status> <order id> <gateway_ref of the payment intent>"
  local out c b
  out=$(curl -s --max-time 30 -w '\n%{http_code}' -H "authorization: Bearer $1" -H 'content-type: application/json' \
    -d "{\"provider_id\":$PROVIDER_ID,\"service_date\":\"$DAY\",\"starting_time\":\"$2\",\"items\":[{\"service_id\":$SERVICE_ID,\"quantity\":1}],\"payment_method\":\"gateway\"}" \
    "$GW/api/bookings")
  c=$(printf '%s' "$out" | tail -n1); b=$(printf '%s' "$out" | sed '$d')
  echo "$c $(printf '%s' "$b" | jget order.id) $(printf '%s' "$b" | jget payment_intent.gateway_ref)"
}
future_weekday() {  # a Mon-Sat date, DAY_OFF days ahead (GNU date or BSD date)
  local i d
  for i in 0 1; do
    d=$(date -d "+$((DAY_OFF + i)) days" +%F 2>/dev/null || date -v+"$((DAY_OFF + i))"d +%F)
    [ "$(date -d "$d" +%u 2>/dev/null || date -j -f %F "$d" +%u)" != 7 ] && { echo "$d"; return; }
  done
}

cleanup() { docker compose start payments notifications >/dev/null 2>&1; }
trap cleanup EXIT

command -v node >/dev/null || die "node is needed (to read JSON)"
[ "$(code "$GW/gateway/health")" = 200 ] || die "gateway not up on $GW - run: docker compose up -d --build --wait"
CUST=$(token nong@example.com);   [ -n "$CUST" ] || die "no customer token from Keycloak at $KC"
PROV=$(token sparkle@example.com); [ -n "$PROV" ] || die "no provider token from Keycloak at $KC"
DAY=$(future_weekday)

echo "Step 2 evidence - $(date '+%Y-%m-%d %H:%M:%S') - commit $(git rev-parse --short HEAD 2>/dev/null) - booking day $DAY"
echo

echo "== 1. Done-check: no moved table is named under lib/modules =="
hits=$(git grep -nE "payment_intents|transactions|provider_wallets|webhook_events|notifications" -- lib/modules | wc -l | tr -d ' ')
check "git grep (payment_intents|transactions|...|notifications) lib/modules" "$hits" 0 "$hits matches"
dirs=$(ls -d lib/modules/payments lib/modules/notifications 2>/dev/null | wc -l | tr -d ' ')
check "no lib/modules/payments or lib/modules/notifications" "$dirs" 0 "$dirs dirs"
echo

echo "== 2. Gateway routing (no token unless stated) =="
route "GET  /api/notifications          -> Notifications" GET  /api/notifications          401 notifications
route "POST /api/notifications/1/read   -> Notifications" POST /api/notifications/1/read   401 notifications
route "GET  /api/notifications (customer token)"          GET  /api/notifications          200 notifications -H "authorization: Bearer $CUST"
route "POST /api/payments/simulate      -> Payments"      POST /api/payments/simulate      401 payments
route "GET  /api/provider/wallet        -> Payments"      GET  /api/provider/wallet        401 payments
route "GET  /api/provider/wallet (provider token)"        GET  /api/provider/wallet        200 payments -H "authorization: Bearer $PROV"
route "GET  /api/customer/transactions  -> Payments"      GET  /api/customer/transactions  401 payments
route "GET  /api/services               -> monolith"      GET  /api/services               200 monolith
route "GET  /api/bookings (customer)    -> monolith"      GET  /api/bookings               200 monolith -H "authorization: Bearer $CUST"
route "POST /api/internal/events        closed at gateway" POST /api/internal/events       404 gateway
route "GET  /api/metrics                closed at gateway" GET  /api/metrics               404 gateway
# The monolith itself no longer has the moved routes (direct :3000, debugging port).
check "monolith :3000 has no /api/provider/wallet any more" \
  "$(code -H "authorization: Bearer $PROV" http://localhost:3000/api/provider/wallet)" 404
echo

echo "== 3. Old UI URLs through the gateway =="
page "/                    (home, monolith in-process)"  /                    "eDemand"
page "/services/$SERVICE_ID          (catalog page)"     "/services/$SERVICE_ID" "Book this service"
page "/bookings            (customer)"                   /bookings            "My bookings" "$CUST"
page "/notifications       (reads Notifications over HTTP)" /notifications    "Notifications" "$CUST"
page "/provider/wallet     (reads Payments over HTTP)"   /provider/wallet     "Balance"   "$PROV"
page "/provider/dashboard  (reads Payments over HTTP)"   /provider/dashboard  "Dashboard" "$PROV"
echo

echo "== 4. First booking on a fresh boot, intent created in Payments =="
read -r c oid ref <<<"$(book "$CUST" 09:00)"
check "POST /api/bookings (gateway payment)" "$c" 201 "201, order $oid"
if [ "$oid" = 8001 ]; then pass "first order id is 8001 (config.firstOrderId)" "$oid"
else fail "first order id is 8001 (config.firstOrderId)" "got $oid - was the stack freshly booted? (docker compose down -v && up)"; fi
if [ -n "$ref" ]; then pass "order carries gateway_ref from Payments" "$ref"; else fail "order carries gateway_ref from Payments" "empty"; fi
check "pay_db.payment_intents rows for order $oid" "$(pay_sql "SELECT count(*) FROM payment_intents WHERE order_id = ${oid:-0}")" 1
# The monolith's SQLite file (and its WAL) holds every CREATE TABLE statement as text: the moved tables must
# not be there, while "orders" must be (so we know we read the right file).
sqlite_has() {
  docker compose exec -T edemand sh -c 'cat data/edemand.db data/edemand.db-wal 2>/dev/null' \
    | grep -acE "CREATE TABLE (IF NOT EXISTS )?\"?($1)\"?[ (]"
}
if [ "$(sqlite_has orders)" -gt 0 ] 2>/dev/null; then
  check "SQLite schema has none of the moved tables" \
    "$(sqlite_has 'payment_intents|transactions|provider_wallets|webhook_events|notifications')" 0 "0 (orders: present)"
else
  fail "SQLite schema has none of the moved tables" "could not read data/edemand.db in the edemand container"
fi
echo

echo "== 5. Payments stopped =="
docker compose stop payments >/dev/null 2>&1
ok=0; for i in $(seq 1 20); do [ "$(code "$GW/api/services")" = 200 ] && ok=$((ok + 1)); done
check "GET /api/services x20 while Payments is down" "$ok" 20 "$ok/20 x 200"
t0=$SECONDS; c=$(code -H "authorization: Bearer $PROV" "$GW/api/provider/wallet")
case "$c" in 502|504) pass "GET /api/provider/wallet while Payments is down" "$c after $((SECONDS - t0)) s (gateway time limit)" ;;
  *) fail "GET /api/provider/wallet while Payments is down" "got $c after $((SECONDS - t0)) s, want 502/504 - is gateway/nginx.conf from main (PR #18)?" ;; esac
t0=$SECONDS
read -r c oid2 _ <<<"$(book "$CUST" 11:00)"
check "gateway booking while Payments is down -> 503 (compensated)" "$c" 503 "503 after $((SECONDS - t0)) s"
docker compose start payments >/dev/null 2>&1
for i in $(seq 1 30); do [ "$(docker compose exec -T payments node -e 'fetch("http://localhost:4002/health").then(r=>process.exit(r.ok?0:1),()=>process.exit(1))' >/dev/null 2>&1; echo $?)" = 0 ] && break; sleep 2; done
read -r c oid3 _ <<<"$(book "$CUST" 11:00)"
check "same slot books again once Payments is back (slot released)" "$c" 201 "201, order $oid3"
echo

echo "== 6. Notifications stopped =="
docker compose stop notifications >/dev/null 2>&1
check "GET /api/services while Notifications is down" "$(code "$GW/api/services")" 200
c=$(code -H "authorization: Bearer $CUST" "$GW/api/notifications"); case "$c" in 502|504) pass "GET /api/notifications while Notifications is down" "$c (gateway time limit)" ;; *) fail "GET /api/notifications while Notifications is down" "got $c, want 502/504" ;; esac
read -r c oid4 _ <<<"$(book "$CUST" 13:00)"
check "gateway booking while Notifications is down" "$c" 201 "201, order $oid4"
docker compose start notifications >/dev/null 2>&1
echo

if [ "$FAILS" -eq 0 ]; then echo "ALL PASS"; exit 0; else echo "$FAILS FAILED"; exit 1; fi
