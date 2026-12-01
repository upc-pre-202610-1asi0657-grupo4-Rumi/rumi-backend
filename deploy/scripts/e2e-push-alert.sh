#!/usr/bin/env bash
# End-to-end check of the push alerts (T7) through the API gateway and RabbitMQ, with the fake push provider:
#   a resident registers a browser, joins a building and registers a second device -> IAM publishes its contact with
#   the devices (outbox) -> Notification keeps them -> a CRITICAL risk event raises an alert -> one push per device
#   and one email per member.
# Also checks: a device registered before joining travels when the user joins, a token that moves to another user
# moves in Notification too, a redelivered event and a MEDIUM alert push nothing, and neither IAM nor Notification
# logs the tokens.
#
# Run it on a stack WITHOUT Firebase credentials (the fake), even if deploy/.env has them:
#   FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= COMPOSE_PROJECT_NAME=rumi-t7 docker compose up --build -d
#   COMPOSE_PROJECT_NAME=rumi-t7 bash scripts/e2e-push-alert.sh
# Optional: BASE (default http://localhost:8080), MAILPIT (default http://127.0.0.1:8025),
#           RABBITMQ_API (default http://127.0.0.1:15672), SERVICES, COMPOSE_PROJECT_NAME.
# Needs: docker compose, curl, python (only to read JSON). Exit code = number of failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

BASE="${BASE:-http://localhost:8080}"
MAILPIT="${MAILPIT:-http://127.0.0.1:8025}"
RABBITMQ_API="${RABBITMQ_API:-http://127.0.0.1:15672}"
PASSWORD="Sismo-Seguro-2026"
RUN="$(date +%s)"
ADMIN_EMAIL="push.admin.$RUN@rumi.dev"
RESIDENT_EMAIL="push.res.$RUN@rumi.dev"
OTHER_EMAIL="push.other.$RUN@rumi.dev"
BROWSER_TOKEN="e2e-browser-token-$RUN-AAAAAA"
PHONE_TOKEN="e2e-phone-token-$RUN-BBBBBB"
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-notification-service}"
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

wait_for() {  # $1 expected, $2 command (string) -> prints the last value (waits up to 30 s)
  local value=""
  for _ in $(seq 1 60); do
    value="$(eval "$2")"
    [ "$value" = "$1" ] && break; sleep 0.5
  done
  printf '%s' "$value"
}

post() {  # $1 path, $2 body, $3 token (optional) -> prints "<status> <body>"
  local auth=()
  [ -n "${3:-}" ] && auth=(-H "Authorization: Bearer $3")
  curl -s -o "$BODY" -w '%{http_code}' -X POST "$BASE$1" -H "Content-Type: application/json" "${auth[@]}" -d "$2"
  printf ' '; cat "$BODY"
}

