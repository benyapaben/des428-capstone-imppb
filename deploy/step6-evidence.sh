#!/usr/bin/env bash
# Step 6 / Area E evidence: one request is one trace across both seams (HTTP and RabbitMQ), its id is in
# the logs of every service, and Prometheus / Grafana hold RED metrics for all three processes.
#
#   docker compose up -d --build --wait
#   bash deploy/step6-evidence.sh            # ~30-60 s
#
# Cases:
#   0. Prometheus scrapes all three apps (targets up); the gateway does not expose /api/metrics
#   1. HTTP seam: a gateway booking answers with X-Trace-Id, and that trace in Jaeger holds spans from
#      edemand (incl. the POST /intents client span) and payments
#   2. RabbitMQ seam: completing a job is one trace from edemand through `publish booking.completed`
#      to `process booking.completed` in payments (wallet credit) and notifications
#   3. logs: the trace id of case 2 appears in the log lines of all three processes
#   4. metrics: request counters for all three services, routes recorded as patterns (no raw ids),
#      and the consumer histogram for booking.completed in payments.events
#   5. Grafana has the RED dashboard (uid edemand-red) provisioned
#
# Each run books its own slots on a random future day, so it can be re-run. The pact contracts are not
# here: they run in CI (.github/workflows/contracts.yml, locally with act) — see the README's Step 6.
# Needs bash, curl, node and docker compose. Exit 0 = every row PASS, 1 = something failed.
set -u
cd "$(dirname "$0")/.." || exit 2

GW="${GW:-http://localhost:8080}"
KC="${KC:-http://localhost:8081}"
JAEGER="${JAEGER:-http://localhost:16686}"
PROM="${PROM:-http://localhost:9090}"
GRAFANA="${GRAFANA:-http://localhost:3001}"
PASSWORD='eDemand-2026!'                          # SEED_PASSWORD (lib/db/seed.js)
PROVIDER_ID=1                                     # sparkle@example.com
SERVICE_ID=2                                      # 90 minutes

FAILS=0
row()  { printf '%-60s %-5s %s\n' "$@"; }
pass() { row "$1" PASS "${2:-}"; }
fail() { row "$1" FAIL "${2:-}"; FAILS=$((FAILS + 1)); }
die()  { echo "ERROR: $*" >&2; exit 2; }

jget() {
  node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{let v=JSON.parse(s);for(const k of process.argv[1].split("."))v=v?.[k];console.log(v??"")}catch{console.log("")}})' "$1"
}
token() {
  curl -s --max-time 10 -d grant_type=password -d client_id=web -d "username=$1" \
    --data-urlencode "password=$PASSWORD" "$KC/realms/edemand/protocol/openid-connect/token" | jget access_token
}
future_date() {
  local d dow
  d="$(date -d "+$1 days" +%F 2>/dev/null || date -v+"$1"d +%F)"
  dow="$(date -d "$d" +%u 2>/dev/null || date -j -f %F "$d" +%u)"
  if [ "$dow" = 7 ]; then d="$(date -d "$d +1 day" +%F 2>/dev/null || date -j -v+1d -f %F "$d" +%F)"; fi
  echo "$d"
}

# call <token> <METHOD> <path> [json]: sets CODE, BODY, TRACE (the X-Trace-Id response header)
call() {
  local hdr out
  hdr="$(mktemp)"
  out="$(curl -s --max-time 60 -D "$hdr" -w '\n%{http_code}' -X "$2" -H "Authorization: Bearer $1" \
    -H 'content-type: application/json' ${4:+-d "$4"} "$GW$3")"
  CODE="$(printf '%s' "$out" | tail -n1)"
  BODY="$(printf '%s' "$out" | sed '$d')"
  TRACE="$(grep -i '^x-trace-id:' "$hdr" | tr -d '\r' | awk '{print $2}')"
  rm -f "$hdr"
}
book() {   # book <HH:MM> <gateway|cod>
  call "$CUST" POST /api/bookings \
    "{\"provider_id\":$PROVIDER_ID,\"service_date\":\"$DAY\",\"starting_time\":\"$1\",\"items\":[{\"service_id\":$SERVICE_ID,\"quantity\":1}],\"payment_method\":\"$2\"}"
  ORDER="$(printf '%s' "$BODY" | jget order.id)"
}

