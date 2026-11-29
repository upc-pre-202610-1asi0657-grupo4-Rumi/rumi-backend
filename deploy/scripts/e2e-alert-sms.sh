#!/usr/bin/env bash
# End-to-end check of the SMS of CRITICAL alerts through the API gateway and RabbitMQ, with the fake SMS provider
# (nothing is sent, nothing leaves the stack):
#   two residents give their phone with consent -> IAM publishes it in AlertContactChanged (outbox) -> Notification
#   keeps it -> a CRITICAL risk event raises an alert -> one SMS per member with a phone, up to the cap per alert.
# Also checks: no SMS without consent, the number is answered masked, a HIGH alert sends no SMS, a withdrawn consent
# deletes the number and stops its SMS, and neither IAM nor Notification logs the numbers.
#
# Run it with the fake SMS provider and a cap of 1 SMS per alert, whatever deploy/.env says:
#   SMS_PROVIDER=fake ALERT_SMS_MAX_PER_ALERT=1 COMPOSE_PROJECT_NAME=rumi-sms docker compose up --build -d
#   COMPOSE_PROJECT_NAME=rumi-sms bash scripts/e2e-alert-sms.sh
# Optional: BASE (default http://localhost:8080), RABBITMQ_API (default http://127.0.0.1:15672), SERVICES,
#           COMPOSE_PROJECT_NAME.
# Needs: docker compose, curl, python (only to read JSON). Exit code = number of failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

BASE="${BASE:-http://localhost:8080}"
RABBITMQ_API="${RABBITMQ_API:-http://127.0.0.1:15672}"
PASSWORD="Sismo-Seguro-2026"
RUN="$(date +%s)"
ADMIN_EMAIL="sms.admin.$RUN@rumi.dev"
FIRST_EMAIL="sms.res.a.$RUN@rumi.dev"
SECOND_EMAIL="sms.res.b.$RUN@rumi.dev"
FIRST_PHONE="+5190${RUN: -7}"
SECOND_PHONE="+5191${RUN: -7}"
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