sign_up_and_in() {  # $1 sign-up path, $2 email, $3 full name -> prints "<userId> <token>"
  local response
  response="$(post "$1" "{\"email\":\"$2\",\"password\":\"$PASSWORD\",\"fullName\":\"$3\"}")"
  [ "${response%% *}" = 201 ] || { fail "sign-up $2 answered ${response%% *}"; return; }
  response="$(post /api/v1/authentication/sign-in "{\"email\":\"$2\",\"password\":\"$PASSWORD\"}")"
  [ "${response%% *}" = 200 ] || { fail "sign-in $2 answered ${response%% *}"; return; }
  printf '%s %s' "$(printf '%s' "${response#* }" | json "d['userId']")" \
                 "$(printf '%s' "${response#* }" | json "d['token']")"
}

register_building() {  # $1 admin token, $2 name -> prints the building id
  local response
  response="$(post /api/v1/buildings "{\"name\":\"$2\",\"address\":\"Av. Arequipa 100\",\"floors\":10,\"constructionYear\":2018,\"units\":40}" "$1")"
  [ "${response%% *}" = 201 ] || { fail "POST /api/v1/buildings answered ${response%% *}"; return; }
  printf '%s' "${response#* }" | json "d['id']"
}

register_device() {  # $1 user token, $2 device token, $3 platform -> prints the status
  post /api/v1/device-tokens "{\"token\":\"$2\",\"platform\":\"$3\"}" "$1" | cut -d' ' -f1
}

publish_risk() {  # $1 building, $2 risk index id, $3 level: the JSON Seismic Correlation publishes
  local payload="{\"buildingId\":\"$1\",\"riskIndexId\":\"$2\",\"seismicEventId\":\"$(python -c 'import uuid; print(uuid.uuid4())')\",\"riskLevel\":\"$3\",\"calculatedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}"
  local request
  request="$(python -c "import json,sys; print(json.dumps({'properties': {'content_type': 'application/json'}, 'routing_key': 'seismic-correlation.event.correlated', 'payload': sys.argv[1], 'payload_encoding': 'string'}))" "$payload")"
  curl -s -u rumi:rumi -H "Content-Type: application/json" -X POST \
       "$RABBITMQ_API/api/exchanges/%2F/rumi.seismic-correlation.events/publish" -d "$request" | json "d['routed']"
}

device_owner() {  # $1 token -> prints the user id that holds it in Notification
  sql notificationsdb "SELECT user_id FROM alert_devices WHERE token = '$1'"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services are up; Notification must use the fake push provider"
# shellcheck disable=SC2086
wait_started $SERVICES
check "PUSH_PROVIDER of Notification is empty (fake)" "" \
      "$(docker compose exec -T rumi-notification-service printenv PUSH_PROVIDER | tr -d '\r')"
check "RabbitMQ management API" 200 "$(curl -s -o /dev/null -w '%{http_code}' -u rumi:rumi "$RABBITMQ_API/api/overview")"

step "2. R registers a browser before joining (nothing to publish yet), then joins the building of A"
read -r ADMIN TOKEN_A <<<"$(sign_up_and_in /api/v1/authentication/sign-up "$ADMIN_EMAIL" "Administradora A")"
read -r OTHER TOKEN_B <<<"$(sign_up_and_in /api/v1/authentication/sign-up "$OTHER_EMAIL" "Administrador B")"
read -r RESIDENT TOKEN_R <<<"$(sign_up_and_in /api/v1/authentication/resident-sign-up "$RESIDENT_EMAIL" "Residente R")"
check "R registers a browser" 201 "$(register_device "$TOKEN_R" "$BROWSER_TOKEN" WEB)"
check "no contact published for R without a building" 0 \
      "$(sql iamdb "SELECT count(*) FROM outbox_events WHERE event_type = 'AlertContactChanged' AND aggregate_id = '$RESIDENT'")"
BUILDING="$(register_building "$TOKEN_A" "Torre Push $RUN")"
register_building "$TOKEN_B" "Torre Vecina Push $RUN" > /dev/null  # B needs a building to get its contact published
response="$(post /api/v1/invitations "{\"buildingId\":\"$BUILDING\",\"occupancy\":\"OWNER\"}" "$TOKEN_A")"
INVITATION="$(printf '%s' "${response#* }" | json "d['token']")"
check "R accepts the invitation" 200 "$(post /api/v1/invitations/accept "{\"token\":\"$INVITATION\"}" "$TOKEN_R" | cut -d' ' -f1)"
check "the browser of R reaches Notification when R joins" "$RESIDENT" \
      "$(wait_for "$RESIDENT" "device_owner $BROWSER_TOKEN")"

step "3. R registers a phone; refreshing it publishes nothing new"
check "R registers a phone" 201 "$(register_device "$TOKEN_R" "$PHONE_TOKEN" ANDROID)"
check "Notification holds 2 devices of R" 2 \
      "$(wait_for 2 "sql notificationsdb \"SELECT count(*) FROM alert_devices WHERE user_id = '$RESIDENT'\"")"
EVENTS_BEFORE="$(sql iamdb "SELECT count(*) FROM outbox_events WHERE event_type = 'AlertContactChanged' AND aggregate_id = '$RESIDENT'")"
check "R refreshes the phone" 200 "$(register_device "$TOKEN_R" "$PHONE_TOKEN" ANDROID)"
check "the refresh published no event" "$EVENTS_BEFORE" \
      "$(sql iamdb "SELECT count(*) FROM outbox_events WHERE event_type = 'AlertContactChanged' AND aggregate_id = '$RESIDENT'")"

step "4. A CRITICAL risk event: one push per device of R, one email per member"
RISK_INDEX="$(python -c 'import uuid; print(uuid.uuid4())')"
check "the risk event is routed" True "$(publish_risk "$BUILDING" "$RISK_INDEX" CRITICAL)"
ALERT="$(wait_for 1 "sql notificationsdb \"SELECT count(*) FROM alerts WHERE risk_index_id = '$RISK_INDEX'\"" >/dev/null; sql notificationsdb "SELECT id FROM alerts WHERE risk_index_id = '$RISK_INDEX'")"
check "2 push dispatches SENT, one per device" 2 \
      "$(wait_for 2 "sql notificationsdb \"SELECT count(DISTINCT device_id) FROM alert_dispatches WHERE alert_id = '$ALERT' AND channel = 'PUSH' AND status = 'SENT'\"")"
check "2 email dispatches SENT (A and R)" 2 \
      "$(wait_for 2 "sql notificationsdb \"SELECT count(*) FROM alert_dispatches WHERE alert_id = '$ALERT' AND channel = 'EMAIL' AND status = 'SENT'\"")"
