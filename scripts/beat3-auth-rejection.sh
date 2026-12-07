#!/usr/bin/env bash
# Beat 3 · auth rejection: real Keycloak tokens through the gateway. Every app checks every token
# itself (the gateway checks none): a forged, a wrong-audience and an expired token each get 401 from
# payments, notifications and the monolith. Then the BOLA attack on GET /api/jobs/:id gets 403.
#
#   docker compose up -d --build --wait
#   bash scripts/beat3-auth-rejection.sh         # ~65 s: it waits for a 60 s token to expire
#   SKIP_EXPIRY=1 bash scripts/beat3-auth-rejection.sh    # ~5 s, without the expired-token rows
#
# Tokens: "web" is the normal login client; "aud-test" issues tokens with no API audience; "expiry-test"
# issues 60 s tokens (deploy/keycloak/edemand-realm.json). The forged ones are made here: a real token with
# its payload edited (old signature kept), and the same claims signed with a fresh attacker RSA key.
# Needs openssl. Exit 0 = PASS.
set -u
source "$(dirname "$0")/lib.sh"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

b64url_enc() { base64 | tr -d '=\n' | tr '/+' '_-'; }
b64url_dec() { local s; s="$(printf '%s' "$1" | tr '_-' '/+')"; while [ $(( ${#s} % 4 )) -ne 0 ]; do s="$s="; done; printf '%s' "$s" | base64 -d; }
part()  { printf '%s' "$1" | cut -d. -f"$2"; }
claim() { b64url_dec "$(part "$1" 2)" | sed -nE "s/.*\"$2\":(\"[^\"]*\"|\[[^]]*\]|[0-9]+).*/\1/p"; }

ROUTES=("payments|/api/provider/wallet" "notifications|/api/notifications" "monolith|/api/me")
each_route() {   # each_route <case> <expected status> [token]
  local r code
  for r in "${ROUTES[@]}"; do
    if [ -n "${3:-}" ]; then call "$3" GET "${r#*|}"; else call - GET "${r#*|}"; fi
    code="$CODE"
    check "$(printf '%-13s %s' "${r%%|*}" "$1")" "$code" "$2" "$code $(printf '%s' "$BODY" | jget error)"
  done
}

# ---------------------------------------------------------------- tokens (the 60 s one first)
EXPIRING="$(kc_token "$PROVIDER" expiry-test)"; [ -n "$EXPIRING" ] || die "no expiry-test token: is the stack up and the realm imported?"
VALID="$(kc_token "$PROVIDER")"
WRONG_AUD="$(kc_token "$PROVIDER" aud-test)"
TAMPERED="$(part "$VALID" 1).$(b64url_dec "$(part "$VALID" 2)" | sed -E 's/"app_id":[0-9]+/"app_id":2/' | b64url_enc).$(part "$VALID" 3)"
openssl genrsa -out "$WORK/attacker.pem" 2048 2>/dev/null || die "openssl genrsa failed"
SIGNED="$(part "$VALID" 1).$(part "$VALID" 2)"
ATTACKER="$SIGNED.$(printf '%s' "$SIGNED" | openssl dgst -sha256 -sign "$WORK/attacker.pem" -binary | b64url_enc)"

title "Beat 3 · auth rejection: every app checks the token itself   (gateway $GW, user $PROVIDER)"
say "valid token        aud=$(claim "$VALID" aud)"
say "wrong-audience     aud=$(a="$(claim "$WRONG_AUD" aud)"; echo "${a:-(none)}")"
say "forged (payload)   app_id 1 → 2, original signature kept"
say "forged (key)       same claims, signed by an attacker's RSA key"
echo

each_route "valid token (control)"             200 "$VALID"
each_route "no token"                          401
each_route "forged: payload edited"            401 "$TAMPERED"
each_route "forged: attacker's key"            401 "$ATTACKER"
each_route "wrong audience"                    401 "$WRONG_AUD"

# ---------------------------------------------------------------- BOLA: another customer's job
echo
say "BOLA (broken object-level authorization) on GET /api/jobs/:id, fixed in PR #5"
NONG="$(kc_token "$CUSTOMER")"; SOMCHAI="$(kc_token somchai@example.com)"
call "$NONG" GET /api/jobs
JOB="$(printf '%s' "$BODY" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);const a=Array.isArray(j)?j:(j.items||j.jobs||[]);console.log(a[0]?.id??"")}catch{console.log("")}})')"
[ -n "$JOB" ] || die "no job of $CUSTOMER found (GET /api/jobs -> HTTP $CODE)"
call "$NONG" GET "/api/jobs/$JOB"
check "$(printf '%-13s %s' monolith "owner reads their own job $JOB")" "$CODE" 200
call "$SOMCHAI" GET "/api/jobs/$JOB"
check "$(printf '%-13s %s' monolith "another customer reads job $JOB")" "$CODE" 403 "403 $(printf '%s' "$BODY" | jget error)"

# ---------------------------------------------------------------- the expired token
if [ "${SKIP_EXPIRY:-0}" = 1 ]; then
  echo; say "SKIP_EXPIRY=1: expired-token rows skipped"
else
  echo
  wait_s=$(( $(claim "$EXPIRING" exp) - $(date +%s) + 3 ))
  each_route "60 s token, still valid"           200 "$EXPIRING"
  if [ "$wait_s" -gt 0 ]; then say "waiting ${wait_s}s for that token to expire ..."; sleep "$wait_s"; fi
  each_route "the same token, expired"           401 "$EXPIRING"
fi

finish
