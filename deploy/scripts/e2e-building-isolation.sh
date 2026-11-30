#!/usr/bin/env bash
# End-to-end check of the isolation between buildings (T11, QA-04) through the API gateway, in every service:
#   administrator A registers building A, administrator B registers building B, resident R joins building A. A and R
#   create data in building A (sensor, damage report, inspection, alert, threshold, subscription). Then B and R try
#   to read and change the data of the building that is not theirs, and every answer must follow the policy:
#     401  no token (or no identity);
#     403  the building of the request is not in the token, or the role may not do it;
#     404  a resource found by its id (sensor, report, inspection, alert, threshold, risk index, subscription)
#          belongs to another building: the same answer as a resource that does not exist.
#   A few rows check that the owner still gets its data (200), so that "everything fails" cannot pass.
# Prints a table: servicio | endpoint | quién | esperado | obtenido.
#
# Run it on its own stack, with the fake providers:
#   FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake \
#     COMPOSE_PROJECT_NAME=rumi-t11 docker compose up --build -d
#   COMPOSE_PROJECT_NAME=rumi-t11 bash scripts/e2e-building-isolation.sh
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
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-maintenance-service rumi-safety-service rumi-monitoring-service rumi-seismic-service rumi-notification-service rumi-billing-service}"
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
    [ "$value" = "$1" ] && break; sleep 0.5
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

check() {  # $1 service, $2 endpoint, $3 who, $4 expected status, $5 method, $6 path, $7 token, $8 body (optional)
  local got
  got="$(call "$5" "$6" "$7" "${8:-}" | cut -d' ' -f1)"
  ROWS+=("$1|$2|$3|$4|$got")
  [ "$got" = "$4" ] || FAILURES=$((FAILURES + 1))
}

