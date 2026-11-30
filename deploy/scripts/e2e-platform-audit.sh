#!/usr/bin/env bash
# End-to-end check of T10b (audit log, events and projections of the platform) through the API gateway and RabbitMQ:
#   - IAM announces each user (UserProfileChanged) and Building keeps its name and status (user_directory), also after
#     a suspension and a reactivation;
#   - Building announces the name of each building (BuildingRegistered) and Billing keeps it (building_directory);
#   - Billing announces the subscription and the payment (outbox): IAM (user_subscriptions) and Building
#     (building_subscriptions) keep the active plan;
#   - Seismic announces the latest IGP report and Notification keeps it (latest_reported_earthquake);
#   - the timeline of a user in IAM gets its registration, sign-in, building, invitation, subscription, payment and
#     alerts (acknowledged, resolved) once each, without personal data; the view of the platform gets the actions of
#     the staff with their reason;
#   - who reads the audit log: 401 without a token, 403 for an ADMINISTRATOR or RESIDENT, 200 for both platform roles;
#     400 for an invalid size or period; every outbox is published and every dead letter queue is empty.
# Prints a table: servicio | endpoint | quién | esperado | obtenido.
#
# Run it on its own stack, with the bootstrap on and the saved IGP answer:
#   export PLATFORM_ADMIN_EMAIL=e2e.admin@rumi.dev PLATFORM_ADMIN_PASSWORD='<at least 8 characters>'
#   FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake IGP_PROVIDER=fake \
#     PLATFORM_BOOTSTRAP_ENABLED=true COMPOSE_PROJECT_NAME=rumi-t10b docker compose up --build -d
#   COMPOSE_PROJECT_NAME=rumi-t10b bash scripts/e2e-platform-audit.sh
# Optional: BASE (default http://localhost:8080), RABBITMQ_API (default http://127.0.0.1:15672), SERVICES.
# Needs: docker compose, curl, python (only to read JSON). Exit code = number of failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

BASE="${BASE:-http://localhost:8080}"
RABBITMQ_API="${RABBITMQ_API:-http://127.0.0.1:15672}"
PASSWORD="Sismo-Seguro-2026"
RUN="$(date +%s)"
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-notification-service rumi-billing-service rumi-seismic-service}"
: "${PLATFORM_ADMIN_EMAIL:?Export PLATFORM_ADMIN_EMAIL (the same one the stack was started with)}"
: "${PLATFORM_ADMIN_PASSWORD:?Export PLATFORM_ADMIN_PASSWORD (the same one the stack was started with)}"
REASON="Prueba e2e de T10b: accion auditada de plataforma"
FAILURES=0
ROWS=()

