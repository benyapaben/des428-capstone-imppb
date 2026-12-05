# Shared helpers for the four demo scripts (scripts/beat*.sh). Sourced, never run on its own.
# Every beat talks to the stack only from the outside, through the gateway on :8080, exactly as a
# marker would; Keycloak, Jaeger, Prometheus, RabbitMQ and pay-db are read only to show the result.
#
# Needs bash, curl, node and docker compose (beat 3 also needs openssl).

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2

GW="${GW:-http://localhost:8080}"
KC="${KC:-http://localhost:8081}"
JAEGER="${JAEGER:-http://localhost:16686}"
PROM="${PROM:-http://localhost:9090}"
GRAFANA="${GRAFANA:-http://localhost:3001}"
PASSWORD='eDemand-2026!'          # SEED_PASSWORD (lib/db/seed.js), the same for every seeded login
CUSTOMER=nong@example.com         # customer #1
PROVIDER=sparkle@example.com      # provider #1, approved
PROVIDER_ID=1
SERVICE_ID=2                      # a 90-minute service of provider #1

FAILS=0
title() { printf '\n== %s\n\n' "$1"; }
say()   { printf '   %s\n' "$*"; }
row()   { printf '%-62s %-5s %s\n' "$@"; }
pass()  { row "$1" PASS "${2:-}"; }
fail()  { row "$1" FAIL "${2:-}"; FAILS=$((FAILS + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1" "${4:-$2}"; else fail "$1" "got $2, want $3 ${4:-}"; fi; }
die()   { echo "ERROR: $*" >&2; exit 2; }
finish() {
  echo
  if [ "$FAILS" = 0 ]; then echo "PASS"; exit 0; fi
  echo "FAIL ($FAILS check(s) failed)"; exit 1
}

jget() {   # jget <dotted.path> < json
  node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{let v=JSON.parse(s);for(const k of process.argv[1].split("."))v=v?.[k];console.log(typeof v==="object"&&v!==null?JSON.stringify(v):(v??""))}catch{console.log("")}})' "$1"
}

# kc_token <email> [client]: a token straight from Keycloak (client "web" unless given)
kc_token() {
  curl -s --max-time 10 -d grant_type=password -d "client_id=${2:-web}" -d "username=$1" \
    --data-urlencode "password=$PASSWORD" "$KC/realms/edemand/protocol/openid-connect/token" | jget access_token
}

# call <token|-> <METHOD> <path> [json]: one request through the gateway.
# Sets CODE, BODY, TRACE (X-Trace-Id) and RID (X-Request-Id).
call() {
  local hdr out auth=()
  [ "$1" != - ] && auth=(-H "Authorization: Bearer $1")
  hdr="$(mktemp)"
  out="$(curl -s --max-time 60 -D "$hdr" -w '\n%{http_code}' -X "$2" ${auth[@]+"${auth[@]}"} \
    -H 'content-type: application/json' ${4:+-d "$4"} "$GW$3")"
  CODE="$(printf '%s' "$out" | tail -n1)"
  BODY="$(printf '%s' "$out" | sed '$d')"
  TRACE="$(grep -i '^x-trace-id:' "$hdr" | tr -d '\r' | awk '{print $2}')"
  RID="$(grep -i '^x-request-id:' "$hdr" | tr -d '\r' | awk '{print $2}')"
  rm -f "$hdr"
}

# wait_for <seconds> <command...>: retries the command every second until it succeeds
wait_for() {
  local end=$((SECONDS + $1)); shift
  while [ "$SECONDS" -lt "$end" ]; do "$@" && return 0; sleep 1; done
  return 1
}

future_date() {   # a Mon-Sat date <n> days ahead (seeded opening hours are Mon-Sat 09:00-18:00)
  local d dow
  d="$(date -d "+$1 days" +%F 2>/dev/null || date -v+"$1"d +%F)"
  dow="$(date -d "$d" +%u 2>/dev/null || date -j -f %F "$d" +%u)"
  if [ "$dow" = 7 ]; then d="$(date -d "$d +1 day" +%F 2>/dev/null || date -j -v+1d -f %F "$d" +%F)"; fi
  echo "$d"
}
pick_day() { DAY="$(future_date $((10 + RANDOM % 300)))"; }   # each run books its own day

# book <token> <HH:MM> <gateway|cod>: sets CODE, BODY, TRACE and ORDER. Retries on another day if
# an earlier run already holds that slot (409).
book() {
  local i
  for i in 1 2 3; do
    call "$1" POST /api/bookings \
      "{\"provider_id\":$PROVIDER_ID,\"service_date\":\"$DAY\",\"starting_time\":\"$2\",\"items\":[{\"service_id\":$SERVICE_ID,\"quantity\":1}],\"payment_method\":\"$3\"}"
    [ "$CODE" = 409 ] || break
    pick_day
  done
  ORDER="$(printf '%s' "$BODY" | jget order.id)"
}

pay_sql() { docker compose exec -T pay-db psql -U postgres -d pay_db -tAc "$1" 2>/dev/null | tr -d '[:space:]'; }
intents() { pay_sql "SELECT count(*) FROM payment_intents WHERE order_id = $1"; }

# trace_tree <trace id>: the trace as stored in Jaeger, one line per span, indented by parent
trace_tree() {
  curl -s --max-time 10 "$JAEGER/api/traces/$1" | node -e '
    let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{
      const t=JSON.parse(s).data?.[0]; if(!t) return;
      const by=Object.fromEntries(t.spans.map(x=>[x.spanID,x]));
      const t0=Math.min(...t.spans.map(x=>x.startTime));
      const parent=x=>x.references?.find(r=>r.refType==="CHILD_OF")?.spanID;
      const depth=x=>{let d=0,p=parent(x);while(p&&by[p]){d++;p=parent(by[p])}return d};
      const noise=/^middleware - |^pg-pool\.connect|^pg\.connect|^resolve page|^start response/;
      for (const x of [...t.spans].sort((a,b)=>a.startTime-b.startTime)) {
        if (process.argv[1]!=="all" && noise.test(x.operationName)) continue;
        const err=x.tags.some(g=>g.key==="otel.status_code"&&g.value==="ERROR");
        console.log(String(((x.startTime-t0)/1000).toFixed(0)).padStart(6)+" ms  "+"  ".repeat(depth(x))+
          t.processes[x.processID].serviceName+"  "+x.operationName+"  ("+(x.duration/1000).toFixed(1)+" ms)"+(err?"  ERROR":""));
      }
    }catch{}})' "${2:-}"
}
# trace_has <trace id> <pattern>...: every pattern matches some "service operation" line
trace_has() {
  local id="$1" lines p; shift
  lines="$(trace_tree "$id" all | sed -E 's/^ *[0-9]+ ms +//; s/  +/ /g')"
  for p in "$@"; do printf '%s\n' "$lines" | grep -q -- "$p" || return 1; done
}
