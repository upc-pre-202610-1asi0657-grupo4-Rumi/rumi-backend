#!/usr/bin/env bash
# Loads the demo data of Rumi through the API gateway, the same way a user would (no dev profile, no SQL):
#   - the platform: the PLATFORM_ADMIN of the bootstrap and one PLATFORM_SUPPORT account (activated by its email);
#   - two buildings in Lima, each with its administrator, 5 active sensors (FLOOR-1..FLOOR-5) with thresholds,
#     4 residents (invitation + resident-sign-up); residente.miraflores@rumi.pe has an alert phone and consent;
#   - one resident without a building (residente.nuevo@rumi.pe), to show joining with an invitation live;
#   - a subscription per building: active with PAYMENTS_PROVIDER=fake, pending payment with mercadopago (it is paid
#     live in the demo with the test card APRO);
#   - sensor readings (SensorReadingRecorded) and two alerts per building: one CRITICAL left open, one HIGH resolved;
#   - 2 safety checklists answered by residents, 1 inspection with findings and 2 damage reports (one reviewed).
# The earthquakes come from the real feed of the IGP: this script does not create any.
#
# Idempotent: what already exists (a user that signs in, a building with the same name, a sensor of the same zone,
# a subscription, alerts, checklists, inspections, reports) is skipped, so it can run again after a partial run.
#
# The accounts are the ones of the demo panel of the frontend: keep them in step with it.
#
# Usage (from rumi-backend/deploy, with the stack up and the bootstrap on with admin@rumi.pe / RumiDemo2026!):
#   bash scripts/seed-demo.sh
# Variables (all optional):
#   BASE_URL                 gateway (default http://localhost:8080; in the cloud https://api-44-218-72-244.sslip.io)
#   RABBITMQ_API             management API of RabbitMQ (default http://127.0.0.1:15672, user rumi)
#   MAILPIT                  Mailpit API, to activate the support account (default http://127.0.0.1:8025)
#   PAYMENTS_PROVIDER        fake (default) | mercadopago: must match the one of rumi-billing-service
#   PLATFORM_ADMIN_EMAIL     the bootstrap PLATFORM_ADMIN (default admin@rumi.pe); the script does not create it
#   PLATFORM_ADMIN_PASSWORD  its password (default DEMO_PASSWORD)
#   DEMO_PASSWORD            public password of the demo users (default RumiDemo2026!). Never a real secret.
# Needs: curl and python (only to read JSON and draw the photos). Exit code = number of steps that failed.
set -uo pipefail

BASE_URL="${BASE_URL:-http://localhost:8080}"
RABBITMQ_API="${RABBITMQ_API:-http://127.0.0.1:15672}"
MAILPIT="${MAILPIT:-http://127.0.0.1:8025}"
PAYMENTS_PROVIDER="${PAYMENTS_PROVIDER:-fake}"
DEMO_PASSWORD="${DEMO_PASSWORD:-RumiDemo2026!}"
PLATFORM_ADMIN_EMAIL="${PLATFORM_ADMIN_EMAIL:-admin@rumi.pe}"
PLATFORM_ADMIN_PASSWORD="${PLATFORM_ADMIN_PASSWORD:-$DEMO_PASSWORD}"
SUPPORT_EMAIL="soporte@rumi.pe"
WORK="$(mktemp -d)"
BODY="$WORK/body"
trap 'rm -rf "$WORK"' EXIT
# Functions also run inside $( ... ), so failures and credentials go to files, not to variables.
FAILED="$WORK/failed"
CREDENTIALS="$WORK/credentials"
: > "$FAILED"
: > "$CREDENTIALS"

step() { printf '\n=== %s\n' "$*"; }
info() { printf '  %s\n' "$*" >&2; }
fail() { printf '  FAIL  %s\n' "$*" >&2; printf '%s\n' "$*" >> "$FAILED"; }
json() { python -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }
uuid() { python -c 'import uuid; print(uuid.uuid4())'; }
now()  { date -u +%Y-%m-%dT%H:%M:%SZ; }