request() {  # $1 method, $2 path, $3 body (may be empty), $4 token -> prints "<status> <body>"
  local data=()
  [ -n "$3" ] && data=(-H "Content-Type: application/json" -d "$3")
  curl -s -o "$BODY" -w '%{http_code}' -X "$1" "$BASE$2" -H "Authorization: Bearer $4" "${data[@]}"
  printf ' '; cat "$BODY"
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

join() {  # $1 admin token, $2 building, $3 resident token -> prints the status of the acceptance
  local response invitation
  response="$(post /api/v1/invitations "{\"buildingId\":\"$2\",\"occupancy\":\"OWNER\"}" "$1")"
  invitation="$(printf '%s' "${response#* }" | json "d['token']")"
  post /api/v1/invitations/accept "{\"token\":\"$invitation\"}" "$3" | cut -d' ' -f1
}

consent() {  # $1 token, $2 phone, $3 smsConsent -> prints "<status> <body>"
  request PUT /api/v1/users/me/alert-phone \
          "{\"phone\":\"$2\",\"smsConsent\":$3,\"consentVersion\":\"sms-emergencia-v1\"}" "$1"
}

publish_risk() {  # $1 building, $2 risk index id, $3 level: the JSON Seismic Correlation publishes
  local payload="{\"buildingId\":\"$1\",\"riskIndexId\":\"$2\",\"seismicEventId\":\"$(python -c 'import uuid; print(uuid.uuid4())')\",\"riskLevel\":\"$3\",\"calculatedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}"
  local body
  body="$(python -c "import json,sys; print(json.dumps({'properties': {'content_type': 'application/json'}, 'routing_key': 'seismic-correlation.event.correlated', 'payload': sys.argv[1], 'payload_encoding': 'string'}))" "$payload")"
  curl -s -u rumi:rumi -H "Content-Type: application/json" -X POST \
       "$RABBITMQ_API/api/exchanges/%2F/rumi.seismic-correlation.events/publish" -d "$body" | json "d['routed']"
}

raise() {  # $1 building, $2 level -> prints the id of the alert it raised
  local index
  index="$(python -c 'import uuid; print(uuid.uuid4())')"
  [ "$(publish_risk "$1" "$index" "$2")" = True ] || fail "the $2 risk event was not routed"
  wait_for 1 "sql notificationsdb \"SELECT count(*) FROM alerts WHERE risk_index_id = '$index'\"" > /dev/null
  sql notificationsdb "SELECT id FROM alerts WHERE risk_index_id = '$index'"
}

sms_of() {  # $1 alert, $2 status -> prints how many SMS dispatches of the alert have that status
  sql notificationsdb "SELECT count(*) FROM alert_dispatches WHERE alert_id = '$1' AND channel = 'SMS' AND status = '$2'"
}

phone_in_notification() {  # $1 user -> prints its phone in alert_recipients (empty when none)
  sql notificationsdb "SELECT coalesce(max(phone), '') FROM alert_recipients WHERE user_id = '$1'"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services are up; Notification must use the fake SMS provider and 1 SMS per alert"
# shellcheck disable=SC2086
wait_started $SERVICES
check "SMS_PROVIDER of Notification" fake \
      "$(docker compose exec -T rumi-notification-service printenv SMS_PROVIDER | tr -d '\r')"
check "ALERT_SMS_MAX_PER_ALERT of Notification" 1 \
      "$(docker compose exec -T rumi-notification-service printenv ALERT_SMS_MAX_PER_ALERT | tr -d '\r')"
check "RabbitMQ management API" 200 "$(curl -s -o /dev/null -w '%{http_code}' -u rumi:rumi "$RABBITMQ_API/api/overview")"

step "2. Two residents join the building of A"
read -r _ TOKEN_A <<<"$(sign_up_and_in /api/v1/authentication/sign-up "$ADMIN_EMAIL" "Administradora A")"
read -r FIRST TOKEN_1 <<<"$(sign_up_and_in /api/v1/authentication/resident-sign-up "$FIRST_EMAIL" "Residente Uno")"
read -r SECOND TOKEN_2 <<<"$(sign_up_and_in /api/v1/authentication/resident-sign-up "$SECOND_EMAIL" "Residente Dos")"
BUILDING="$(register_building "$TOKEN_A" "Torre SMS $RUN")"
check "resident 1 joins" 200 "$(join "$TOKEN_A" "$BUILDING" "$TOKEN_1")"
check "resident 2 joins" 200 "$(join "$TOKEN_A" "$BUILDING" "$TOKEN_2")"
check "both are recipients in Notification" 2 \
      "$(wait_for 2 "sql notificationsdb \"SELECT count(*) FROM alert_recipients WHERE building_id = '$BUILDING' AND user_id IN ('$FIRST', '$SECOND')\"")"

step "3. The alert phone needs consent and is answered masked"
check "without consent: 400" 400 "$(consent "$TOKEN_1" "$FIRST_PHONE" false | cut -d' ' -f1)"
check "a number that is not a Peruvian mobile: 400" 400 "$(consent "$TOKEN_1" "987654321" true | cut -d' ' -f1)"
check "no phone reached Notification" "" "$(phone_in_notification "$FIRST")"
response="$(consent "$TOKEN_1" "$FIRST_PHONE" true)"
check "resident 1 gives its phone with consent" 200 "${response%% *}"
check "the answer is masked" "+51******${FIRST_PHONE: -3}" "$(printf '%s' "${response#* }" | json "d['maskedPhone']")"
check "the answer does not carry the number" no "$(printf '%s' "$response" | grep -qF -- "$FIRST_PHONE" && echo yes || echo no)"
check "GET answers it masked" "+51******${FIRST_PHONE: -3}" \
      "$(request GET /api/v1/users/me/alert-phone '' "$TOKEN_1" | cut -d' ' -f2- | json "d['maskedPhone']")"
check "resident 2 gives its phone with consent" 200 "$(consent "$TOKEN_2" "$SECOND_PHONE" true | cut -d' ' -f1)"
check "the phone of resident 1 reaches Notification" "$FIRST_PHONE" \
      "$(wait_for "$FIRST_PHONE" "phone_in_notification $FIRST")"
check "the phone of resident 2 reaches Notification" "$SECOND_PHONE" \
      "$(wait_for "$SECOND_PHONE" "phone_in_notification $SECOND")"

step "4. A CRITICAL alert: one SMS per member with a phone, up to the cap of 1 per alert"
ALERT="$(raise "$BUILDING" CRITICAL)"
check "1 SMS SENT" 1 "$(wait_for 1 "sms_of $ALERT SENT")"
check "1 SMS SKIPPED by the cap per alert" 1 \
      "$(sql notificationsdb "SELECT count(*) FROM alert_dispatches WHERE alert_id = '$ALERT' AND channel = 'SMS' AND status = 'SKIPPED' AND last_error LIKE 'SMS_ALERT_CAP%'")"
check "no SMS for the administrator (no phone)" 2 \
      "$(sql notificationsdb "SELECT count(*) FROM alert_dispatches WHERE alert_id = '$ALERT' AND channel = 'SMS'")"
check "the message id of the fake provider is stored" fake-sms- \
      "$(sql notificationsdb "SELECT left(provider_message_id, 9) FROM alert_dispatches WHERE alert_id = '$ALERT' AND channel = 'SMS' AND status = 'SENT'")"
check "the emails still reach everyone (3 members)" 3 \
      "$(wait_for 3 "sql notificationsdb \"SELECT count(*) FROM alert_dispatches WHERE alert_id = '$ALERT' AND channel = 'EMAIL'\"")"
check "alert_dispatches holds no phone column" 0 \
      "$(sql notificationsdb "SELECT count(*) FROM information_schema.columns WHERE table_name = 'alert_dispatches' AND column_name LIKE '%phone%'")"
check "the fake provider logged the SMS with the masked number" yes \
      "$(docker compose logs rumi-notification-service 2>/dev/null | grep -q "Fake SMS alert:$ALERT:.*:sms to +51\*\*\*\*\*\*" && echo yes || echo no)"

step "5. A HIGH alert sends no SMS"
HIGH_ALERT="$(raise "$BUILDING" HIGH)"
check "the HIGH alert is emailed" 3 \
      "$(wait_for 3 "sql notificationsdb \"SELECT count(*) FROM alert_dispatches WHERE alert_id = '$HIGH_ALERT' AND channel = 'EMAIL'\"")"
check "no SMS for the HIGH alert" 0 \
      "$(sql notificationsdb "SELECT count(*) FROM alert_dispatches WHERE alert_id = '$HIGH_ALERT' AND channel = 'SMS'")"

step "6. Resident 1 withdraws its consent: its number is deleted and only resident 2 gets SMS"
check "DELETE answers 204" 204 "$(request DELETE /api/v1/users/me/alert-phone '' "$TOKEN_1" | cut -d' ' -f1)"
check "GET now answers 404" 404 "$(request GET /api/v1/users/me/alert-phone '' "$TOKEN_1" | cut -d' ' -f1)"
check "IAM deleted the number" 0 "$(sql iamdb "SELECT count(*) FROM user_alert_phones WHERE user_id = '$FIRST'")"
check "Notification deleted the number" "" "$(wait_for "" "phone_in_notification $FIRST")"
AFTER="$(raise "$BUILDING" CRITICAL)"
check "1 SMS SENT, to resident 2" "$SECOND" \
      "$(wait_for "$SECOND" "sql notificationsdb \"SELECT coalesce(max(user_id::text), '') FROM alert_dispatches WHERE alert_id = '$AFTER' AND channel = 'SMS' AND status = 'SENT'\"")"
check "no SMS dispatch for resident 1" 0 \
      "$(sql notificationsdb "SELECT count(*) FROM alert_dispatches WHERE alert_id = '$AFTER' AND channel = 'SMS' AND user_id = '$FIRST'")"

step "7. The numbers never reach the logs"
IAM_LOG="$(docker compose logs rumi-iam-service 2>/dev/null)"
NOTIFICATION_LOG="$(docker compose logs rumi-notification-service 2>/dev/null)"
for resident in 1 2; do
  phone="$([ "$resident" = 1 ] && echo "$FIRST_PHONE" || echo "$SECOND_PHONE")"
  check "IAM log without the number of resident $resident" no \
        "$(printf '%s' "$IAM_LOG" | grep -qF -- "$phone" && echo yes || echo no)"
  check "Notification log without the number of resident $resident" no \
        "$(printf '%s' "$NOTIFICATION_LOG" | grep -qF -- "$phone" && echo yes || echo no)"
done

printf '\n%s\n' "$([ "$FAILURES" = 0 ] && echo 'ALL CHECKS PASSED' || echo "$FAILURES CHECK(S) FAILED")"
exit "$FAILURES"
