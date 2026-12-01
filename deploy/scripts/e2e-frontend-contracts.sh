#!/usr/bin/env bash
# End-to-end check of the contracts the frontend asked for (rumi-frontend docs/backend-gaps.md), batch F1, through the
# API gateway:
#   - GET /api/v1/subscriptions?buildingId= (Billing): the subscriptions of the building, newest first, for any of its
#     administrators; 401 without a token, 403 for a resident or the administrator of another building;
#   - GET /api/v1/checklists/responses?buildingId= (Safety): the checklists of the residents for the administrator only;
#   - PUT /api/v1/evacuation-plans/{buildingId} (Safety): a new version per edit, 409 with the current version when the
#     edit is stale (also for two saves at the same time), 403 for a resident or another building, 400 for bad data;
#   - GET /api/v1/seismic-events?from&to: the earthquake history for residents too.
# Prints a table: servicio | endpoint | quién | esperado | obtenido.
#
# Run it on its own stack:
#   FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake IGP_PROVIDER=fake \
#     COMPOSE_PROJECT_NAME=rumi-f1 docker compose up --build -d
#   COMPOSE_PROJECT_NAME=rumi-f1 bash scripts/e2e-frontend-contracts.sh
# Optional: BASE (default http://localhost:8080), SERVICES.
# Needs: docker compose, curl, python (only to read JSON). Exit code = number of failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
BODY2="$(mktemp)"
trap 'rm -f "$BODY" "$BODY2"' EXIT

BASE="${BASE:-http://localhost:8080}"
PASSWORD="Sismo-Seguro-2026"
RUN="$(date +%s)"
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-billing-service rumi-safety-service rumi-seismic-service}"
FAILURES=0
ROWS=()

