#!/usr/bin/env bash
# End-to-end check of the alert emails (EmailSender task 2) through the API gateway, RabbitMQ and Mailpit:
#   a resident joins a building -> IAM publishes AlertContactChanged (outbox) -> Notification keeps the recipients
#   -> a CRITICAL risk event (published as Seismic Correlation does) raises an alert -> one email per member of the
#   building reaches Mailpit.
# Also checks: a member of another building gets nothing, a redelivered risk event and a MEDIUM alert send no
# email, alert_dispatches holds no address, neither IAM nor Notification logs the addresses, the dead letter queue
# keeps messages at most 7 days, and the QA-01 query works.
#
# Usage (deploy/.env must hold JWT_SECRET; the stack must use EMAIL_PROVIDER=smtp, the default):
#   bash deploy/scripts/e2e-alert-email.sh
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
ADMIN_EMAIL="alert.admin.$RUN@rumi.dev"
RESIDENT_EMAIL="alert.res.$RUN@rumi.dev"
OTHER_EMAIL="alert.other.$RUN@rumi.dev"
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

emails_to() {  # $1 address -> number of messages Mailpit holds for it
  curl -s --get "$MAILPIT/api/v1/search" --data-urlencode "query=to:\"$1\"" | json "d['messages_count']"
}

publish_risk() {  # $1 building, $2 risk index id, $3 level: the JSON Seismic Correlation publishes
  local payload="{\"buildingId\":\"$1\",\"riskIndexId\":\"$2\",\"seismicEventId\":\"$(python -c 'import uuid; print(uuid.uuid4())')\",\"riskLevel\":\"$3\",\"calculatedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}"
  local request
  request="$(python -c "import json,sys; print(json.dumps({'properties': {'content_type': 'application/json'}, 'routing_key': 'seismic-correlation.event.correlated', 'payload': sys.argv[1], 'payload_encoding': 'string'}))" "$payload")"
  curl -s -u rumi:rumi -H "Content-Type: application/json" -X POST \
       "$RABBITMQ_API/api/exchanges/%2F/rumi.seismic-correlation.events/publish" -d "$request" | json "d['routed']"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services, Mailpit and the RabbitMQ API are up"
# shellcheck disable=SC2086
wait_started $SERVICES
check "Mailpit API" 200 "$(curl -s -o /dev/null -w '%{http_code}' "$MAILPIT/api/v1/info")"
check "RabbitMQ management API" 200 "$(curl -s -o /dev/null -w '%{http_code}' -u rumi:rumi "$RABBITMQ_API/api/overview")"

step "2. Administrator A registers a building, resident R joins it; administrator B has another building"
read -r ADMIN TOKEN_A <<<"$(sign_up_and_in /api/v1/authentication/sign-up "$ADMIN_EMAIL" "Administradora A")"
read -r OTHER TOKEN_B <<<"$(sign_up_and_in /api/v1/authentication/sign-up "$OTHER_EMAIL" "Administrador B")"
read -r RESIDENT TOKEN_R <<<"$(sign_up_and_in /api/v1/authentication/resident-sign-up "$RESIDENT_EMAIL" "Residente R")"
BUILDING="$(register_building "$TOKEN_A" "Torre Alertas $RUN")"
OTHER_BUILDING="$(register_building "$TOKEN_B" "Torre Vecina $RUN")"
response="$(post /api/v1/invitations "{\"buildingId\":\"$BUILDING\",\"occupancy\":\"TENANT\"}" "$TOKEN_A")"
check "A invites R" 201 "${response%% *}"
INVITATION="$(printf '%s' "${response#* }" | json "d['token']")"
check "R accepts the invitation" 200 "$(post /api/v1/invitations/accept "{\"token\":\"$INVITATION\"}" "$TOKEN_R" | cut -d' ' -f1)"

step "3. IAM publishes AlertContactChanged and Notification keeps the recipients"
check "IAM published the contact of R (outbox)" t \
      "$(wait_for t "sql iamdb \"SELECT bool_and(published_at IS NOT NULL) FROM outbox_events WHERE event_type = 'AlertContactChanged' AND aggregate_id = '$RESIDENT'\"")"
check "recipients of the building: A and R" 2 \
      "$(wait_for 2 "sql notificationsdb \"SELECT count(*) FROM alert_recipients WHERE building_id = '$BUILDING' AND user_id IN ('$ADMIN', '$RESIDENT')\"")"
check "B is a recipient of its own building only" "$OTHER_BUILDING" \
      "$(wait_for "$OTHER_BUILDING" "sql notificationsdb \"SELECT string_agg(building_id::text, ',') FROM alert_recipients WHERE user_id = '$OTHER'\"")"

