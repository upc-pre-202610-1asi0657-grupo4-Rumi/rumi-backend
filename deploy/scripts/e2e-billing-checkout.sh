#!/usr/bin/env bash
# End-to-end check of the subscription payment with Mercado Pago Checkout Pro (T6) through the API gateway, with the
# fake provider (nothing is charged, nothing leaves the stack):
#   an administrator registers a building and reissues its token -> chooses a plan -> creates the checkout -> comes
#   back with the payment id -> Billing confirms it and activates the subscription.
# Also checks: the checkout is reused, a pending payment stores nothing, the same payment twice renews once, another
# administrator cannot choose or pay for the building, the old card endpoint is gone and no table can hold card data.
#
# Run it with the fake provider, whatever deploy/.env says:
#   PAYMENTS_PROVIDER=fake COMPOSE_PROJECT_NAME=rumi-prueba docker compose up --build -d
#   COMPOSE_PROJECT_NAME=rumi-prueba bash scripts/e2e-billing-checkout.sh
# Optional: BASE (default http://localhost:8080), SERVICES, COMPOSE_PROJECT_NAME.
# Needs: docker compose, curl, python (only to read JSON). Exit code = number of failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

BASE="${BASE:-http://localhost:8080}"
PASSWORD="Sismo-Seguro-2026"
RUN="$(date +%s)"
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-billing-service}"
FAILURES=0