check "every push left less than 3 s after the alert (QA-01, own dispatcher)" t \
      "$(sql notificationsdb "SELECT max(d.sent_at - a.created_at) < interval '3 seconds' FROM alert_dispatches d JOIN alerts a ON a.id = d.alert_id WHERE d.alert_id = '$ALERT' AND d.channel = 'PUSH'")"
check "alert_dispatches holds no token column" 0 \
      "$(sql notificationsdb "SELECT count(*) FROM information_schema.columns WHERE table_name = 'alert_dispatches' AND column_name LIKE '%token%'")"
NOTIFICATION_LOG="$(docker compose logs rumi-notification-service 2>/dev/null)"
check "the fake provider took the push of the browser" yes \
      "$(printf '%s' "$NOTIFICATION_LOG" | grep -q "Fake push alert:$ALERT:$RESIDENT:.* to device …AAAAAA" && echo yes || echo no)"
check "the fake provider took the push of the phone" yes \
      "$(printf '%s' "$NOTIFICATION_LOG" | grep -q "Fake push alert:$ALERT:$RESIDENT:.* to device …BBBBBB" && echo yes || echo no)"

step "5. A redelivered risk event and a MEDIUM alert push nothing"
check "the same risk event again is routed" True "$(publish_risk "$BUILDING" "$RISK_INDEX" CRITICAL)"
MEDIUM_INDEX="$(python -c 'import uuid; print(uuid.uuid4())')"
check "a MEDIUM risk event is routed" True "$(publish_risk "$BUILDING" "$MEDIUM_INDEX" MEDIUM)"
check "the MEDIUM alert is raised" 1 "$(wait_for 1 "sql notificationsdb \"SELECT count(*) FROM alerts WHERE risk_index_id = '$MEDIUM_INDEX'\"")"
sleep 3
check "still 2 pushes for the CRITICAL alert" 2 \
      "$(sql notificationsdb "SELECT count(*) FROM alert_dispatches WHERE alert_id = '$ALERT' AND channel = 'PUSH'")"
check "no dispatch for the MEDIUM alert" 0 \
      "$(sql notificationsdb "SELECT count(*) FROM alert_dispatches d JOIN alerts a ON a.id = d.alert_id WHERE a.risk_index_id = '$MEDIUM_INDEX'")"

step "6. The phone changes account: the token moves to B in Notification too"
check "B registers the phone of R" 200 "$(register_device "$TOKEN_B" "$PHONE_TOKEN" ANDROID)"
check "Notification gives the phone to B" "$OTHER" "$(wait_for "$OTHER" "device_owner $PHONE_TOKEN")"
check "R keeps only its browser" 1 \
      "$(wait_for 1 "sql notificationsdb \"SELECT count(*) FROM alert_devices WHERE user_id = '$RESIDENT'\"")"

step "7. Tokens never reach the logs"
IAM_LOG="$(docker compose logs rumi-iam-service 2>/dev/null)"
NOTIFICATION_LOG="$(docker compose logs rumi-notification-service 2>/dev/null)"
for token in "$BROWSER_TOKEN" "$PHONE_TOKEN"; do
  check "IAM log without the token ${token: -6}" no "$(printf '%s' "$IAM_LOG" | grep -qF -- "$token" && echo yes || echo no)"
  check "Notification log without the token ${token: -6}" no \
        "$(printf '%s' "$NOTIFICATION_LOG" | grep -qF -- "$token" && echo yes || echo no)"
done
check "Notification log without the addresses" no \
      "$(printf '%s' "$NOTIFICATION_LOG" | grep -qF -e "$ADMIN_EMAIL" -e "$RESIDENT_EMAIL" -e "$OTHER_EMAIL" && echo yes || echo no)"

printf '\n%s\n' "$([ "$FAILURES" = 0 ] && echo 'ALL CHECKS PASSED' || echo "$FAILURES CHECK(S) FAILED")"
exit "$FAILURES"