# trace_summary <trace id>: one line per span, "service operation", from Jaeger's query API
trace_summary() {
  curl -s --max-time 10 "$JAEGER/api/traces/$1" | node -e '
    let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{
      const t=JSON.parse(s).data?.[0]; if(!t) return;
      for (const sp of t.spans) console.log(t.processes[sp.processID].serviceName+" "+sp.operationName);
    }catch{}})'
}
# wait_trace <trace id> <seconds> <grep pattern>...: polls until every pattern matches a span line
wait_trace() {
  local id="$1" end=$((SECONDS + $2)) p ok; shift 2
  while [ "$SECONDS" -lt "$end" ]; do
    SPANS="$(trace_summary "$id")"; ok=1
    for p in "$@"; do printf '%s\n' "$SPANS" | grep -q -- "$p" || ok=0; done
    [ "$ok" = 1 ] && return 0
    sleep 2
  done
  return 1
}
prom() {   # prom <PromQL>: prints the first sample value (empty when the result is empty)
  curl -s --max-time 10 --get --data-urlencode "query=$1" "$PROM/api/v1/query" | node -e '
    let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const r=JSON.parse(s).data.result;
      console.log(r.length ? r.map(x=>((x.metric.service||x.metric.job) ? (x.metric.service||x.metric.job)+"=" : "")+x.value[1]).join(" ") : "")}catch{console.log("")}})'
}

docker compose version >/dev/null 2>&1 || die "docker compose not available"
CUST="$(token nong@example.com)";  [ -n "$CUST" ] || die "no Keycloak token (is the stack up at $KC?)"
PROV="$(token sparkle@example.com)"; [ -n "$PROV" ] || die "no provider token"
curl -s --max-time 5 -o /dev/null "$JAEGER/api/services" || die "Jaeger not reachable at $JAEGER"

DAY="$(future_date $((10 + RANDOM % 300)))"
echo "gateway $GW   jaeger $JAEGER   prometheus $PROM   day $DAY"
echo
row CASE RESULT DETAIL
row ---- ------ ------

# ------------------------------------------------------------------ 0. scrape targets
up="$(prom 'up{job=~"edemand|payments|notifications"} == 1')"
n="$(printf '%s' "$up" | wc -w | tr -d ' ')"
if [ "$n" = 3 ]; then pass "prometheus: all three apps scraped (up)" "$up"
else fail "prometheus: all three apps scraped (up)" "${up:-none}"; fi
c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$GW/api/metrics")"
if [ "$c" = 404 ]; then pass "gateway does not expose /api/metrics" "404"
else fail "gateway does not expose /api/metrics" "HTTP $c"; fi

# ------------------------------------------------------------------ 1. HTTP seam: booking -> payments
book 09:00 gateway
[ "$CODE" = 409 ] && { DAY="$(future_date $((10 + RANDOM % 300)))"; book 09:00 gateway; }
BOOK_TRACE="$TRACE"
if [ "$CODE" = 201 ] && [ -n "$BOOK_TRACE" ] \
   && wait_trace "$BOOK_TRACE" 30 "^edemand POST /intents" "^payments "; then
  pass "booking = one trace: edemand -> POST /intents -> payments" \
    "order $ORDER, trace $BOOK_TRACE, $(printf '%s\n' "$SPANS" | grep -c .) spans"
else
  fail "booking = one trace: edemand -> POST /intents -> payments" \
    "HTTP $CODE, trace ${BOOK_TRACE:-none}, services: $(printf '%s\n' "${SPANS:-}" | awk '{print $1}' | sort -u | tr '\n' ' ')"
