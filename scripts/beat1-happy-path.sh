#!/usr/bin/env bash
# Beat 1 · happy path: one gateway booking, paid and completed, followed across every boundary.
#
#   docker compose up -d --build --wait
#   bash scripts/beat1-happy-path.sh            # ~15 s
#
# Each line names the boundary the request crosses (B1-B8, the boundary map in docs/dossier.md):
#   B1 client → gateway   B2 gateway → payments   B3 gateway → notifications   B4 gateway → monolith
#   B5 token checked in every app   B6 monolith → payments (sync POST /intents)
#   B7 events through RabbitMQ      B8 one database per service
# On a fresh boot the first booking is order 8001. The script books its own slot on a random future
# day, so it can be re-run. Exit 0 = PASS.
set -u
source "$(dirname "$0")/lib.sh"
pick_day

title "Beat 1 · happy path: one booking across every boundary   (gateway $GW, day $DAY)"

# ---------------------------------------------------------------- 1. log in (monolith → Keycloak)
call - POST /api/auth/customer/login "{\"email\":\"$CUSTOMER\",\"password\":\"$PASSWORD\"}"
CUST="$(printf '%s' "$BODY" | jget token)"
check "B1 B4  customer logs in (monolith asks Keycloak)" "$CODE" 200 "$CUSTOMER"
call - POST /api/auth/provider/login "{\"email\":\"$PROVIDER\",\"password\":\"$PASSWORD\"}"
PROV="$(printf '%s' "$BODY" | jget token)"
check "B1 B4  provider logs in" "$CODE" 200 "$PROVIDER"
[ -n "$CUST" ] && [ -n "$PROV" ] || die "no tokens: is the stack up? (docker compose up -d --build --wait)"

# ---------------------------------------------------------------- 2. browse (monolith)
call "$CUST" GET "/api/services/$SERVICE_ID"
check "B4     catalog: service $SERVICE_ID" "$CODE" 200 "$(printf '%s' "$BODY" | jget title)"

# ---------------------------------------------------------------- 3. book (monolith → payments, sync)
book "$CUST" 10:00 gateway
REF="$(printf '%s' "$BODY" | jget payment_intent.gateway_ref)"
if [ "$CODE" = 201 ] && [ -n "$REF" ]; then
  pass "B5 B6  book with gateway payment: order + intent" "201, order $ORDER, gateway_ref ${REF:0:18}…"
else fail "B5 B6  book with gateway payment: order + intent" "HTTP $CODE, order ${ORDER:-?}, gateway_ref ${REF:-none}"; fi
BOOK_TRACE="$TRACE"
check "B8     the intent lives in pay_db, exactly once" "$(intents "${ORDER:-0}")" 1 "1 row in payment_intents"

# ---------------------------------------------------------------- 4. pay (gateway → payments)
call "$CUST" POST /api/payments/simulate "{\"order_id\":$ORDER}"
check "B2 B5  customer pays (Payments checks they own the intent)" "$CODE" 200 "payment.succeeded → outbox"

# ---------------------------------------------------------------- 5. payment.succeeded → Booking (event)
paid() { call "$CUST" GET "/api/bookings/$ORDER"; [ "$(printf '%s' "$BODY" | jget payment_status)" = paid ]; }
if wait_for 20 paid; then pass "B7     payment.succeeded → monolith marks the order paid" "order $ORDER payment_status=paid"
else fail "B7     payment.succeeded → monolith marks the order paid" "payment_status=$(printf '%s' "$BODY" | jget payment_status)"; fi
OTP="$(printf '%s' "$BODY" | jget otp)"

# ---------------------------------------------------------------- 6. the provider does the job
call "$PROV" POST "/api/bookings/$ORDER/confirm"; c1="$CODE"
call "$PROV" POST "/api/bookings/$ORDER/start";   c2="$CODE"
call "$PROV" POST "/api/bookings/$ORDER/complete" "{\"otp\":$OTP}"; c3="$CODE"
DONE_TRACE="$TRACE"
check "B4     provider confirms, starts, completes with the OTP" "$c1 $c2 $c3" "200 200 200" "confirm $c1, start $c2, complete $c3"

# ---------------------------------------------------------------- 7. booking.completed → wallet (event)
credits() {
  call "$PROV" GET /api/provider/wallet
  CREDITS="$(printf '%s' "$BODY" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const w=JSON.parse(s);console.log(w.transactions.filter(t=>t.order_id==process.argv[1]&&t.kind==="payout_credit").length)}catch{console.log(0)}})' "$ORDER")"
  BALANCE="$(printf '%s' "$BODY" | jget balance_cents)"
  [ "$CREDITS" -ge 1 ]
}
if wait_for 20 credits && [ "$CREDITS" = 1 ]; then
  pass "B2 B7  booking.completed → RabbitMQ → wallet credited once" "1 payout_credit for $ORDER, balance $BALANCE"
else fail "B2 B7  booking.completed → RabbitMQ → wallet credited once" "payout_credit rows for $ORDER: ${CREDITS:-0}"; fi

# ---------------------------------------------------------------- 8. notifications (event + read)
notes() {
  call "$CUST" GET /api/notifications
  NOTES="$(printf '%s' "$BODY" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).filter(n=>n.order_id==process.argv[1]).length)}catch{console.log(0)}})' "$ORDER")"
  [ "$NOTES" -ge 1 ]
}
if wait_for 20 notes; then pass "B3 B7  customer's notifications for the order" "$NOTES message(s) about order $ORDER"
else fail "B3 B7  customer's notifications for the order" "none for $ORDER (HTTP $CODE)"; fi

echo
say "booking trace:   $JAEGER/trace/${BOOK_TRACE:-?}"
say "complete trace:  $JAEGER/trace/${DONE_TRACE:-?}"
say "(or: bash scripts/beat4-find-the-trace.sh ${DONE_TRACE:-<trace id>})"
finish
