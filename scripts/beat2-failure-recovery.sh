#!/usr/bin/env bash
# Beat 2 · failure recovery: the one synchronous call (monolith → Payments POST /intents) survives the
# three fault switches, and every write happens exactly once.
#
#   docker compose up -d --build --wait
#   bash scripts/beat2-failure-recovery.sh       # ~30 s
#
#   fault 1 drop   Payments saves the intent, then cuts the connection → the monolith retries with the
#                  same Idempotency-Key (= order id) and gets the saved intent back: 201, 1 intent
#   fault 2 delay  Payments saves, then answers after the 2 s timeout → same: 201, 1 intent
#   fault 3 down   Payments answers 503 before writing → after 3 retries the monolith compensates:
#                  503 to the caller, order cancelled, 0 intents; the slot can be booked again
#
# The fault switch (/internal/faults, internal token) is not routed by the gateway, so it is set from
# inside the payments container. It is always cleared on exit. Exit 0 = PASS.
set -u
source "$(dirname "$0")/lib.sh"
pick_day

faults() {   # faults <GET|POST|DELETE> [json]
  docker compose exec -T payments node -e '
    const [method, body] = process.argv.slice(1);
    fetch("http://localhost:4002/internal/faults", { method, body: body || undefined,
      headers: { "x-internal-token": process.env.INTERNAL_TOKEN, "content-type": "application/json" } })
      .then((r) => r.text()).then((t) => console.log(t));' "$@"
}
trap 'faults DELETE >/dev/null 2>&1' EXIT
since() { date -u -d '-60 seconds' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-60S +%Y-%m-%dT%H:%M:%SZ; }
edemand_log() { docker compose logs edemand --no-color --since "$1" 2>/dev/null; }
retries_for() { edemand_log "$1" | grep "\"orderId\":$2[,}]" | grep -c "POST /intents failed, retrying"; }

CUST="$(kc_token "$CUSTOMER")"; [ -n "$CUST" ] || die "no Keycloak token: is the stack up?"
[ -n "$(faults GET | jget drop_replies)" ] || die "cannot reach /internal/faults inside the payments container"
faults DELETE >/dev/null

title "Beat 2 · failure recovery: POST /intents survives three faults   (gateway $GW, day $DAY)"

# ---------------------------------------------------------------- 0. the switch is not public
c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$GW/internal/faults")"
check "the fault switch is not reachable through the gateway" "$c" 404

# ---------------------------------------------------------------- 1. drop: reply cut after the write
say "fault 1: Payments will save the next intent, then cut the connection"
faults POST '{"drop_replies":1}' >/dev/null
t0="$(since)"; book "$CUST" 09:00 gateway
n="$(intents "${ORDER:-0}")"; r="$(retries_for "$t0" "${ORDER:-0}")"
if [ "$CODE" = 201 ] && [ "$n" = 1 ] && [ "$r" -ge 1 ]; then
  pass "fault 1 drop: retried with the same key, saved once" "201, order $ORDER, $n intent, $r retry"
else fail "fault 1 drop: retried with the same key, saved once" "HTTP $CODE, order ${ORDER:-?}, intents $n, retries $r"; fi

# ---------------------------------------------------------------- 2. delay: reply after the timeout
say "fault 2: Payments will save the next intent, then answer after 3 s (the timeout is 2 s)"
faults POST '{"delay_replies":1,"delay_ms":3000}' >/dev/null
t0="$(since)"; book "$CUST" 11:00 gateway
n="$(intents "${ORDER:-0}")"; r="$(retries_for "$t0" "${ORDER:-0}")"
if [ "$CODE" = 201 ] && [ "$n" = 1 ] && [ "$r" -ge 1 ]; then
  pass "fault 2 delay: timed out, retried, saved once" "201, order $ORDER, $n intent, $r retry"
else fail "fault 2 delay: timed out, retried, saved once" "HTTP $CODE, order ${ORDER:-?}, intents $n, retries $r"; fi
last_order="${ORDER:-0}"
sleep 3                                     # let the late reply of attempt 1 finish

# ---------------------------------------------------------------- 3. down: longer than all the retries
say "fault 3: Payments will answer 503 to every POST /intents for 30 s"
faults POST '{"down_ms":30000}' >/dev/null
t0="$(since)"; start=$SECONDS; book "$CUST" 13:00 gateway; took=$((SECONDS - start))
down_order="$(edemand_log "$t0" | grep "compensating by cancelling the order" | grep -o '"orderId":[0-9]*' | tail -1 | cut -d: -f2)"
[ "${down_order:-0}" -gt "$last_order" ] || down_order=""
if [ "$CODE" = 503 ] && [ -n "$down_order" ]; then
  call "$CUST" GET "/api/bookings/$down_order"; st="$(printf '%s' "$BODY" | jget status)"
  n="$(intents "$down_order")"; r="$(retries_for "$t0" "$down_order")"
  if [ "$st" = cancelled ] && [ "$n" = 0 ]; then
    pass "fault 3 down: 503 after the retries, order compensated" "503 after ${took}s, order $down_order $st, 0 intents, $r retries"
  else fail "fault 3 down: 503 after the retries, order compensated" "order $down_order status $st, intents $n"; fi
else fail "fault 3 down: 503 after the retries, order compensated" "HTTP $CODE after ${took}s, compensated order ${down_order:-none}"; fi
faults DELETE >/dev/null
say "Payments is back"
call "$CUST" POST /api/bookings \
  "{\"provider_id\":$PROVIDER_ID,\"service_date\":\"$DAY\",\"starting_time\":\"13:00\",\"items\":[{\"service_id\":$SERVICE_ID,\"quantity\":1}],\"payment_method\":\"gateway\"}"
check "fault 3 down: the released slot is booked again" "$CODE" 201 \
  "201, order $(printf '%s' "$BODY" | jget order.id), the same 13:00 slot on $DAY"   # same slot: no retry on 409

finish