step()  { printf '\n=== %s\n' "$*"; }
fail()  { printf '  FAIL  %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
json()  { python -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }
sql()   { docker compose exec -T postgres psql -U rumi -d "$1" -tAc "$2" | tr -d '\r'; }
uuid()  { python -c 'import uuid; print(uuid.uuid4())'; }

wait_started() {
  for service in "$@"; do
    printf '  waiting for %s' "$service"
    for _ in $(seq 1 150); do
      if docker compose logs --since 30m "$service" 2>/dev/null | grep -q "Started .*Application"; then
        printf ' ... up\n'; continue 2
      fi
      printf '.'; sleep 2
    done
    printf ' ... TIMEOUT\n'; fail "$service did not start"
  done
}

wait_for() {  # $1 expected, $2 command (string) -> prints the last value (waits up to 30 s)
  local value=""
  for _ in $(seq 1 60); do
    value="$(eval "$2")"
    [ "$value" = "$1" ] && break
    sleep 0.5
  done
  printf '%s' "$value"
}

call() {  # $1 method, $2 path, $3 token (may be empty), $4 body (optional) -> prints "<status> <body>"
  local args=(-s -o "$BODY" -w '%{http_code}' -X "$1" "$BASE$2")
  [ -n "$3" ] && args+=(-H "Authorization: Bearer $3")
  [ -n "${4:-}" ] && args+=(-H "Content-Type: application/json" -d "$4")
  curl "${args[@]}"
  printf ' '; cat "$BODY"
}

record() {  # $1 service, $2 endpoint, $3 who, $4 expected, $5 got
  ROWS+=("$1|$2|$3|$4|$5")
  [ "$4" = "$5" ] || FAILURES=$((FAILURES + 1))
}

check() {  # $1 service, $2 endpoint, $3 who, $4 expected status, $5 method, $6 path, $7 token, $8 body (optional)
  record "$1" "$2" "$3" "$4" "$(call "$5" "$6" "$7" "${8:-}" | cut -d' ' -f1)"
}

sign_in() {  # $1 email, $2 password -> prints "<userId> <token>"
  local response
  response="$(call POST /api/v1/authentication/sign-in '' "{\"email\":\"$1\",\"password\":\"$2\"}")"
  [ "${response%% *}" = 200 ] || { fail "sign-in $1 answered ${response%% *}"; return; }
  printf '%s %s' "$(printf '%s' "${response#* }" | json "d['userId']")" \
                 "$(printf '%s' "${response#* }" | json "d['token']")"
}

sign_up() {  # $1 sign-up path, $2 email, $3 full name
  [ "$(call POST "$1" '' "{\"email\":\"$2\",\"password\":\"$PASSWORD\",\"fullName\":\"$3\"}" | cut -d' ' -f1)" = 201 ] \
    || fail "sign-up $2"
}

token_with_building() {  # $1 token, $2 building -> prints a reissued token whose buildingIds carry the building
  local response
  for _ in $(seq 1 40); do
    response="$(call POST /api/v1/users/me/token "$1" '{}')"
    if [ "${response%% *}" = 200 ] && printf '%s' "${response#* }" | json "d['buildingIds']" | grep -q "$2"; then
      printf '%s' "${response#* }" | json "d['token']"; return
    fi
    sleep 0.5
  done
  fail "the token never carried building $2"; printf '%s' "$1"
}

publish_risk() {  # $1 building, $2 risk index id: a CRITICAL risk event as Seismic Correlation publishes it
  local payload="{\"buildingId\":\"$1\",\"riskIndexId\":\"$2\",\"seismicEventId\":\"$(uuid)\",\"riskLevel\":\"CRITICAL\",\"calculatedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}"
  local request
  request="$(python -c "import json,sys; print(json.dumps({'properties': {'content_type': 'application/json'}, 'routing_key': 'seismic-correlation.event.correlated', 'payload': sys.argv[1], 'payload_encoding': 'string'}))" "$payload")"
  curl -s -u rumi:rumi -H "Content-Type: application/json" -X POST \
       "$RABBITMQ_API/api/exchanges/%2F/rumi.seismic-correlation.events/publish" -d "$request" | json "d['routed']"
}

queue_messages() {  # $1 queue -> messages waiting in it
  curl -s -u rumi:rumi "$RABBITMQ_API/api/queues/%2F/$1" | json "d.get('messages', 'missing')"
}

timeline_types() {  # $1 user id -> the types of its timeline, sorted by name (some share the same instant)
  sql iamdb "SELECT string_agg(type, ',' ORDER BY type) FROM audit_entries WHERE subject_user_id = '$1'"
}

first_alert() {  # $1 building, $2 token -> the id of its first alert (waits up to 30 s)
  local id=""
  for _ in $(seq 1 60); do
    id="$(call GET "/api/v1/alerts?buildingId=$1" "$2" | cut -d' ' -f2- | json "d[0]['id'] if d else ''" 2>/dev/null)"
    [ -n "$id" ] && break
    sleep 0.5
  done
  printf '%s' "$id"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services are up"
# shellcheck disable=SC2086
wait_started $SERVICES

step "2. Users: IAM announces them, Building keeps the name and the status"
read -r PA_ID PA_TOKEN <<<"$(sign_in "$PLATFORM_ADMIN_EMAIL" "$PLATFORM_ADMIN_PASSWORD")"
A_EMAIL="t10b.admin.$RUN@rumi.dev"
R_EMAIL="t10b.res.$RUN@rumi.dev"
sign_up /api/v1/authentication/sign-up "$A_EMAIL" "Administradora Auditada"
sign_up /api/v1/authentication/resident-sign-up "$R_EMAIL" "Residente Auditado"
SUPPORT_EMAIL="t10b.support.$RUN@rumi.dev"
sign_up /api/v1/authentication/sign-up "$SUPPORT_EMAIL" "Soporte Rumi"
read -r A_ID A_TOKEN <<<"$(sign_in "$A_EMAIL" "$PASSWORD")"
read -r R_ID R_TOKEN <<<"$(sign_in "$R_EMAIL" "$PASSWORD")"
# The endpoint that creates support accounts arrives in T10c: here the account is made support in the database.
SUPPORT_ID="$(sql iamdb "SELECT id FROM users WHERE email = '$SUPPORT_EMAIL'")"
sql iamdb "UPDATE users SET role = 'PLATFORM_SUPPORT', access_expires_at = now() + interval '30 days' WHERE id = '$SUPPORT_ID'" > /dev/null
read -r _ S_TOKEN <<<"$(sign_in "$SUPPORT_EMAIL" "$PASSWORD")"
record building "user_directory: A (UserProfileChanged)" "IAM → Building" "Administradora Auditada ACTIVE" \
       "$(wait_for "Administradora Auditada ACTIVE" "sql buildingsdb \"SELECT full_name || ' ' || status FROM user_directory WHERE user_id = '$A_ID'\"")"
record building "user_directory sin correo" "IAM → Building" 0 \
       "$(sql buildingsdb "SELECT count(*) FROM user_directory WHERE full_name LIKE '%@%'")"

step "3. Building, invitation and resident"
BUILDING_NAME="Torre Auditada $RUN"
response="$(call POST /api/v1/buildings "$A_TOKEN" "{\"name\":\"$BUILDING_NAME\",\"address\":\"Av. Arequipa 200\",\"floors\":12,\"constructionYear\":2019,\"units\":48}")"
BUILDING="$(printf '%s' "${response#* }" | json "d['id']")"
A_TOKEN="$(token_with_building "$A_TOKEN" "$BUILDING")"
record billing "building_directory: nombre (BuildingRegistered + name)" "Building → Billing" "$BUILDING_NAME" \
       "$(wait_for "$BUILDING_NAME" "sql billingdb \"SELECT name FROM building_directory WHERE building_id = '$BUILDING'\"")"
response="$(call POST /api/v1/invitations "$A_TOKEN" "{\"buildingId\":\"$BUILDING\",\"occupancy\":\"OWNER\"}")"
INVITATION="$(printf '%s' "${response#* }" | json "d['token']")"
check building "POST /invitations/accept" "residente R" 200 POST /api/v1/invitations/accept "$R_TOKEN" "{\"token\":\"$INVITATION\"}"
R_TOKEN="$(token_with_building "$R_TOKEN" "$BUILDING")"

step "4. Subscription and payment: Billing announces them, IAM and Building keep the plan"
response="$(call POST /api/v1/subscriptions "$A_TOKEN" "{\"buildingId\":\"$BUILDING\",\"planCode\":\"MONTHLY\"}")"
SUBSCRIPTION="$(printf '%s' "${response#* }" | json "d['id']")"
response="$(call POST "/api/v1/subscriptions/$SUBSCRIPTION/checkout" "$A_TOKEN" '{}')"
PAYMENT_ID="$(printf '%s' "${response#* }" | json "d['checkoutUrl']" | python -c "import sys,urllib.parse as u; print(u.parse_qs(u.urlparse(sys.stdin.read().strip()).query)['payment_id'][0])")"
check billing "POST /subscriptions/{id}/checkout/confirm" "admin edificio" 200 POST "/api/v1/subscriptions/$SUBSCRIPTION/checkout/confirm" "$A_TOKEN" "{\"paymentId\":\"$PAYMENT_ID\"}"
record iam "user_subscriptions: A (SubscriptionChanged)" "Billing → IAM" "MONTHLY ACTIVE" \
       "$(wait_for "MONTHLY ACTIVE" "sql iamdb \"SELECT plan_code || ' ' || status FROM user_subscriptions WHERE user_id = '$A_ID'\"")"
record building "building_subscriptions (SubscriptionChanged)" "Billing → Building" "MONTHLY ACTIVE" \
       "$(wait_for "MONTHLY ACTIVE" "sql buildingsdb \"SELECT plan_code || ' ' || status FROM building_subscriptions WHERE building_id = '$BUILDING'\"")"

step "5. An alert acknowledged and resolved by A: Notification announces both"
record notification "evento de riesgo CRITICAL enrutado" "Seismic → Notification" True "$(publish_risk "$BUILDING" "$(uuid)")"
ALERT="$(first_alert "$BUILDING" "$A_TOKEN")"
check notification "PATCH /alerts/{id}/acknowledge" "admin edificio" 200 PATCH "/api/v1/alerts/$ALERT/acknowledge" "$A_TOKEN"
check notification "PATCH /alerts/{id}/resolve" "admin edificio" 200 PATCH "/api/v1/alerts/$ALERT/resolve" "$A_TOKEN"

step "6. Latest earthquake of the IGP: Seismic announces it, Notification keeps it"
LATEST_CODE="$(wait_for "$(sql seismiceventsdb "SELECT igp_code FROM seismic_events WHERE igp_code IS NOT NULL ORDER BY occurred_at DESC LIMIT 1")" \
       "sql notificationsdb \"SELECT igp_code FROM latest_reported_earthquake\"")"
record notification "latest_reported_earthquake = último de Seismic" "Seismic → Notification" \
       "$(sql seismiceventsdb "SELECT igp_code FROM seismic_events WHERE igp_code IS NOT NULL ORDER BY occurred_at DESC LIMIT 1")" "$LATEST_CODE"

step "7. A platform action: Building learns the status, the view of the platform gets the action"
check iam "POST /platform/users/{R}/suspension" "admin Rumi" 204 POST "/api/v1/platform/users/$R_ID/suspension" "$PA_TOKEN" "{\"reason\":\"$REASON\",\"confirm\":true,\"confirmTarget\":\"$R_ID\"}"
record building "user_directory: R suspendido" "IAM → Building" SUSPENDED \
       "$(wait_for SUSPENDED "sql buildingsdb \"SELECT status FROM user_directory WHERE user_id = '$R_ID'\"")"
check iam "DELETE /platform/users/{R}/suspension" "admin Rumi" 204 DELETE "/api/v1/platform/users/$R_ID/suspension" "$PA_TOKEN" "{\"reason\":\"$REASON\"}"
record building "user_directory: R reactivado" "IAM → Building" ACTIVE \
       "$(wait_for ACTIVE "sql buildingsdb \"SELECT status FROM user_directory WHERE user_id = '$R_ID'\"")"
# The suspension revoked the token of R (T10a): it signs in again.
read -r _ R_TOKEN <<<"$(sign_in "$R_EMAIL" "$PASSWORD")"

step "8. The timeline of A and of R in IAM"
EXPECTED_A="ALERT_ACKNOWLEDGED,ALERT_RESOLVED,BUILDING_REGISTERED,INVITATION_CREATED,PAYMENT_RECORDED,SUBSCRIPTION_CHANGED,SUBSCRIPTION_CHANGED,USER_REGISTERED,USER_SIGNED_IN"
record iam "línea de tiempo de A (9 entradas, una vez cada una)" "eventos" "$EXPECTED_A"        "$(wait_for "$EXPECTED_A" "timeline_types '$A_ID'")"
EXPECTED_R="PLATFORM_USER_REACTIVATED,PLATFORM_USER_SUSPENDED,RESIDENT_JOINED_BUILDING,USER_REGISTERED,USER_SIGNED_IN,USER_SIGNED_IN"
record iam "línea de tiempo de R (2 inicios de sesión)" "eventos" "$EXPECTED_R" "$(timeline_types "$R_ID")"
record iam "auditoría sin correos ni teléfonos" "sistema" 0 \
       "$(sql iamdb "SELECT count(*) FROM audit_entries WHERE details::text LIKE '%@%' OR details::text LIKE '%+51%' OR reason LIKE '%@%'")"

step "9. Who reads the audit log"
for route in "/api/v1/platform/audit" "/api/v1/platform/audit/users/$A_ID"; do
  label="GET ${route//$A_ID/\{A\}}"
  check gateway "$label" "sin token" 401 GET "$route" ""
  check gateway "$label" "admin edificio" 403 GET "$route" "$A_TOKEN"
  check gateway "$label" "residente" 403 GET "$route" "$R_TOKEN"
  check iam "$label" "soporte Rumi" 200 GET "$route" "$S_TOKEN"
  check iam "$label" "admin Rumi" 200 GET "$route" "$PA_TOKEN"
done
record iam "GET /platform/audit/users/{A}: total" "soporte Rumi" 9 \
       "$(call GET "/api/v1/platform/audit/users/$A_ID" "$S_TOKEN" | cut -d' ' -f2- | json "d['totalElements']")"
record iam "GET /platform/audit/users/{A}?types=PAYMENT_RECORDED" "soporte Rumi" "PAYMENT_RECORDED billing" \
       "$(call GET "/api/v1/platform/audit/users/$A_ID?types=PAYMENT_RECORDED" "$S_TOKEN" | cut -d' ' -f2- | json "' '.join(d['items'][0][k] for k in ('type','source')) if d['totalElements'] == 1 else d['totalElements']")"
record iam "GET /platform/audit/users/{A}?size=2&page=1" "soporte Rumi" "2 5" \
       "$(call GET "/api/v1/platform/audit/users/$A_ID?size=2&page=1" "$S_TOKEN" | cut -d' ' -f2- | json "str(len(d['items'])) + ' ' + str(d['totalPages'])")"
record iam "GET /platform/audit?actorId={admin Rumi}&subjectUserId={R}" "admin Rumi" "PLATFORM_USER_REACTIVATED,PLATFORM_USER_SUSPENDED con motivo" \
       "$(call GET "/api/v1/platform/audit?actorId=$PA_ID&subjectUserId=$R_ID" "$PA_TOKEN" | cut -d' ' -f2- | json "','.join(i['type'] for i in d['items']) + (' con motivo' if all(i['reason'] for i in d['items']) else ' sin motivo')")"
record iam "GET /platform/audit: solo PLATFORM_*" "soporte Rumi" True \
       "$(call GET "/api/v1/platform/audit?size=100" "$S_TOKEN" | cut -d' ' -f2- | json "all(i['type'].startswith('PLATFORM_') for i in d['items']) and d['totalElements'] > 0")"
check iam "GET /platform/audit?size=500" "soporte Rumi" 400 GET "/api/v1/platform/audit?size=500" "$S_TOKEN"
check iam "GET /platform/audit?from=to" "soporte Rumi" 400 GET "/api/v1/platform/audit?from=2026-11-29T00:00:00Z&to=2026-11-29T00:00:00Z" "$S_TOKEN"

step "10. Every outbox is published and every dead letter queue is empty"
for db in iamdb buildingsdb billingdb notificationsdb; do
  record "${db%db}" "outbox_events pendientes" sistema 0 \
         "$(wait_for 0 "sql $db \"SELECT count(*) FROM outbox_events WHERE published_at IS NULL\"")"
done
for queue in rumi.iam.audit.dlq rumi.iam.subscription-changed.dlq rumi.building-management.user-profile-changed.dlq \
             rumi.building-management.subscription-changed.dlq rumi.billing.building-registered.dlq \
             rumi.notification.seismic-event-reported.dlq; do
  record rabbitmq "$queue" sistema 0 "$(queue_messages "$queue")"
done

step "11. Result"
printf '%s\n' "${ROWS[@]}" | PYTHONIOENCODING=utf-8 python -c '
import sys
rows = [line.rstrip("\n").split("|") for line in sys.stdin if line.strip()]
header = ["servicio", "endpoint", "quién", "esperado", "obtenido"]
widths = [max(len(r[i]) for r in rows + [header]) for i in range(5)]
line = lambda r: " | ".join(c.ljust(w) for c, w in zip(r, widths)).rstrip()
print()
print(line(header))
print("-+-".join("-" * w for w in widths))
for r in rows:
    print(line(r) + ("" if r[3] == r[4] else "   <-- FALLA"))
'
printf '\n%s checks, %s\n' "${#ROWS[@]}" "$([ "$FAILURES" = 0 ] && echo 'ALL CHECKS PASSED' || echo "$FAILURES CHECK(S) FAILED")"
exit "$FAILURES"