call() {  # $1 method, $2 path, $3 token (may be empty), $4 body (optional) -> prints "<status> <body>"
  local args=(-s -o "$BODY" -w '%{http_code}' -X "$1" "$BASE_URL$2")
  [ -n "$3" ] && args+=(-H "Authorization: Bearer $3")
  # The body goes through a file: on Windows, curl gets its arguments in the ANSI code page and the accents of the
  # names would not be UTF-8.
  if [ -n "${4:-}" ]; then
    printf '%s' "$4" > "$WORK/request"
    args+=(-H "Content-Type: application/json" --data-binary "@$WORK/request")
  fi
  curl "${args[@]}"
  printf ' '; cat "$BODY"
}

body_of() {  # $1 method, $2 path, $3 token, $4 python expression over d -> prints it ('' when the call fails)
  local response
  response="$(call "$1" "$2" "$3")"
  [ "${response%% *}" = 200 ] || { printf ''; return; }
  printf '%s' "${response#* }" | json "$4"
}

sign_in() {  # $1 email, $2 password -> prints "<userId> <token>" (empty when it fails)
  local response
  response="$(call POST /api/v1/authentication/sign-in '' "{\"email\":\"$1\",\"password\":\"$2\"}")"
  [ "${response%% *}" = 200 ] || return
  printf '%s %s' "$(printf '%s' "${response#* }" | json "d['userId']")" \
                 "$(printf '%s' "${response#* }" | json "d['token']")"
}

user() {  # $1 sign-up path, $2 email, $3 full name, $4 role label -> prints "<userId> <token>"; signs up if needed
  local signed status
  signed="$(sign_in "$2" "$DEMO_PASSWORD")"
  if [ -z "$signed" ]; then
    status="$(call POST "$1" '' "{\"email\":\"$2\",\"password\":\"$DEMO_PASSWORD\",\"fullName\":\"$3\"}" | cut -d' ' -f1)"
    [ "$status" = 201 ] || { fail "sign-up of $2 answered $status"; return; }
    signed="$(sign_in "$2" "$DEMO_PASSWORD")"
    info "created $4 $2"
  else
    info "exists  $4 $2"
  fi
  printf '%s|%s|%s|%s\n' "$4" "$3" "$2" "$DEMO_PASSWORD" >> "$CREDENTIALS"
  printf '%s' "$signed"
}

token_with_building() {  # $1 token, $2 building -> a reissued token whose buildingIds carry the building
  local response
  for _ in $(seq 1 60); do
    response="$(call POST /api/v1/users/me/token "$1" '{}')"
    if [ "${response%% *}" = 200 ] && printf '%s' "${response#* }" | json "d['buildingIds']" | grep -q "$2"; then
      printf '%s' "${response#* }" | json "d['token']"; return
    fi
    sleep 0.5
  done
  fail "the token never carried building $2"; printf '%s' "$1"
}

building() {  # $1 admin token, $2 name, $3 address, $4 floors, $5 year, $6 units -> prints the building id
  local id response
  id="$(body_of GET /api/v1/buildings "$1" "next((b['id'] for b in d if b['name'] == '''$2'''), '')")"
  if [ -n "$id" ]; then info "exists  building $2"; printf '%s' "$id"; return; fi
  response="$(call POST /api/v1/buildings "$1" "{\"name\":\"$2\",\"address\":\"$3\",\"floors\":$4,\"constructionYear\":$5,\"units\":$6}")"
  [ "${response%% *}" = 201 ] || { fail "POST /buildings $2 answered ${response%% *}"; return; }
  info "created building $2"
  printf '%s' "${response#* }" | json "d['id']"
}

sensors() {  # $1 admin token, $2 building: 5 active sensors FLOOR-1..FLOOR-5 with thresholds
  local zone type id existing
  existing="$(body_of GET "/api/v1/buildings/$2/sensors" "$1" "' '.join(s['zone'] + '=' + s['id'] for s in d)")"
  for floor in 1 2 3 4 5; do
    zone="FLOOR-$floor"
    if [ $((floor % 2)) = 1 ]; then type=ACCELEROMETER; else type=INCLINOMETER; fi
    id="$(printf '%s' "$existing" | tr ' ' '\n' | sed -n "s/^$zone=//p")"
    if [ -z "$id" ]; then
      id="$(call POST "/api/v1/buildings/$2/sensors" "$1" "{\"zone\":\"$zone\",\"type\":\"$type\"}" | cut -d' ' -f2- | json "d['id']")"
      [ -n "$id" ] || { fail "sensor $zone"; continue; }
    fi
    call PATCH "/api/v1/sensors/$id/status" "$1" '{"status":"ACTIVE"}' > /dev/null
    [ "$(call PUT "/api/v1/thresholds/$id" "$1" "{\"buildingId\":\"$2\",\"warningValue\":0.05,\"criticalValue\":0.10}" | cut -d' ' -f1)" = 200 ] \
      || fail "threshold of $zone"
  done
  info "5 active sensors with thresholds (warning 0.05 g, critical 0.10 g)"
}

resident() {  # $1 admin token, $2 building, $3 email, $4 name, $5 occupancy -> prints the token of the resident
  local signed token invitation
  signed="$(user /api/v1/authentication/resident-sign-up "$3" "$4" "RESIDENT")"
  token="${signed#* }"
  [ -n "$token" ] || return
  if ! call POST /api/v1/users/me/token "$token" '{}' | cut -d' ' -f2- | json "d['buildingIds']" | grep -q "$2"; then
    invitation="$(call POST /api/v1/invitations "$1" "{\"buildingId\":\"$2\",\"occupancy\":\"$5\"}" | cut -d' ' -f2- | json "d['token']")"
    [ "$(call POST /api/v1/invitations/accept "$token" "{\"token\":\"$invitation\"}" | cut -d' ' -f1)" = 200 ] \
      || fail "$3 could not accept the invitation"
  fi
  token_with_building "$token" "$2"
}

resident_of() {  # $1 admin token, $2 building, $3 "email|name|occupancy" -> prints the token of the resident
  local email="${3%%|*}" rest="${3#*|}"
  resident "$1" "$2" "$email" "${rest%%|*}" "${rest#*|}"
}

subscription() {  # $1 admin token, $2 building
  local current id payment
  current="$(body_of GET "/api/v1/subscriptions?buildingId=$2" "$1" "next((s['status'] for s in d if s['status'] in ('ACTIVE', 'PENDING_PAYMENT')), '')")"
  if [ -n "$current" ] && { [ "$current" = ACTIVE ] || [ "$PAYMENTS_PROVIDER" != fake ]; }; then
    info "exists  subscription $current"; return
  fi
  if [ -z "$current" ]; then
    id="$(call POST /api/v1/subscriptions "$1" "{\"buildingId\":\"$2\",\"planCode\":\"MONTHLY\"}" | cut -d' ' -f2- | json "d['id']")"
    [ -n "$id" ] || { fail "POST /subscriptions"; return; }
  else
    id="$(body_of GET "/api/v1/subscriptions?buildingId=$2" "$1" "next(s['id'] for s in d if s['status'] == 'PENDING_PAYMENT')")"
  fi
  if [ "$PAYMENTS_PROVIDER" != fake ]; then
    info "created subscription MONTHLY pending payment (pay it live with Mercado Pago, test card APRO)"; return
  fi
  # The fake checkout returns straight away with a payment id that the confirmation accepts as approved.
  payment="$(call POST "/api/v1/subscriptions/$id/checkout" "$1" '{}' | cut -d' ' -f2- | json "d['checkoutUrl']" \
             | python -c "import sys,urllib.parse as u; print(u.parse_qs(u.urlparse(sys.stdin.read().strip()).query)['payment_id'][0])")"
  [ "$(call POST "/api/v1/subscriptions/$id/checkout/confirm" "$1" "{\"paymentId\":\"$payment\"}" | cut -d' ' -f1)" = 200 ] \
    || { fail "the fake payment was not confirmed"; return; }
  info "created subscription MONTHLY active (fake payment)"
}

publish() {  # $1 exchange, $2 routing key, $3 JSON payload -> prints True when a queue got it
  local body
  body="$(python -c "import json,sys; print(json.dumps({'properties': {'content_type': 'application/json'}, 'routing_key': sys.argv[1], 'payload': sys.argv[2], 'payload_encoding': 'string'}))" "$2" "$3")"
  curl -s -u rumi:rumi -H "Content-Type: application/json" -X POST \
       "$RABBITMQ_API/api/exchanges/%2F/$1/publish" -d "$body" | json "d.get('routed', False)"
}

alerts() {  # $1 admin token, $2 building, $3 seismic event id: readings, a CRITICAL alert open and a HIGH one resolved
  local count sensors_list risk level alert value
  count="$(body_of GET "/api/v1/alerts?buildingId=$2" "$1" "len(d)")"
  if [ -n "$count" ] && [ "$count" -gt 0 ]; then info "exists  $count alert(s)"; return; fi
  # Readings as Structural Monitoring publishes them (Seismic keeps them for the correlation); the last one of FLOOR-3
  # is over the critical threshold (0.10 g).
  sensors_list="$(body_of GET "/api/v1/buildings/$2/sensors" "$1" "' '.join(s['zone'] + '=' + s['id'] for s in d)")"
  for entry in $sensors_list; do
    for value in 0.012 0.018 0.021; do
      [ "${entry%%=*}" = FLOOR-3 ] && [ "$value" = 0.021 ] && value=0.124
      [ "$(publish rumi.structural-monitoring.events structural-monitoring.sensor-reading.recorded \
           "{\"eventId\":\"$(uuid)\",\"sensorId\":\"${entry#*=}\",\"buildingId\":\"$2\",\"zone\":\"${entry%%=*}\",\"recordedAt\":\"$(now)\",\"value\":$value}")" = True ] \
        || { fail "the reading of ${entry%%=*} was not routed"; break 2; }
    done
  done
  info "published 15 readings (one of FLOOR-3 over the critical threshold)"
  # The alerts come from the risk events of Seismic Correlation, as in the alert e2e suites.
  for level in HIGH CRITICAL; do
    risk="$(uuid)"
    [ "$(publish rumi.seismic-correlation.events seismic-correlation.event.correlated \
         "{\"buildingId\":\"$2\",\"riskIndexId\":\"$risk\",\"seismicEventId\":\"$3\",\"riskLevel\":\"$level\",\"calculatedAt\":\"$(now)\"}")" = True ] \
      || { fail "the $level risk event was not routed"; continue; }
    alert=""
    for _ in $(seq 1 60); do
      alert="$(body_of GET "/api/v1/alerts?buildingId=$2" "$1" "next((a['id'] for a in d if a['riskIndexId'] == '$risk'), '')")"
      [ -n "$alert" ] && break; sleep 0.5
    done
    [ -n "$alert" ] || { fail "no $level alert was raised"; continue; }
    if [ "$level" = HIGH ]; then
      call PATCH "/api/v1/alerts/$alert/acknowledge" "$1" > /dev/null
      [ "$(call PATCH "/api/v1/alerts/$alert/resolve" "$1" | cut -d' ' -f1)" = 200 ] || fail "the HIGH alert was not resolved"
    fi
  done
  info "created alerts: HIGH resolved, CRITICAL open"
}

checklists() {  # $1 admin token, $2 building, $3.. tokens of the residents who answer
  local admin="$1" building_id="$2" count template template_id answers n=0
  shift 2
  count="$(body_of GET "/api/v1/checklists/responses?buildingId=$building_id" "$admin" "len(d)")"
  if [ -n "$count" ] && [ "$count" -ge 2 ]; then info "exists  $count checklist answer(s)"; return; fi
  template="$(call GET /api/v1/checklists/templates/current "$admin" | cut -d' ' -f2-)"
  template_id="$(printf '%s' "$template" | json "d['id']")"
  for token in "$@"; do
    n=$((n + 1))
    # The first resident checked every item; the second one is still missing the last two.
    answers="$(printf '%s' "$template" | json "__import__('json').dumps([{'itemId': i['id'], 'checked': $n == 1 or k < len(d['items']) - 2} for k, i in enumerate(d['items'])])")"
    [ "$(call POST /api/v1/checklists/responses "$token" "{\"templateId\":\"$template_id\",\"buildingId\":\"$building_id\",\"answers\":$answers}" | cut -d' ' -f1)" = 201 ] \
      || fail "checklist answer $n"
  done
  info "created 2 checklist answers"
}

photo() {  # $1 token, $2 building, $3 purpose, $4 shade (0-255) -> uploads a PNG and prints its photoUrl
  local file="$WORK/photo-$4.png" response upload size
  python - "$file" "$4" <<'PY'
import struct, sys, zlib
path, shade, width, height = sys.argv[1], int(sys.argv[2]), 320, 240
rows = []
for y in range(height):
    row = bytearray([0])
    for x in range(width):
        crack = abs((x - 60) * 0.55 + 40 - y) < 2.5 or abs((x - 180) * -0.4 + 150 - y) < 1.5
        value = 45 if crack else shade - (x + y) // 12
        row += bytes([value, value, max(value - 8, 0)])
    rows.append(bytes(row))
def chunk(kind, data):
    return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)
png = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0)) \
    + chunk(b'IDAT', zlib.compress(b''.join(rows), 9)) + chunk(b'IEND', b'')
open(path, 'wb').write(png)
PY
  size="$(wc -c < "$file" | tr -d ' ')"
  response="$(call POST /api/v1/uploads/presigned "$1" "{\"buildingId\":\"$2\",\"purpose\":\"$3\",\"contentType\":\"image/png\",\"sizeBytes\":$size}")"
  [ "${response%% *}" = 200 ] || [ "${response%% *}" = 201 ] || { fail "presigned URL answered ${response%% *}"; return; }
  upload="$(printf '%s' "${response#* }" | json "d['uploadUrl']")"
  [ "$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H 'Content-Type: image/png' --data-binary "@$file" "$upload")" = 200 ] \
    || { fail "the photo upload failed (is the storage reachable from here?)"; return; }
  printf '%s' "${response#* }" | json "d['photoUrl']"
}

maintenance() {  # $1 admin token, $2 building, $3 token of a resident, $4 token of another resident
  local count inspection report url
  count="$(body_of GET "/api/v1/inspections?buildingId=$2" "$1" "len(d)")"
  if [ -n "$count" ] && [ "$count" -gt 0 ]; then
    info "exists  $count inspection(s)"
  else
    inspection="$(call POST /api/v1/inspections "$1" "{\"buildingId\":\"$2\",\"engineerName\":\"Ing. Carla Mendoza Ríos (CIP 98765)\",\"scheduledDate\":\"$(date -u +%Y-%m-%d)\"}" | cut -d' ' -f2- | json "d['id']")"
    [ -n "$inspection" ] || { fail "POST /inspections"; return; }
    call PATCH "/api/v1/inspections/$inspection/start" "$1" > /dev/null
    url="$(photo "$1" "$2" INSPECTION_FINDING 200)"
    [ -n "$url" ] && call POST "/api/v1/inspections/$inspection/findings" "$1" "{\"notes\":\"Fisura diagonal de 2 mm en la placa del piso 3, junto a la escalera\",\"severity\":\"MEDIUM\",\"photoUrl\":\"$url\",\"photoTakenAt\":\"$(now)\"}" > /dev/null
    url="$(photo "$1" "$2" INSPECTION_FINDING 170)"
    [ -n "$url" ] && call POST "/api/v1/inspections/$inspection/findings" "$1" "{\"notes\":\"Desprendimiento de tarrajeo en la junta de dilatación del sótano\",\"severity\":\"LOW\",\"photoUrl\":\"$url\",\"photoTakenAt\":\"$(now)\"}" > /dev/null
    [ "$(call PATCH "/api/v1/inspections/$inspection/complete" "$1" | cut -d' ' -f1)" = 200 ] || fail "the inspection was not completed"
    info "created inspection with 2 findings, completed"
  fi
  count="$(body_of GET "/api/v1/damage-reports/board?buildingId=$2" "$1" "sum(len(g['reports']) for z in d['zones'] for g in z['groups'])")"
  if [ -n "$count" ] && [ "$count" -gt 0 ]; then info "exists  $count damage report(s)"; return; fi
  url="$(photo "$3" "$2" DAMAGE_REPORT 215)"
  report="$(call POST /api/v1/damage-reports "$3" "{\"buildingId\":\"$2\",\"description\":\"Grieta en el muro del pasillo, apareció después del último sismo\",\"zone\":\"FLOOR-2\",\"photoUrl\":\"$url\",\"photoTakenAt\":\"$(now)\"}" | cut -d' ' -f2- | json "d['id']")"
  [ -n "$report" ] || { fail "the first damage report"; return; }
  [ "$(call PATCH "/api/v1/damage-reports/$report/review" "$1" '{"severity":"MEDIUM","status":"UNDER_REVIEW"}' | cut -d' ' -f1)" = 200 ] \
    || fail "the review of the damage report"
  url="$(photo "$4" "$2" DAMAGE_REPORT 190)"
  [ "$(call POST /api/v1/damage-reports "$4" "{\"buildingId\":\"$2\",\"description\":\"Puerta del departamento se traba al cerrar\",\"zone\":\"FLOOR-4\",\"photoUrl\":\"$url\",\"photoTakenAt\":\"$(now)\"}" | cut -d' ' -f1)" = 201 ] \
    || fail "the second damage report"
  info "created 2 damage reports (one under review)"
}

seed_building() {  # $1 admin email, $2 admin name, $3 building name, $4 address, $5 floors, $6 year, $7 units,
                   # $8 alert phone of the first resident (empty for none); then 4 "email|name|occupancy"
  local signed admin building_id residents r1 r2 r3 r4
  step "Building $3"
  signed="$(user /api/v1/authentication/sign-up "$1" "$2" "ADMINISTRATOR")"
  admin="${signed#* }"
  [ -n "$admin" ] || return
  building_id="$(building "$admin" "$3" "$4" "$5" "$6" "$7")"
  [ -n "$building_id" ] || return
  admin="$(token_with_building "$admin" "$building_id")"
  sensors "$admin" "$building_id"
  if [ -z "$SEISMIC_EVENT" ]; then
    SEISMIC_EVENT="$(body_of GET "/api/v1/seismic-events/recent?limit=1" "$admin" "d['events'][0]['id'] if d['events'] else ''")"
    if [ -n "$SEISMIC_EVENT" ]; then
      info "the alerts point to the latest IGP report $(body_of GET "/api/v1/seismic-events/recent?limit=1" "$admin" "d['events'][0].get('code') or d['events'][0]['id']")"
    else
      SEISMIC_EVENT="$(uuid)"
      info "no IGP report stored yet: the alerts carry a placeholder event id"
    fi
  fi
  residents=("${@:9}")
  r1="$(resident_of "$admin" "$building_id" "${residents[0]}")"
  r2="$(resident_of "$admin" "$building_id" "${residents[1]}")"
  r3="$(resident_of "$admin" "$building_id" "${residents[2]}")"
  r4="$(resident_of "$admin" "$building_id" "${residents[3]}")"
  info "4 residents in the building"
  if [ -n "$8" ]; then
    [ "$(call PUT /api/v1/users/me/alert-phone "$r1" "{\"phone\":\"$8\",\"smsConsent\":true,\"consentVersion\":\"sms-emergencia-v1\"}" | cut -d' ' -f1)" = 200 ] \
      || fail "the alert phone of the first resident"
    info "alert phone with consent for ${residents[0]%%|*}"
  fi
  subscription "$admin" "$building_id"
  alerts "$admin" "$building_id" "$SEISMIC_EVENT"
  checklists "$admin" "$building_id" "$r2" "$r3"
  maintenance "$admin" "$building_id" "$r3" "$r4"
}

# ---------------------------------------------------------------------------------------------------------
step "Gateway $BASE_URL"
[ "$(curl -s -o /dev/null -w '%{http_code}' "$BASE_URL/api/v1/buildings")" = 401 ] \
  || { printf '  the gateway does not answer at %s\n' "$BASE_URL"; exit 1; }
[ "$(curl -s -o /dev/null -w '%{http_code}' -u rumi:rumi "$RABBITMQ_API/api/overview")" = 200 ] \
  || fail "the RabbitMQ management API does not answer at $RABBITMQ_API (readings and alerts will fail)"

step "Platform of Rumi"
read -r _ PA_TOKEN <<<"$(sign_in "$PLATFORM_ADMIN_EMAIL" "$PLATFORM_ADMIN_PASSWORD")"
if [ -z "${PA_TOKEN:-}" ]; then
  fail "the PLATFORM_ADMIN cannot sign in (is PLATFORM_BOOTSTRAP_ENABLED=true with the same credentials?)"
else
  info "exists  PLATFORM_ADMIN $PLATFORM_ADMIN_EMAIL"
  # The real password of the bootstrap is a secret of .env: it is shown only when it is the public demo one.
  if [ "$PLATFORM_ADMIN_PASSWORD" = "$DEMO_PASSWORD" ]; then shown="$DEMO_PASSWORD"; else shown="(PLATFORM_ADMIN_PASSWORD)"; fi
  printf '%s\n' "PLATFORM_ADMIN|Admin Rumi|$PLATFORM_ADMIN_EMAIL|$shown" >> "$CREDENTIALS"
  if [ -n "$(sign_in "$SUPPORT_EMAIL" "$DEMO_PASSWORD")" ]; then
    info "exists  PLATFORM_SUPPORT $SUPPORT_EMAIL"
  else
    support="$(body_of GET /api/v1/platform/support-accounts "$PA_TOKEN" "next((a['id'] for a in d if a['email'] == '$SUPPORT_EMAIL'), '')")"
    reason="Cuenta de soporte para la demostración del curso (seed-demo.sh)"
    if [ -z "$support" ]; then
      expiry="$(python -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=60)).strftime("%Y-%m-%dT%H:%M:%SZ"))')"
      response="$(call POST /api/v1/platform/support-accounts "$PA_TOKEN" "{\"email\":\"$SUPPORT_EMAIL\",\"fullName\":\"Soporte Rumi Demo\",\"accessExpiresAt\":\"$expiry\",\"reason\":\"$reason\"}")"
      [ "${response%% *}" = 201 ] || fail "POST /platform/support-accounts answered ${response%% *}"
    else
      call POST "/api/v1/platform/users/$support/activation" "$PA_TOKEN" "{\"reason\":\"$reason\"}" > /dev/null
    fi
    # The activation link arrives by email (Mailpit locally): the script sets the demo password with it.
    link=""
    for _ in $(seq 1 60); do
      id="$(curl -s --get "$MAILPIT/api/v1/search" --data-urlencode "query=to:\"$SUPPORT_EMAIL\"" 2>/dev/null \
            | json "d['messages'][0]['ID'] if d.get('messages') else ''" 2>/dev/null)"
      [ -n "$id" ] && link="$(curl -s "$MAILPIT/api/v1/message/$id" | json "__import__('re').search(r'#token=([A-Za-z0-9_-]+)', d['Text']).group(1)")"
      [ -n "$link" ] && break; sleep 0.5
    done
    if [ -n "$link" ] && [ "$(call POST /api/v1/authentication/reset-password '' "{\"token\":\"$link\",\"newPassword\":\"$DEMO_PASSWORD\"}" | cut -d' ' -f1)" = 204 ]; then
      info "created PLATFORM_SUPPORT $SUPPORT_EMAIL (activated)"
    else
      fail "the support account could not be activated (no activation email in $MAILPIT)"
    fi
  fi
  printf '%s\n' "PLATFORM_SUPPORT|Soporte Rumi Demo|$SUPPORT_EMAIL|$DEMO_PASSWORD" >> "$CREDENTIALS"
fi

# The alerts point to the latest earthquake reported by the IGP (real feed), read in the first building.
SEISMIC_EVENT=""

seed_building "admin.miraflores@rumi.pe" "María Torres Quispe" "Torre Miraflores" \
  "Av. José Larco 812, Miraflores, Lima" 15 2016 60 "+51900000101" \
  "residente.miraflores@rumi.pe|Lucía Fernández Paredes|OWNER" \
  "residente.miraflores.2@rumi.pe|Diego Huamán Cárdenas|TENANT" \
  "residente.miraflores.3@rumi.pe|Carmen Rojas Vílchez|OWNER" \
  "residente.miraflores.4@rumi.pe|Luis Paredes Soto|TENANT"
seed_building "admin.sanisidro@rumi.pe" "Jorge Ramírez Salazar" "Residencial San Isidro" \
  "Av. Javier Prado Oeste 1550, San Isidro, Lima" 12 2012 48 "" \
  "residente.sanisidro.1@rumi.pe|Ana Gutiérrez Flores|OWNER" \
  "residente.sanisidro.2@rumi.pe|Pedro Vargas Medina|OWNER" \
  "residente.sanisidro.3@rumi.pe|Rosa Mendoza Ccori|TENANT" \
  "residente.sanisidro.4@rumi.pe|Martín Chávez Lazo|TENANT"

step "Resident without a building"
# It signs up with no invitation; in the demo it joins a building live with an invitation of its administrator.
signed="$(user /api/v1/authentication/resident-sign-up "residente.nuevo@rumi.pe" "Valeria Núñez Ortiz" "RESIDENT")"
if [ -n "$signed" ]; then
  [ "$(call POST /api/v1/users/me/token "${signed#* }" '{}' | cut -d' ' -f2- | json "len(d['buildingIds'])")" = 0 ] \
    && info "residente.nuevo@rumi.pe has no building"
fi

step "Demo credentials (public demo data, not secrets)"
# Python pads by characters (printf pads by bytes, and the names have accents).
python - "$CREDENTIALS" <<'PY'
import sys
rows = [("Rol", "Nombre", "Correo", "Contraseña")]
rows += [tuple(line.rstrip("\n").split("|")) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
widths = [max(len(row[i]) for row in rows) for i in range(4)]
for n, row in enumerate(rows):
    sys.stdout.buffer.write(("  " + " | ".join(v.ljust(w) for v, w in zip(row, widths)) + "\n").encode("utf-8"))
    if n == 0:
        sys.stdout.buffer.write(("  " + "-+-".join("-" * w for w in widths) + "\n").encode("utf-8"))
PY
FAILURES="$(wc -l < "$FAILED" | tr -d ' ')"
printf '\n%s step(s) failed\n' "$FAILURES"
exit "$FAILURES"