sign_up_and_in() {  # $1 sign-up path, $2 email, $3 full name -> prints "<userId> <token>"
  local response
  response="$(call POST "$1" '' "{\"email\":\"$2\",\"password\":\"$PASSWORD\",\"fullName\":\"$3\"}")"
  [ "${response%% *}" = 201 ] || { fail "sign-up $2 answered ${response%% *}"; return; }
  response="$(call POST /api/v1/authentication/sign-in '' "{\"email\":\"$2\",\"password\":\"$PASSWORD\"}")"
  [ "${response%% *}" = 200 ] || { fail "sign-in $2 answered ${response%% *}"; return; }
  printf '%s %s' "$(printf '%s' "${response#* }" | json "d['userId']")" \
                 "$(printf '%s' "${response#* }" | json "d['token']")"
}

register_building() {  # $1 admin token, $2 name -> prints the building id
  local response
  response="$(call POST /api/v1/buildings "$1" "{\"name\":\"$2\",\"address\":\"Av. Arequipa 100\",\"floors\":10,\"constructionYear\":2018,\"units\":40}")"
  [ "${response%% *}" = 201 ] || { fail "POST /api/v1/buildings answered ${response%% *}"; return; }
  printf '%s' "${response#* }" | json "d['id']"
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

created_id() {  # $1 expected status, $2 method, $3 path, $4 token, $5 body -> prints the id of the created resource
  local response
  response="$(call "$2" "$3" "$4" "$5")"
  [ "${response%% *}" = "$1" ] || { fail "$2 $3 answered ${response%% *}: ${response#* }"; return; }
  printf '%s' "${response#* }" | json "d['id']"
}

publish_risk() {  # $1 building, $2 risk index id: a CRITICAL risk event as Seismic Correlation publishes it
  local payload body
  payload="{\"buildingId\":\"$1\",\"riskIndexId\":\"$2\",\"seismicEventId\":\"$(uuid)\",\"riskLevel\":\"CRITICAL\",\"calculatedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}"
  body="$(python -c "import json,sys; print(json.dumps({'properties': {'content_type': 'application/json'}, 'routing_key': 'seismic-correlation.event.correlated', 'payload': sys.argv[1], 'payload_encoding': 'string'}))" "$payload")"
  curl -s -u rumi:rumi -H "Content-Type: application/json" -X POST \
       "$RABBITMQ_API/api/exchanges/%2F/rumi.seismic-correlation.events/publish" -d "$body" | json "d['routed']"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until every service is up"
# shellcheck disable=SC2086
wait_started $SERVICES

step "2. A and B register a building each; R joins the building of A; everyone reissues its token"
read -r _ TOKEN_A <<<"$(sign_up_and_in /api/v1/authentication/sign-up "iso.admin.a.$RUN@rumi.dev" "Administradora A")"
read -r _ TOKEN_B <<<"$(sign_up_and_in /api/v1/authentication/sign-up "iso.admin.b.$RUN@rumi.dev" "Administrador B")"
read -r _ TOKEN_R <<<"$(sign_up_and_in /api/v1/authentication/resident-sign-up "iso.res.$RUN@rumi.dev" "Residente R")"
BUILDING_A="$(register_building "$TOKEN_A" "Torre A $RUN")"
BUILDING_B="$(register_building "$TOKEN_B" "Torre B $RUN")"
TOKEN_A="$(token_with_building "$TOKEN_A" "$BUILDING_A")"
TOKEN_B="$(token_with_building "$TOKEN_B" "$BUILDING_B")"
response="$(call POST /api/v1/invitations "$TOKEN_A" "{\"buildingId\":\"$BUILDING_A\",\"occupancy\":\"OWNER\"}")"
INVITATION="$(printf '%s' "${response#* }" | json "d['token']")"
[ "$(call POST /api/v1/invitations/accept "$TOKEN_R" "{\"token\":\"$INVITATION\"}" | cut -d' ' -f1)" = 200 ] \
  || fail "R could not accept the invitation"
TOKEN_R="$(token_with_building "$TOKEN_R" "$BUILDING_A")"
printf '  building A %s, building B %s\n' "$BUILDING_A" "$BUILDING_B"

step "3. Data of building A"
NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
NEXT_WEEK="$(python -c 'import datetime; print(datetime.date.today() + datetime.timedelta(days=7))')"
PHOTO="\"photoUrl\":\"https://storage.example.com/rumi/e2e.jpg\",\"photoTakenAt\":\"$NOW\""
SENSOR_A="$(created_id 201 POST "/api/v1/buildings/$BUILDING_A/sensors" "$TOKEN_A" '{"zone":"FLOOR-3-NORTH","type":"ACCELEROMETER"}')"
REPORT_A="$(created_id 201 POST /api/v1/damage-reports "$TOKEN_R" "{\"buildingId\":\"$BUILDING_A\",\"description\":\"Grieta en el muro\",\"zone\":\"FLOOR-2\",$PHOTO}")"
INSPECTION_A="$(created_id 201 POST /api/v1/inspections "$TOKEN_A" "{\"buildingId\":\"$BUILDING_A\",\"engineerName\":\"Ing. Carla Mendoza\",\"scheduledDate\":\"$NEXT_WEEK\"}")"
[ "$(call PUT "/api/v1/thresholds/$SENSOR_A" "$TOKEN_A" "{\"buildingId\":\"$BUILDING_A\",\"warningValue\":0.05,\"criticalValue\":0.10}" | cut -d' ' -f1)" = 200 ] \
  || fail "A could not configure the threshold of its sensor"
SUBSCRIPTION_A="$(created_id 201 POST /api/v1/subscriptions "$TOKEN_A" "{\"buildingId\":\"$BUILDING_A\",\"planCode\":\"MONTHLY\"}")"
RISK_INDEX="$(uuid)"
[ "$(publish_risk "$BUILDING_A" "$RISK_INDEX")" = True ] || fail "the risk event was not routed"
wait_for 1 "sql notificationsdb \"SELECT count(*) FROM alerts WHERE risk_index_id = '$RISK_INDEX'\"" > /dev/null
ALERT_A="$(sql notificationsdb "SELECT id FROM alerts WHERE risk_index_id = '$RISK_INDEX'")"
[ -n "$ALERT_A" ] || fail "no alert was raised for building A"
printf '  sensor %s, report %s, inspection %s, alert %s, subscription %s\n' \
       "$SENSOR_A" "$REPORT_A" "$INSPECTION_A" "$ALERT_A" "$SUBSCRIPTION_A"

step "4. B and R against the other building, in every service"
FINDING="{\"notes\":\"Fisura\",\"severity\":\"LOW\",$PHOTO}"
UNKNOWN="$(uuid)"

# Without a token: the gateway answers 401 on every service.
check gateway "GET /buildings/{A}" "sin token" 401 GET "/api/v1/buildings/$BUILDING_A" ""
check gateway "GET /damage-reports/board" "sin token" 401 GET "/api/v1/damage-reports/board?buildingId=$BUILDING_A" ""
check gateway "GET /evacuation-plans" "sin token" 401 GET "/api/v1/evacuation-plans?buildingId=$BUILDING_A" ""
check gateway "GET /readings/latest" "sin token" 401 GET "/api/v1/readings/latest?buildingId=$BUILDING_A" ""
check gateway "GET /buildings/{A}/risk-indexes/latest" "sin token" 401 GET "/api/v1/buildings/$BUILDING_A/risk-indexes/latest" ""
check gateway "GET /alerts/{alerta A}" "sin token" 401 GET "/api/v1/alerts/$ALERT_A" ""
check gateway "GET /subscriptions/{suscripción A}" "sin token" 401 GET "/api/v1/subscriptions/$SUBSCRIPTION_A" ""

# Building
LIST_B="$(call GET /api/v1/buildings "$TOKEN_B")"
ROWS+=("building|GET /buildings (lista)|admin B|200 sin A|${LIST_B%% *} $(printf '%s' "${LIST_B#* }" | grep -q "$BUILDING_A" && echo 'con A' || echo 'sin A')")
[ "${LIST_B%% *} $(printf '%s' "${LIST_B#* }" | grep -q "$BUILDING_A" && echo 'con A' || echo 'sin A')" = "200 sin A" ] || FAILURES=$((FAILURES + 1))
check building "GET /buildings/{A}" "admin B" 403 GET "/api/v1/buildings/$BUILDING_A" "$TOKEN_B"
check building "GET /buildings/{A}/sensors" "admin B" 403 GET "/api/v1/buildings/$BUILDING_A/sensors" "$TOKEN_B"
check building "POST /buildings/{A}/sensors" "admin B" 403 POST "/api/v1/buildings/$BUILDING_A/sensors" "$TOKEN_B" '{"zone":"X","type":"ACCELEROMETER"}'
check building "PATCH /sensors/{sensor A}/status" "admin B" 404 PATCH "/api/v1/sensors/$SENSOR_A/status" "$TOKEN_B" '{"status":"INACTIVE"}'
check building "POST /buildings/{A}/sensors" "residente R" 403 POST "/api/v1/buildings/$BUILDING_A/sensors" "$TOKEN_R" '{"zone":"X","type":"ACCELEROMETER"}'
check building "GET /buildings/{B}" "residente R" 403 GET "/api/v1/buildings/$BUILDING_B" "$TOKEN_R"
check building "GET /invitations?buildingId=A" "admin B" 403 GET "/api/v1/invitations?buildingId=$BUILDING_A" "$TOKEN_B"
check building "POST /invitations (A)" "admin B" 403 POST /api/v1/invitations "$TOKEN_B" "{\"buildingId\":\"$BUILDING_A\",\"occupancy\":\"OWNER\"}"
check building "GET /buildings/{A} (control)" "residente R" 200 GET "/api/v1/buildings/$BUILDING_A" "$TOKEN_R"

# Maintenance
check maintenance "GET /damage-reports/board?A" "admin B" 403 GET "/api/v1/damage-reports/board?buildingId=$BUILDING_A" "$TOKEN_B"
check maintenance "GET /damage-reports/board?A" "residente R" 403 GET "/api/v1/damage-reports/board?buildingId=$BUILDING_A" "$TOKEN_R"
check maintenance "PATCH /damage-reports/{reporte A}/review" "admin B" 404 PATCH "/api/v1/damage-reports/$REPORT_A/review" "$TOKEN_B" '{"severity":"LOW","status":"UNDER_REVIEW"}'
check maintenance "POST /damage-reports (A)" "admin B" 403 POST /api/v1/damage-reports "$TOKEN_B" "{\"buildingId\":\"$BUILDING_A\",\"description\":\"X\",\"zone\":\"Z\",$PHOTO}"
check maintenance "POST /damage-reports (B)" "residente R" 403 POST /api/v1/damage-reports "$TOKEN_R" "{\"buildingId\":\"$BUILDING_B\",\"description\":\"X\",\"zone\":\"Z\",$PHOTO}"
check maintenance "GET /inspections?A" "admin B" 403 GET "/api/v1/inspections?buildingId=$BUILDING_A" "$TOKEN_B"
check maintenance "GET /inspections?A" "residente R" 403 GET "/api/v1/inspections?buildingId=$BUILDING_A" "$TOKEN_R"
check maintenance "POST /inspections (A)" "admin B" 403 POST /api/v1/inspections "$TOKEN_B" "{\"buildingId\":\"$BUILDING_A\",\"engineerName\":\"X\",\"scheduledDate\":\"$NEXT_WEEK\"}"
check maintenance "PATCH /inspections/{inspección A}/start" "admin B" 404 PATCH "/api/v1/inspections/$INSPECTION_A/start" "$TOKEN_B"
check maintenance "POST /inspections/{inspección A}/findings" "admin B" 404 POST "/api/v1/inspections/$INSPECTION_A/findings" "$TOKEN_B" "$FINDING"
check maintenance "PATCH /inspections/{inspección A}/complete" "admin B" 404 PATCH "/api/v1/inspections/$INSPECTION_A/complete" "$TOKEN_B"
check maintenance "GET /damage-reports/board?A (control)" "admin A" 200 GET "/api/v1/damage-reports/board?buildingId=$BUILDING_A" "$TOKEN_A"

# Safety
check safety "GET /evacuation-plans?A" "admin B" 403 GET "/api/v1/evacuation-plans?buildingId=$BUILDING_A" "$TOKEN_B"
check safety "GET /evacuation-plans?B" "residente R" 403 GET "/api/v1/evacuation-plans?buildingId=$BUILDING_B" "$TOKEN_R"
check safety "POST /checklists/responses (B)" "residente R" 403 POST /api/v1/checklists/responses "$TOKEN_R" "{\"templateId\":\"$UNKNOWN\",\"buildingId\":\"$BUILDING_B\",\"answers\":[{\"itemId\":\"$UNKNOWN\",\"checked\":true}]}"

# Monitoring
check monitoring "GET /readings/latest?A" "admin B" 403 GET "/api/v1/readings/latest?buildingId=$BUILDING_A" "$TOKEN_B"
check monitoring "GET /readings/history?A" "admin B" 403 GET "/api/v1/readings/history?buildingId=$BUILDING_A&from=2026-01-01T00:00:00Z&to=$NOW" "$TOKEN_B"
check monitoring "GET /readings/latest?A" "residente R" 403 GET "/api/v1/readings/latest?buildingId=$BUILDING_A" "$TOKEN_R"
check monitoring "GET /readings/latest?A (control)" "admin A" 200 GET "/api/v1/readings/latest?buildingId=$BUILDING_A" "$TOKEN_A"

# Seismic
check seismic "GET /buildings/{A}/risk-indexes/latest" "admin B" 403 GET "/api/v1/buildings/$BUILDING_A/risk-indexes/latest" "$TOKEN_B"
check seismic "GET /buildings/{A}/risk-indexes/latest" "residente R" 403 GET "/api/v1/buildings/$BUILDING_A/risk-indexes/latest" "$TOKEN_R"
check seismic "GET /risk-indexes/{otro}/affected-zones" "admin B" 404 GET "/api/v1/risk-indexes/$RISK_INDEX/affected-zones" "$TOKEN_B"

# Notification
check notification "GET /alerts?buildingId=A" "admin B" 403 GET "/api/v1/alerts?buildingId=$BUILDING_A" "$TOKEN_B"
check notification "GET /alerts/{alerta A}" "admin B" 404 GET "/api/v1/alerts/$ALERT_A" "$TOKEN_B"
check notification "PATCH /alerts/{alerta A}/acknowledge" "admin B" 404 PATCH "/api/v1/alerts/$ALERT_A/acknowledge" "$TOKEN_B"
check notification "PATCH /alerts/{alerta A}/resolve" "admin B" 404 PATCH "/api/v1/alerts/$ALERT_A/resolve" "$TOKEN_B"
check notification "PATCH /alerts/{alerta A}/acknowledge" "residente R" 403 PATCH "/api/v1/alerts/$ALERT_A/acknowledge" "$TOKEN_R"
check notification "GET /thresholds?buildingId=A" "admin B" 403 GET "/api/v1/thresholds?buildingId=$BUILDING_A" "$TOKEN_B"
check notification "GET /thresholds/{sensor A}" "admin B" 404 GET "/api/v1/thresholds/$SENSOR_A" "$TOKEN_B"
check notification "PUT /thresholds/{sensor A} (como B)" "admin B" 404 PUT "/api/v1/thresholds/$SENSOR_A" "$TOKEN_B" "{\"buildingId\":\"$BUILDING_B\",\"warningValue\":0.5,\"criticalValue\":0.9}"
check notification "GET /alerts/{alerta A} (control)" "residente R" 200 GET "/api/v1/alerts/$ALERT_A" "$TOKEN_R"

# Billing
check billing "GET /subscriptions/{suscripción A}" "admin B" 404 GET "/api/v1/subscriptions/$SUBSCRIPTION_A" "$TOKEN_B"
check billing "GET /subscriptions/{suscripción A}/payments" "admin B" 404 GET "/api/v1/subscriptions/$SUBSCRIPTION_A/payments" "$TOKEN_B"
check billing "POST /subscriptions/{suscripción A}/checkout" "admin B" 404 POST "/api/v1/subscriptions/$SUBSCRIPTION_A/checkout" "$TOKEN_B"
check billing "POST /subscriptions (A)" "admin B" 403 POST /api/v1/subscriptions "$TOKEN_B" "{\"buildingId\":\"$BUILDING_A\",\"planCode\":\"MONTHLY\"}"
check billing "GET /subscriptions/{suscripción A}" "residente R" 403 GET "/api/v1/subscriptions/$SUBSCRIPTION_A" "$TOKEN_R"
check billing "GET /subscriptions/{suscripción A} (control)" "admin A" 200 GET "/api/v1/subscriptions/$SUBSCRIPTION_A" "$TOKEN_A"

step "5. Result"
# Python pads by characters (printf pads by bytes and misaligns the accents).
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