step()  { printf '\n=== %s\n' "$*"; }
fail()  { printf '  FAIL  %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
json()  { python -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }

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

call() {  # $1 method, $2 path, $3 token (may be empty), $4 body (optional) -> prints "<status> <body>"
  local args=(-s -o "$BODY" -w '%{http_code}' -X "$1" "$BASE$2")
  [ -n "$3" ] && args+=(-H "Authorization: Bearer $3")
  [ -n "${4:-}" ] && args+=(-H "Content-Type: application/json" -d "$4")
  curl "${args[@]}"
  printf ' '; cat "$BODY"
}

record() {  # $1 service, $2 endpoint, $3 who, $4 expected, $5 got (line breaks become spaces, CRs go)
  local got
  got="$(printf '%s' "$5" | tr '\n' ' ' | tr -d '\r')"
  ROWS+=("$1|$2|$3|$4|$got")
  [ "$4" = "$got" ] || FAILURES=$((FAILURES + 1))
}

check() {  # $1 service, $2 endpoint, $3 who, $4 expected status, $5 method, $6 path, $7 token, $8 body (optional)
  record "$1" "$2" "$3" "$4" "$(call "$5" "$6" "$7" "${8:-}" | cut -d' ' -f1)"
}

body_of() {  # $1 method, $2 path, $3 token, $4 python expression on the JSON body, $5 body (optional)
  call "$1" "$2" "$3" "${5:-}" | cut -d' ' -f2- | json "$4"
}

sign_up_and_in() {  # $1 sign-up path, $2 email, $3 full name -> prints the token
  call POST "$1" '' "{\"email\":\"$2\",\"password\":\"$PASSWORD\",\"fullName\":\"$3\"}" > /dev/null
  call POST /api/v1/authentication/sign-in '' "{\"email\":\"$2\",\"password\":\"$PASSWORD\"}" | cut -d' ' -f2- \
    | json "d['token']"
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

new_building() {  # $1 token, $2 name -> prints the id
  call POST /api/v1/buildings "$1" "{\"name\":\"$2\",\"address\":\"Av. Arequipa 400\",\"floors\":6,\"constructionYear\":2015,\"units\":24}" \
    | cut -d' ' -f2- | json "d['id']"
}

plan() {  # $1 version, $2 route description -> a plan body
  printf '{"version":%s,"routes":[{"description":"%s","mapUrl":null}],"safePoints":[{"name":"Parque Kennedy","location":{"latitude":-12.1219,"longitude":-77.0297}}]}' "$1" "$2"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Two administrators with a building each, and a resident of A"
# shellcheck disable=SC2086
wait_started $SERVICES
TOKEN_A="$(sign_up_and_in /api/v1/authentication/sign-up "f1.a.$RUN@rumi.dev" "Admin A")"
TOKEN_B="$(sign_up_and_in /api/v1/authentication/sign-up "f1.b.$RUN@rumi.dev" "Admin B")"
TOKEN_R="$(sign_up_and_in /api/v1/authentication/resident-sign-up "f1.r.$RUN@rumi.dev" "Residente R")"
BUILDING_A="$(new_building "$TOKEN_A" "Torre F1 A $RUN")"
BUILDING_B="$(new_building "$TOKEN_B" "Torre F1 B $RUN")"
TOKEN_A="$(token_with_building "$TOKEN_A" "$BUILDING_A")"
TOKEN_B="$(token_with_building "$TOKEN_B" "$BUILDING_B")"
INVITATION="$(call POST /api/v1/invitations "$TOKEN_A" "{\"buildingId\":\"$BUILDING_A\",\"occupancy\":\"OWNER\"}" | cut -d' ' -f2- | json "d['token']")"
call POST /api/v1/invitations/accept "$TOKEN_R" "{\"token\":\"$INVITATION\"}" > /dev/null
TOKEN_R="$(token_with_building "$TOKEN_R" "$BUILDING_A")"

step "2. GET /api/v1/subscriptions?buildingId= (Billing)"
record billing "GET /subscriptions?A sin plan" "admin A" "200 0" \
       "$(call GET "/api/v1/subscriptions?buildingId=$BUILDING_A" "$TOKEN_A" | cut -d' ' -f1) $(body_of GET "/api/v1/subscriptions?buildingId=$BUILDING_A" "$TOKEN_A" "len(d)")"
SUBSCRIPTION="$(call POST /api/v1/subscriptions "$TOKEN_A" "{\"buildingId\":\"$BUILDING_A\",\"planCode\":\"MONTHLY\"}" | cut -d' ' -f2- | json "d['id']")"
PAYMENT_ID="$(call POST "/api/v1/subscriptions/$SUBSCRIPTION/checkout" "$TOKEN_A" '{}' | cut -d' ' -f2- | json "d['checkoutUrl']" | python -c "import sys,urllib.parse as u; print(u.parse_qs(u.urlparse(sys.stdin.read().strip()).query)['payment_id'][0])")"
call POST "/api/v1/subscriptions/$SUBSCRIPTION/checkout/confirm" "$TOKEN_A" "{\"paymentId\":\"$PAYMENT_ID\"}" > /dev/null
record billing "GET /subscriptions?A tras pagar (otra pestaña)" "admin A" "$SUBSCRIPTION ACTIVE MONTHLY" \
       "$(body_of GET "/api/v1/subscriptions?buildingId=$BUILDING_A" "$TOKEN_A" "d[0]['id'] + ' ' + d[0]['status'] + ' ' + d[0]['plan']['code']")"
check gateway "GET /subscriptions?A" "sin token" 401 GET "/api/v1/subscriptions?buildingId=$BUILDING_A" ""
check gateway "GET /subscriptions?A" "residente R" 403 GET "/api/v1/subscriptions?buildingId=$BUILDING_A" "$TOKEN_R"
check billing "GET /subscriptions?A" "admin B" 403 GET "/api/v1/subscriptions?buildingId=$BUILDING_A" "$TOKEN_B"
check billing "GET /subscriptions sin buildingId" "admin A" 400 GET /api/v1/subscriptions "$TOKEN_A"

step "3. GET /api/v1/checklists/responses?buildingId= (Safety)"
TEMPLATE="$(call GET /api/v1/checklists/templates/current "$TOKEN_R" | cut -d' ' -f2-)"
TEMPLATE_ID="$(printf '%s' "$TEMPLATE" | json "d['id']")"
ANSWERS="$(printf '%s' "$TEMPLATE" | json "__import__('json').dumps([{'itemId': i['id'], 'checked': n == 1} for n, i in enumerate(d['items'])])")"
check safety "POST /checklists/responses (control)" "residente R" 201 POST /api/v1/checklists/responses "$TOKEN_R" "{\"templateId\":\"$TEMPLATE_ID\",\"buildingId\":\"$BUILDING_A\",\"answers\":$ANSWERS}"
record safety "GET /checklists/responses?A" "admin A" "1 True" \
       "$(body_of GET "/api/v1/checklists/responses?buildingId=$BUILDING_A" "$TOKEN_A" "str(len(d)) + ' ' + str(len(d[0]['answers']) > 0)")"
check gateway "GET /checklists/responses?A" "sin token" 401 GET "/api/v1/checklists/responses?buildingId=$BUILDING_A" ""
check gateway "GET /checklists/responses?A" "residente R" 403 GET "/api/v1/checklists/responses?buildingId=$BUILDING_A" "$TOKEN_R"
check safety "GET /checklists/responses?A" "admin B" 403 GET "/api/v1/checklists/responses?buildingId=$BUILDING_A" "$TOKEN_B"
check safety "GET /checklists/responses?A&limit=500" "admin A" 400 GET "/api/v1/checklists/responses?buildingId=$BUILDING_A&limit=500" "$TOKEN_A"

step "4. PUT /api/v1/evacuation-plans/{buildingId} (Safety)"
check safety "GET /evacuation-plans?A sin plan" "residente R" 404 GET "/api/v1/evacuation-plans?buildingId=$BUILDING_A" "$TOKEN_R"
record safety "PUT /evacuation-plans/{A} versión 0" "admin A" "200 1" \
       "$(call PUT "/api/v1/evacuation-plans/$BUILDING_A" "$TOKEN_A" "$(plan 0 'Escalera norte')" | cut -d' ' -f1) $(body_of GET "/api/v1/evacuation-plans?buildingId=$BUILDING_A" "$TOKEN_R" "d['version']")"
record safety "PUT /evacuation-plans/{A} versión 0 otra vez" "admin A" "409 1" \
       "$(call PUT "/api/v1/evacuation-plans/$BUILDING_A" "$TOKEN_A" "$(plan 0 'Otra')" | cut -d' ' -f1) $(json "d['currentVersion']" < "$BODY")"
record safety "PUT /evacuation-plans/{A} versión 1" "admin A" "200 2 Escalera sur" \
       "$(call PUT "/api/v1/evacuation-plans/$BUILDING_A" "$TOKEN_A" "$(plan 1 'Escalera sur')" | cut -d' ' -f1) $(json "str(d['version']) + ' ' + d['routes'][0]['description']" < "$BODY")"
record safety "GET /evacuation-plans?A (la última)" "residente R" "2 Escalera sur" \
       "$(body_of GET "/api/v1/evacuation-plans?buildingId=$BUILDING_A" "$TOKEN_R" "str(d['version']) + ' ' + d['routes'][0]['description']")"
check gateway "PUT /evacuation-plans/{A}" "residente R" 403 PUT "/api/v1/evacuation-plans/$BUILDING_A" "$TOKEN_R" "$(plan 2 'R')"
check safety "PUT /evacuation-plans/{A}" "admin B" 403 PUT "/api/v1/evacuation-plans/$BUILDING_A" "$TOKEN_B" "$(plan 2 'B')"
check gateway "PUT /evacuation-plans/{A}" "sin token" 401 PUT "/api/v1/evacuation-plans/$BUILDING_A" "" "$(plan 2 'x')"
check safety "PUT /evacuation-plans/{A} mapa http" "admin A" 400 PUT "/api/v1/evacuation-plans/$BUILDING_A" "$TOKEN_A" '{"version":2,"routes":[{"description":"x","mapUrl":"http://rumi.pe/m.png"}],"safePoints":[{"name":"Parque"}]}'
# Two saves of version 2 at the same time: one wins, the other gets 409.
curl -s -o /dev/null -w '%{http_code}\n' -X PUT "$BASE/api/v1/evacuation-plans/$BUILDING_A" -H "Authorization: Bearer $TOKEN_A" -H "Content-Type: application/json" -d "$(plan 2 'Edicion uno')" > "$BODY" &
curl -s -o /dev/null -w '%{http_code}\n' -X PUT "$BASE/api/v1/evacuation-plans/$BUILDING_A" -H "Authorization: Bearer $TOKEN_A" -H "Content-Type: application/json" -d "$(plan 2 'Edicion dos')" > "$BODY2" &
wait
record safety "PUT versión 2 dos veces a la vez" "admin A" "200 409" "$(sort <(cat "$BODY" "$BODY2") | tr '\n' ' ' | sed 's/ $//')"
record safety "GET /evacuation-plans?A tras la carrera" "residente R" 3 \
       "$(body_of GET "/api/v1/evacuation-plans?buildingId=$BUILDING_A" "$TOKEN_R" "d['version']")"

step "5. GET /api/v1/seismic-events?from&to (history for residents)"
FROM="$(python -c "import datetime as d; print((d.datetime.now(d.timezone.utc) - d.timedelta(days=365)).strftime('%Y-%m-%dT%H:%M:%SZ'))")"
TO="$(python -c "import datetime as d; print(d.datetime.now(d.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))")"
record seismic "GET /seismic-events?from&to" "residente R" "200 True" \
       "$(call GET "/api/v1/seismic-events?from=$FROM&to=$TO" "$TOKEN_R" | cut -d' ' -f1) $(json "isinstance(d, list) and len(d) > 0" < "$BODY")"
check seismic "GET /seismic-events?from&to" "admin A" 200 GET "/api/v1/seismic-events?from=$FROM&to=$TO" "$TOKEN_A"
check gateway "GET /seismic-events" "sin token" 401 GET /api/v1/seismic-events ""
check gateway "GET /seismic-events/{id} (sigue solo admin)" "residente R" 403 GET "/api/v1/seismic-events/$(python -c 'import uuid; print(uuid.uuid4())')" "$TOKEN_R"

step "6. Result"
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
