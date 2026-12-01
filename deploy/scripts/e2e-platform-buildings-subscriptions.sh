#!/usr/bin/env bash
# End-to-end check of platform building access and T10d subscription administration through the gateway.
# Checks building creation and resident membership, the administrator-only residents route, platform subscription
# search/detail/correction, IAM audit projection, and transactional outbox delivery.
# Prints: service | endpoint | actor | expected | obtained. Exit code = number of failures.
#
# Run on an isolated stack with the platform bootstrap enabled:
#   export PLATFORM_ADMIN_EMAIL=e2e.admin@rumi.dev PLATFORM_ADMIN_PASSWORD='<at least 8 characters>'
#   FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake IGP_PROVIDER=fake \
#     PLATFORM_BOOTSTRAP_ENABLED=true COMPOSE_PROJECT_NAME=rumi-t10d docker compose up --build -d
#   COMPOSE_PROJECT_NAME=rumi-t10d bash scripts/e2e-platform-buildings-subscriptions.sh
# Needs docker compose, curl, python. Optional BASE, SERVICES. Use only on a disposable test stack.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

BASE="${BASE:-http://localhost:8080}"
PASSWORD="Sismo-Seguro-2026"
RUN="$(date +%s)"
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-billing-service}"
: "${PLATFORM_ADMIN_EMAIL:?Export PLATFORM_ADMIN_EMAIL (the same one the stack was started with)}"
: "${PLATFORM_ADMIN_PASSWORD:?Export PLATFORM_ADMIN_PASSWORD (the same one the stack was started with)}"
REASON="Prueba e2e de F1: correccion de suscripcion $RUN"
FAILURES=0
ROWS=()