fi

# ------------------------------------------------------------------ 2. RabbitMQ seam: complete -> credit + notify
book 13:00 cod
JOB="$ORDER"
call "$CUST" GET "/api/bookings/$JOB";            OTP="$(printf '%s' "$BODY" | jget otp)"
call "$PROV" POST "/api/bookings/$JOB/confirm";   c1="$CODE"
call "$PROV" POST "/api/bookings/$JOB/start";     c2="$CODE"
call "$PROV" POST "/api/bookings/$JOB/complete" "{\"otp\":$OTP}"; c3="$CODE"
DONE_TRACE="$TRACE"
if [ "$c3" = 200 ] && [ -n "$DONE_TRACE" ] \
   && wait_trace "$DONE_TRACE" 60 "publish booking.completed" \
        "^payments process booking.completed" "^notifications process booking.completed"; then
  pass "complete job = one trace across RabbitMQ" \
    "order $JOB, trace $DONE_TRACE, $(printf '%s\n' "$SPANS" | awk '{print $1}' | sort -u | tr '\n' ' ')"
else
  fail "complete job = one trace across RabbitMQ" \
    "confirm $c1 start $c2 complete $c3, trace ${DONE_TRACE:-none}, spans: $(printf '%s\n' "${SPANS:-}" | grep -E 'publish|process' | tr '\n' ';')"
fi

# ------------------------------------------------------------------ 3. logs carry the same trace id
miss=""; seen=""
for s in edemand payments notifications; do
  k="$(docker compose logs "$s" --no-color --since 5m 2>/dev/null | grep -c "\"trace_id\":\"${DONE_TRACE:-none}\"")"
  if [ "$k" -gt 0 ]; then seen="$seen$s=$k "; else miss="$miss$s "; fi
done
if [ -z "$miss" ]; then pass "logs: that trace_id is in all three services' logs" "$seen"
else fail "logs: that trace_id is in all three services' logs" "missing in: $miss(found $seen)"; fi

# ------------------------------------------------------------------ 4. RED metrics
sleep 6   # one scrape interval, so the requests above are counted
svc="$(prom 'sum by (service) (http_server_request_duration_seconds_count)')"
n="$(printf '%s' "$svc" | wc -w | tr -d ' ')"
if [ "$n" = 3 ]; then pass "metrics: request counters for all three services" "$svc"
else fail "metrics: request counters for all three services" "${svc:-none}"; fi
raw="$(prom 'count(http_server_request_duration_seconds_count{route=~".*/[0-9]+(/.*)?"})')"
pat="$(prom 'sum(http_server_request_duration_seconds_count{service="edemand",route="/api/bookings/[id]/complete"})')"
if [ -z "$raw" ] && [ -n "$pat" ]; then pass "metrics: routes are patterns, never raw ids" "/api/bookings/[id]/complete $pat"
else fail "metrics: routes are patterns, never raw ids" "raw-id series: ${raw:-0}, pattern: ${pat:-none}"; fi
con="$(prom 'sum(messaging_process_duration_seconds_count{queue="payments.events",type="booking.completed"})')"
if [ -n "$con" ]; then pass "metrics: consumer histogram, booking.completed in payments" "$con"
else fail "metrics: consumer histogram, booking.completed in payments" "none"; fi

# ------------------------------------------------------------------ 5. dashboard
c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$GRAFANA/api/dashboards/uid/edemand-red")"
if [ "$c" = 200 ]; then pass "grafana: RED dashboard provisioned" "$GRAFANA/d/edemand-red"
else fail "grafana: RED dashboard provisioned" "HTTP $c"; fi

echo
echo "open the traces:  $JAEGER/trace/${BOOK_TRACE:-?}   $JAEGER/trace/${DONE_TRACE:-?}"
echo
if [ "$FAILS" = 0 ]; then echo "ALL PASS"; exit 0; else echo "$FAILS FAILED"; exit 1; fi
