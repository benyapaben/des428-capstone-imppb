#!/usr/bin/env bash
# Beat 4 · find the trace: one request, found as one trace in Jaeger across both seams, and by its id in
# the logs of all three apps; plus its numbers in Prometheus / Grafana.
#
#   docker compose up -d --build --wait
#   bash scripts/beat4-find-the-trace.sh              # ~20 s: makes a booking and completes a job
#   bash scripts/beat4-find-the-trace.sh <trace id>   # look up a trace you already have (e.g. from beat 1)
#
# Seam 1 (HTTP):     a gateway booking → edemand → POST /intents (one span per attempt) → payments → SQL
# Seam 2 (RabbitMQ): completing a job → edemand writes booking.completed to its outbox with the trace
#                    context → the relay publishes it → payments (wallet credit) and notifications consume
#                    it, still in the same trace.
# Every response carries X-Trace-Id; open it at http://localhost:16686/trace/<id>. Exit 0 = PASS.
set -u
source "$(dirname "$0")/lib.sh"

curl -s --max-time 5 -o /dev/null "$JAEGER/api/services" || die "Jaeger not reachable at $JAEGER"

show_logs() {   # show_logs <trace id>: one matching log line per app
  local s line
  for s in edemand payments notifications; do
    line="$(docker compose logs "$s" --no-color --since 15m 2>/dev/null | grep "\"trace_id\":\"$1\"" | tail -1)"
    if [ -n "$line" ]; then
      printf '   %-13s %s\n' "$s" "$(printf '%s' "${line#*| }" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(`request_id=${j.request_id} msg="${j.msg}"${j.path?" "+j.method+" "+j.path:""}${j.type?" type="+j.type:""}`)}catch{console.log(s.slice(0,100))}})')"
    fi
  done
}
log_count() { docker compose logs "$2" --no-color --since 15m 2>/dev/null | grep -c "\"trace_id\":\"$1\""; }
# print_tree <trace id>: Jaeger can briefly answer empty while it is still storing spans, so retry
tree_ready() { TREE="$(trace_tree "$1")"; [ -n "$TREE" ]; }
print_tree() { wait_for 10 tree_ready "$1"; printf '%s\n' "$TREE"; }

# ---------------------------------------------------------------- look up a given trace
if [ $# -ge 1 ]; then
  title "Beat 4 · find the trace $1"
  if wait_for 15 trace_has "$1" .; then
    print_tree "$1"; echo
    pass "the trace is in Jaeger" "$JAEGER/trace/$1"
    echo; show_logs "$1"
  else fail "the trace is in Jaeger" "not found: $1"; fi
  finish
fi

pick_day
CUST="$(kc_token "$CUSTOMER")"; PROV="$(kc_token "$PROVIDER")"
[ -n "$CUST" ] && [ -n "$PROV" ] || die "no Keycloak tokens: is the stack up?"

title "Beat 4 · find the trace   (gateway $GW, jaeger $JAEGER, day $DAY)"

# ---------------------------------------------------------------- seam 1: the booking
book "$CUST" 09:00 gateway
say "POST /api/bookings → $CODE, order $ORDER"
say "X-Request-Id: $RID"
say "X-Trace-Id:   $TRACE"
echo
if wait_for 30 trace_has "$TRACE" "^edemand POST /intents" "^payments POST /intents"; then
  print_tree "$TRACE"; echo
  pass "seam 1 (HTTP): booking = one trace, edemand → payments" "$JAEGER/trace/$TRACE"
else fail "seam 1 (HTTP): booking = one trace, edemand → payments" "trace ${TRACE:-none} incomplete in Jaeger"; fi

# ---------------------------------------------------------------- seam 2: completing a job
echo
book "$CUST" 13:00 cod; JOB="$ORDER"
call "$CUST" GET "/api/bookings/$JOB"; OTP="$(printf '%s' "$BODY" | jget otp)"
call "$PROV" POST "/api/bookings/$JOB/confirm"
call "$PROV" POST "/api/bookings/$JOB/start"
call "$PROV" POST "/api/bookings/$JOB/complete" "{\"otp\":$OTP}"
say "POST /api/bookings/$JOB/complete → $CODE"
say "X-Trace-Id:   $TRACE"
echo
if wait_for 60 trace_has "$TRACE" "^edemand publish booking.completed" \
     "^payments process booking.completed" "^notifications process booking.completed"; then
  print_tree "$TRACE"; echo
  pass "seam 2 (RabbitMQ): complete = one trace into both consumers" "$JAEGER/trace/$TRACE"
else fail "seam 2 (RabbitMQ): complete = one trace into both consumers" "trace ${TRACE:-none} incomplete in Jaeger"; fi

# ---------------------------------------------------------------- the same id in the logs
echo
say "docker compose logs edemand payments notifications | grep '\"trace_id\":\"$TRACE\"'"
show_logs "$TRACE"
miss=""; for s in edemand payments notifications; do [ "$(log_count "$TRACE" "$s")" -gt 0 ] || miss="$miss$s "; done
if [ -z "$miss" ]; then pass "the trace id is in the logs of all three apps"
else fail "the trace id is in the logs of all three apps" "missing in: $miss"; fi

# ---------------------------------------------------------------- the numbers
sleep 6   # one Prometheus scrape interval
n="$(curl -s --max-time 10 --get --data-urlencode 'query=sum(http_server_request_duration_seconds_count{service="edemand",route="/api/bookings/[id]/complete"})' "$PROM/api/v1/query" | jget data.result.0.value.1)"
if [ -n "$n" ]; then pass "Prometheus counts the route as a pattern" "/api/bookings/[id]/complete: $n request(s)"
else fail "Prometheus counts the route as a pattern" "no series"; fi
say "RED dashboard: $GRAFANA/d/edemand-red"

finish