step()  { printf '\n=== %s\n' "$*"; }
pass()  { printf '  PASS  %s\n' "$*"; }
fail()  { printf '  FAIL  %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1 ($3)"; else fail "$1: expected $2, got $3"; fi; }
json()  { python -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }
sql()   { docker compose exec -T postgres psql -U rumi -d "$1" -tAc "$2" | tr -d '\r'; }

wait_started() {
  for service in "$@"; do
    printf '  waiting for %s' "$service"
    for _ in $(seq 1 120); do
      if docker compose logs --since 30m "$service" 2>/dev/null | grep -q "Started .*Application"; then
        printf ' ... up\n'; continue 2
      fi
      printf '.'; sleep 2
    done
    printf ' ... TIMEOUT\n'; fail "$service did not start"
  done
}

post() {  # $1 path, $2 body, $3 token (optional) -> prints "<status> <body>"
  local auth=()
  [ -n "${3:-}" ] && auth=(-H "Authorization: Bearer $3")
  curl -s -o "$BODY" -w '%{http_code}' -X POST "$BASE$1" -H "Content-Type: application/json" "${auth[@]}" -d "$2"
  printf ' '; cat "$BODY"
}

sign_up_and_in() {  # $1 email, $2 full name -> prints "<userId> <token>"
  local response
  response="$(post /api/v1/authentication/sign-up "{\"email\":\"$1\",\"password\":\"$PASSWORD\",\"fullName\":\"$2\"}")"
  [ "${response%% *}" = 201 ] || { fail "sign-up $1 answered ${response%% *}"; return; }
  response="$(post /api/v1/authentication/sign-in "{\"email\":\"$1\",\"password\":\"$PASSWORD\"}")"
  [ "${response%% *}" = 200 ] || { fail "sign-in $1 answered ${response%% *}"; return; }
  printf '%s %s' "$(printf '%s' "${response#* }" | json "d['userId']")" \
                 "$(printf '%s' "${response#* }" | json "d['token']")"
}

register_building() {  # $1 admin token, $2 name -> prints the building id
  local response
  response="$(post /api/v1/buildings "{\"name\":\"$2\",\"address\":\"Av. Arequipa 100\",\"floors\":10,\"constructionYear\":2018,\"units\":40}" "$1")"
  [ "${response%% *}" = 201 ] || { fail "POST /api/v1/buildings answered ${response%% *}"; return; }
  printf '%s' "${response#* }" | json "d['id']"
}

token_with_building() {  # $1 token, $2 building -> prints a reissued token whose buildingIds carry the building
  local response
  for _ in $(seq 1 40); do
    response="$(post /api/v1/users/me/token '{}' "$1")"
    if [ "${response%% *}" = 200 ] && printf '%s' "${response#* }" | json "d['buildingIds']" | grep -q "$2"; then
      printf '%s' "${response#* }" | json "d['token']"; return
    fi
    sleep 0.5
  done
  printf '%s' "$1"
}

payment_id_of() {  # $1 checkout URL -> prints its payment_id
  python -c "import sys,urllib.parse as u; print(u.parse_qs(u.urlparse(sys.argv[1]).query)['payment_id'][0])" "$1"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services are up; Billing must use the fake provider"
# shellcheck disable=SC2086
wait_started $SERVICES
check "PAYMENTS_PROVIDER of Billing" fake \
      "$(docker compose exec -T rumi-billing-service printenv PAYMENTS_PROVIDER | tr -d '\r')"

step "2. Administrators A and B register a building each and reissue their tokens"
read -r _ TOKEN_A <<<"$(sign_up_and_in "pay.admin.a.$RUN@rumi.dev" "Administradora A")"
read -r _ TOKEN_B <<<"$(sign_up_and_in "pay.admin.b.$RUN@rumi.dev" "Administrador B")"
BUILDING="$(register_building "$TOKEN_A" "Torre Pagos $RUN")"
OTHER_BUILDING="$(register_building "$TOKEN_B" "Torre Vecina Pagos $RUN")"
TOKEN_A="$(token_with_building "$TOKEN_A" "$BUILDING")"
TOKEN_B="$(token_with_building "$TOKEN_B" "$OTHER_BUILDING")"

step "3. Choosing a plan needs the building in the token"
check "B cannot choose a plan for the building of A" 403 \
      "$(post /api/v1/subscriptions "{\"buildingId\":\"$BUILDING\",\"planCode\":\"MONTHLY\"}" "$TOKEN_B" | cut -d' ' -f1)"
response="$(post /api/v1/subscriptions "{\"buildingId\":\"$BUILDING\",\"planCode\":\"MONTHLY\"}" "$TOKEN_A")"
check "A chooses MONTHLY" 201 "${response%% *}"
SUBSCRIPTION="$(printf '%s' "${response#* }" | json "d['id']")"

step "4. The checkout: price of the plan, in PEN, back to the billing page of the building"
response="$(post "/api/v1/subscriptions/$SUBSCRIPTION/checkout" '' "$TOKEN_A")"
check "A creates the checkout" 201 "${response%% *}"
CHECKOUT="$(printf '%s' "${response#* }" | json "d['checkoutId']")"
CHECKOUT_URL="$(printf '%s' "${response#* }" | json "d['checkoutUrl']")"
check "amount and currency from the plan" "199.0 PEN" "$(printf '%s' "${response#* }" | json "str(d['amount']) + ' ' + d['currency']")"
check "returns to /building/<id>/billing/result" yes \
      "$(case "$CHECKOUT_URL" in "http://localhost:4200/building/$BUILDING/billing/result?"*) echo yes;; *) echo no;; esac)"
response="$(post "/api/v1/subscriptions/$SUBSCRIPTION/checkout" '' "$TOKEN_A")"
check "a second request reuses the open checkout" "200 $CHECKOUT" \
      "${response%% *} $(printf '%s' "${response#* }" | json "d['checkoutId']")"
check "B cannot create a checkout for the subscription of A" 404 \
      "$(post "/api/v1/subscriptions/$SUBSCRIPTION/checkout" '' "$TOKEN_B" | cut -d' ' -f1)"
check "without a token" 401 "$(post "/api/v1/subscriptions/$SUBSCRIPTION/checkout" '' | cut -d' ' -f1)"

step "5. A pending payment stores nothing; the approved one activates the subscription once"
PAYMENT_ID="$(payment_id_of "$CHECKOUT_URL")"
PENDING_ID="fake-pending-${PAYMENT_ID#fake-}"
response="$(post "/api/v1/subscriptions/$SUBSCRIPTION/checkout/confirm" "{\"paymentId\":\"$PENDING_ID\"}" "$TOKEN_A")"
check "a pending payment answers 202 PENDING" "202 PENDING" "${response%% *} $(printf '%s' "${response#* }" | json "d['status']")"
check "nothing stored for it" 0 "$(sql billingdb "SELECT count(*) FROM payments WHERE subscription_id = '$SUBSCRIPTION'")"
response="$(post "/api/v1/subscriptions/$SUBSCRIPTION/checkout/confirm" "{\"paymentId\":\"$PAYMENT_ID\"}" "$TOKEN_A")"
check "the approved payment answers 200 APPROVED / ACTIVE" "200 APPROVED ACTIVE" \
      "${response%% *} $(printf '%s' "${response#* }" | json "d['status'] + ' ' + d['subscription']['status']")"
EXPIRES="$(printf '%s' "${response#* }" | json "d['subscription']['expiresAt'][:19]")"
response="$(post "/api/v1/subscriptions/$SUBSCRIPTION/checkout/confirm" "{\"paymentId\":\"$PAYMENT_ID\"}" "$TOKEN_A")"
check "the same payment again answers 200 with the same expiry" "200 $EXPIRES" \
      "${response%% *} $(printf '%s' "${response#* }" | json "d['subscription']['expiresAt'][:19]")"
check "one payment stored, from the provider FAKE" "1 FAKE" \
      "$(sql billingdb "SELECT count(*) || ' ' || max(provider) FROM payments WHERE subscription_id = '$SUBSCRIPTION'")"
check "the checkout is PAID" PAID "$(sql billingdb "SELECT status FROM checkouts WHERE id = '$CHECKOUT'")"
check "B cannot confirm a payment of A" 404 \
      "$(post "/api/v1/subscriptions/$SUBSCRIPTION/checkout/confirm" "{\"paymentId\":\"$PAYMENT_ID\"}" "$TOKEN_B" | cut -d' ' -f1)"

step "6. No card data anywhere"
check "the old card endpoint POST /api/v1/payments is gone" 404 \
      "$(post /api/v1/payments '{"subscriptionId":"x","card":{}}' "$TOKEN_A" | cut -d' ' -f1)"
check "no column of billingdb can hold card data" 0 \
      "$(sql billingdb "SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public' AND (column_name LIKE '%card%' OR column_name LIKE '%cvv%' OR column_name LIKE '%last4%' OR column_name LIKE '%holder%')")"
check "the payment history has no card fields" no \
      "$(curl -s "$BASE/api/v1/subscriptions/$SUBSCRIPTION/payments" -H "Authorization: Bearer $TOKEN_A" | grep -q 'card' && echo yes || echo no)"

printf '\n%s\n' "$([ "$FAILURES" = 0 ] && echo 'ALL CHECKS PASSED' || echo "$FAILURES CHECK(S) FAILED")"
exit "$FAILURES"