json() { python -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }
sql() { docker compose exec -T postgres psql -U rumi -d "$1" -tAc "$2" | tr -d '\r'; }
call() {
  local args=(-s -o "$BODY" -w '%{http_code}' -X "$1" "$BASE$2")
  [ -n "$3" ] && args+=(-H "Authorization: Bearer $3")
  [ -n "${4:-}" ] && args+=(-H 'Content-Type: application/json' -d "$4")
  curl "${args[@]}"
  printf ' '; cat "$BODY"
}
body_of() { call "$1" "$2" "$3" "${4:-}" | cut -d' ' -f2- | json "$5"; }
record() {
  ROWS+=("$1|$2|$3|$4|$5")
  [ "$4" = "$5" ] || FAILURES=$((FAILURES + 1))
}
check() {
  record "$1" "$2" "$3" "$4" "$(call "$5" "$6" "$7" "${8:-}" | cut -d' ' -f1)"
}
sign_in() {
  local response
  response="$(call POST /api/v1/authentication/sign-in '' "{\"email\":\"$1\",\"password\":\"$2\"}")"
  [ "${response%% *}" = 200 ] || { printf 'sign-in failed for %s\n' "$1" >&2; return 1; }
  printf '%s %s' "$(printf '%s' "${response#* }" | json "d['userId']")" \
    "$(printf '%s' "${response#* }" | json "d['token']")"
}
token_with_building() {
  local response
  for _ in $(seq 1 40); do
    response="$(call POST /api/v1/users/me/token "$1" '{}')"
    if [ "${response%% *}" = 200 ] && printf '%s' "${response#* }" | json "d['buildingIds']" | grep -q "$2"; then
      printf '%s' "${response#* }" | json "d['token']"; return
    fi
    sleep 0.5
  done
  printf 'token did not include building %s\n' "$2" >&2; return 1
}
wait_for() {
  local expected="$1" command="$2" value=''
  for _ in $(seq 1 60); do value="$(eval "$command")"; [ "$value" = "$expected" ] && break; sleep 0.5; done
  printf '%s' "$value"
}
wait_started() {
  local service
  for service in "$@"; do
    printf 'Esperando a %s' "$service"
    for _ in $(seq 1 150); do
      if docker compose logs --since 30m "$service" 2>/dev/null | grep -q 'Started .*Application'; then
        printf ' listo\n'
        continue 2
      fi
      printf '.'
      sleep 2
    done
    printf ' timeout\n'
    record docker "${service} startup" sistema up timeout
  done
}

# shellcheck disable=SC2086
wait_started $SERVICES
read -r PA_ID PA_TOKEN <<<"$(sign_in "$PLATFORM_ADMIN_EMAIL" "$PLATFORM_ADMIN_PASSWORD")"
A_EMAIL="f1.admin.$RUN@rumi.dev"
R_EMAIL="f1.resident.$RUN@rumi.dev"
call POST /api/v1/authentication/sign-up '' "{\"email\":\"$A_EMAIL\",\"password\":\"$PASSWORD\",\"fullName\":\"Admin F1 $RUN\"}" >/dev/null
call POST /api/v1/authentication/resident-sign-up '' "{\"email\":\"$R_EMAIL\",\"password\":\"$PASSWORD\",\"fullName\":\"Resident F1 $RUN\"}" >/dev/null
read -r A_ID A_TOKEN <<<"$(sign_in "$A_EMAIL" "$PASSWORD")"
read -r R_ID R_TOKEN <<<"$(sign_in "$R_EMAIL" "$PASSWORD")"
BUILDING_NAME="Torre F1 $RUN"
response="$(call POST /api/v1/buildings "$A_TOKEN" "{\"name\":\"$BUILDING_NAME\",\"address\":\"Av. Arequipa 500\",\"floors\":8,\"constructionYear\":2020,\"units\":32}")"
BUILDING="$(printf '%s' "${response#* }" | json "d['id']")"
A_TOKEN="$(token_with_building "$A_TOKEN" "$BUILDING")"
INVITATION="$(call POST /api/v1/invitations "$A_TOKEN" "{\"buildingId\":\"$BUILDING\",\"occupancy\":\"TENANT\"}" | cut -d' ' -f2- | json "d['token']")"
check building 'POST /api/v1/invitations/accept' 'resident' 200 POST /api/v1/invitations/accept "$R_TOKEN" "{\"token\":\"$INVITATION\"}"
R_TOKEN="$(token_with_building "$R_TOKEN" "$BUILDING")"
check gateway 'GET /api/v1/buildings/{id}/residents' 'resident' 403 GET "/api/v1/buildings/$BUILDING/residents" "$R_TOKEN"
record gateway 'GET /api/v1/buildings/{id}/residents' 'building administrator' 200 \
  "$(call GET "/api/v1/buildings/$BUILDING/residents" "$A_TOKEN" | cut -d' ' -f1)"

SUBSCRIPTION="$(call POST /api/v1/subscriptions "$A_TOKEN" "{\"buildingId\":\"$BUILDING\",\"planCode\":\"MONTHLY\"}" | cut -d' ' -f2- | json "d['id']")"
PAYMENT_ID="$(call POST "/api/v1/subscriptions/$SUBSCRIPTION/checkout" "$A_TOKEN" '{}' | cut -d' ' -f2- | json "d['checkoutUrl']" | python -c "import sys,urllib.parse as u; print(u.parse_qs(u.urlparse(sys.stdin.read().strip()).query)['payment_id'][0])")"
call POST "/api/v1/subscriptions/$SUBSCRIPTION/checkout/confirm" "$A_TOKEN" "{\"paymentId\":\"$PAYMENT_ID\"}" >/dev/null

SUPPORT_EMAIL="f1.support.$RUN@rumi.dev"
call POST /api/v1/authentication/sign-up '' "{\"email\":\"$SUPPORT_EMAIL\",\"password\":\"$PASSWORD\",\"fullName\":\"Support F1 $RUN\"}" >/dev/null
SUPPORT_ID="$(sql iamdb "SELECT id FROM users WHERE email = '$SUPPORT_EMAIL'")"
sql iamdb "UPDATE users SET role = 'PLATFORM_SUPPORT', access_expires_at = now() + interval '30 days' WHERE id = '$SUPPORT_ID'" >/dev/null
read -r _ SUPPORT_TOKEN <<<"$(sign_in "$SUPPORT_EMAIL" "$PASSWORD")"

check billing 'GET /api/v1/platform/subscriptions?status=ACTIVE&buildingId=…' 'platform support' 200 GET \
  "/api/v1/platform/subscriptions?status=ACTIVE&buildingId=$BUILDING" "$SUPPORT_TOKEN"
record billing 'filtro ACTIVE + buildingId devuelve solo la suscripcion del edificio' 'platform support' "$SUBSCRIPTION" \
  "$(body_of GET "/api/v1/platform/subscriptions?status=ACTIVE&buildingId=$BUILDING" "$SUPPORT_TOKEN" '' \
    "d['items'][0]['id'] if d['totalItems'] == 1 and len(d['items']) == 1 else 'count=' + str(d['totalItems'])")"
check billing 'GET /api/v1/platform/subscriptions/{id}' 'platform support' 200 GET \
  "/api/v1/platform/subscriptions/$SUBSCRIPTION" "$SUPPORT_TOKEN"
check billing 'PATCH /api/v1/platform/subscriptions/{id}' 'platform support' 403 PATCH \
  "/api/v1/platform/subscriptions/$SUBSCRIPTION" "$SUPPORT_TOKEN" "{\"reason\":\"$REASON\",\"cancel\":true,\"confirm\":true,\"confirmTarget\":\"$SUBSCRIPTION\"}"
check billing 'PATCH cancellation without confirm' 'platform admin' 400 PATCH \
  "/api/v1/platform/subscriptions/$SUBSCRIPTION" "$PA_TOKEN" "{\"reason\":\"$REASON\",\"cancel\":true}"
NEW_EXPIRY="$(python -c 'import datetime as d; print((d.datetime.now(d.timezone.utc)+d.timedelta(days=90)).replace(microsecond=0).isoformat().replace("+00:00","Z"))')"
check billing 'PATCH expiry extension' 'platform admin' 200 PATCH "/api/v1/platform/subscriptions/$SUBSCRIPTION" "$PA_TOKEN" \
  "{\"reason\":\"$REASON\",\"expiresAt\":\"$NEW_EXPIRY\"}"
check billing 'PATCH confirmed cancellation' 'platform admin' 200 PATCH "/api/v1/platform/subscriptions/$SUBSCRIPTION" "$PA_TOKEN" \
  "{\"reason\":\"$REASON\",\"cancel\":true,\"confirm\":true,\"confirmTarget\":\"$SUBSCRIPTION\"}"
record iam 'PLATFORM_SUBSCRIPTION_CORRECTED entries' 'Billing → IAM' 2 \
  "$(wait_for 2 "sql iamdb \"SELECT count(*) FROM audit_entries WHERE subject_building_id = '$BUILDING' AND type = 'PLATFORM_SUBSCRIPTION_CORRECTED' AND reason = '$REASON'\"")"
record billing 'Billing outbox published' 'system' 0 \
  "$(wait_for 0 "sql billingdb \"SELECT count(*) FROM outbox_events WHERE published_at IS NULL\"")"

printf '\n%-14s | %-55s | %-24s | %-12s | %s\n' service endpoint actor expected obtained
printf '%s\n' "${ROWS[@]}" | while IFS='|' read -r service endpoint actor expected obtained; do
  printf '%-14s | %-55s | %-24s | %-12s | %s\n' "$service" "$endpoint" "$actor" "$expected" "$obtained"
done
printf '\nFailures: %s\n' "$FAILURES"
exit "$FAILURES"