step "4. A CRITICAL risk event for the building: one email per member"
RISK_INDEX="$(python -c 'import uuid; print(uuid.uuid4())')"
check "the risk event is routed" True "$(publish_risk "$BUILDING" "$RISK_INDEX" CRITICAL)"
check "one email to A" 1 "$(wait_for 1 "emails_to $ADMIN_EMAIL")"
check "one email to R" 1 "$(wait_for 1 "emails_to $RESIDENT_EMAIL")"
ALERT="$(sql notificationsdb "SELECT id FROM alerts WHERE risk_index_id = '$RISK_INDEX'")"
ID="$(curl -s --get "$MAILPIT/api/v1/search" --data-urlencode "query=to:\"$RESIDENT_EMAIL\"" | json "d['messages'][0]['ID']")"
curl -s "$MAILPIT/api/v1/message/$ID" > "$BODY"
check "subject" "[Rumi] Alerta CRÍTICA: Anomalía estructural crítica tras un sismo" "$(json "d['Subject']" < "$BODY")"
check "sender" "no-reply@rumi.local" "$(json "d['From']['Address']" < "$BODY")"
check "SASPe notice in the text" True "$(json "'Rumi complementa al SASPe; no es una alerta oficial.' in d['Text']" < "$BODY")"
check "purpose of the email (Ley 29733)" True "$(json "'Tu correo se usa solo para enviarte' in d['Text']" < "$BODY")"
check "link to the alert" True "$(json "'http://localhost:4200/alerts/$ALERT' in d['Text'] and 'alerts/$ALERT' in d['HTML']" < "$BODY")"
check "HTML in Spanish" True "$(json "'<html lang=\"es\">' in d['HTML']" < "$BODY")"
check "the body does not repeat the address" False "$(json "'$RESIDENT_EMAIL' in d['Text'] or '$RESIDENT_EMAIL' in d['HTML']" < "$BODY")"
check "no email to B (another building)" 0 "$(emails_to "$OTHER_EMAIL")"

step "5. What Notification stores"
check "alert_dispatches: 2 SENT" "2" \
      "$(wait_for 2 "sql notificationsdb \"SELECT count(*) FROM alert_dispatches WHERE alert_id = '$ALERT' AND status = 'SENT' AND sent_at IS NOT NULL\"")"
check "alert_dispatches has no address column" 0 \
      "$(sql notificationsdb "SELECT count(*) FROM information_schema.columns WHERE table_name = 'alert_dispatches' AND column_name LIKE '%mail%'")"
check "QA-01 query (EMAIL, sent >= 2)" "EMAIL true" \
      "$(sql notificationsdb "SELECT d.channel || ' ' || (count(*) FILTER (WHERE d.status = 'SENT') >= 2)::text FROM alert_dispatches d JOIN alerts a ON a.id = d.alert_id WHERE d.channel = 'EMAIL' GROUP BY d.channel")"
check "QA-01 p95 in seconds is a number" yes \
      "$(sql notificationsdb "SELECT percentile_cont(0.95) WITHIN GROUP (ORDER BY extract(epoch FROM d.sent_at - a.created_at)) FROM alert_dispatches d JOIN alerts a ON a.id = d.alert_id WHERE d.status = 'SENT'" | grep -Eq '^[0-9.]+$' && echo yes || echo no)"

step "6. A redelivered risk event and a MEDIUM alert send no email"
check "the same risk event again is routed" True "$(publish_risk "$BUILDING" "$RISK_INDEX" CRITICAL)"
MEDIUM_INDEX="$(python -c 'import uuid; print(uuid.uuid4())')"
check "a MEDIUM risk event is routed" True "$(publish_risk "$BUILDING" "$MEDIUM_INDEX" MEDIUM)"
check "the MEDIUM alert is raised" 1 "$(wait_for 1 "sql notificationsdb \"SELECT count(*) FROM alerts WHERE risk_index_id = '$MEDIUM_INDEX'\"")"
sleep 3
check "still one alert for the CRITICAL risk index" 1 "$(sql notificationsdb "SELECT count(*) FROM alerts WHERE risk_index_id = '$RISK_INDEX'")"
check "the MEDIUM alert has no dispatch" 0 \
      "$(sql notificationsdb "SELECT count(*) FROM alert_dispatches d JOIN alerts a ON a.id = d.alert_id WHERE a.risk_index_id = '$MEDIUM_INDEX'")"
check "still one email to A" 1 "$(emails_to "$ADMIN_EMAIL")"
check "still one email to R" 1 "$(emails_to "$RESIDENT_EMAIL")"

step "7. Personal data: logs and dead letters"
IAM_LOG="$(docker compose logs rumi-iam-service 2>/dev/null)"
NOTIFICATION_LOG="$(docker compose logs rumi-notification-service 2>/dev/null)"
for address in "$ADMIN_EMAIL" "$RESIDENT_EMAIL" "$OTHER_EMAIL"; do
  check "IAM log without $address" no "$(printf '%s' "$IAM_LOG" | grep -qF -- "$address" && echo yes || echo no)"
  check "Notification log without $address" no "$(printf '%s' "$NOTIFICATION_LOG" | grep -qF -- "$address" && echo yes || echo no)"
done
check "the Notification log shows the masked address" yes \
      "$(printf '%s' "$NOTIFICATION_LOG" | grep -q "Alert $ALERT emailed to user .* (a\*\*\*@rumi.dev)" && echo yes || echo no)"
check "dead letter queue TTL: 7 days" 604800000 \
      "$(curl -s -u rumi:rumi "$RABBITMQ_API/api/queues/%2F/rumi.notification.alert-contact-changed.dlq" | json "d['arguments'].get('x-message-ttl')")"

printf '\n%s\n' "$([ "$FAILURES" = 0 ] && echo 'ALL CHECKS PASSED' || echo "$FAILURES CHECK(S) FAILED")"
exit "$FAILURES"
