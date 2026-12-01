#!/usr/bin/env bash
# End-to-end check through the API gateway of the earthquakes reported by the IGP (T8, US13):
#   Seismic reads the IGP every IGP_POLL_INTERVAL and stores each report once (by IGP code)
#   -> residents and administrators read GET /api/v1/seismic-events/recent and /latest from Seismic's database.
# Also checks: the limit, that residents also read the history of /seismic-events (F1), that a second sync does not
# duplicate events, and (optionally) that the dashboards keep the stored events when the IGP is down (QA-05).
#
# Usage (from anywhere; deploy/.env must hold JWT_SECRET):
#   bash deploy/scripts/e2e-seismic-recent.sh
#       with IGP_PROVIDER=fake (the saved answer of the IGP) it also checks the exact events; with the default
#       arcgis it checks the shape and the order of whatever the IGP reports.
#   DEGRADE_CHECK=1 bash deploy/scripts/e2e-seismic-recent.sh
#       also recreates rumi-seismic-service with IGP_FAKE_FAIL=true and back: ONLY in a test project, e.g.
#       COMPOSE_PROJECT_NAME=rumi-t8 IGP_PROVIDER=fake IGP_POLL_INTERVAL=5s IGP_STALE_AFTER=15s docker compose up -d
# Optional: BASE (default http://localhost:8080), SERVICES (services to wait for), COMPOSE_PROJECT_NAME.
# Needs: docker compose, curl, python (only to read JSON). Exit code = number of failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

BASE="${BASE:-http://localhost:8080}"
PASSWORD="Sismo-Seguro-2026"
RUN="$(date +%s)"
SERVICES="${SERVICES:-rumi-api-gateway rumi-iam-service rumi-seismic-service}"
PROVIDER="${IGP_PROVIDER:-arcgis}"
FAILURES=0

step()  { printf '\n=== %s\n' "$*"; }
pass()  { printf '  PASS  %s\n' "$*"; }
fail()  { printf '  FAIL  %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1 ($3)"; else fail "$1: expected $2, got $3"; fi; }
json()  { python -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }
sql()   { docker compose exec -T postgres psql -U rumi -d seismiceventsdb -tAc "$1" | tr -d '\r'; }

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

# GET; prints "<status> <body>"
get() {  # $1 path, $2 token (optional)
  local auth=()
  [ -n "${2:-}" ] && auth=(-H "Authorization: Bearer $2")
  curl -s -o "$BODY" -w '%{http_code}' "$BASE$1" "${auth[@]}"
  printf ' '; cat "$BODY"
}

sign_up_and_in() {  # $1 sign-up path, $2 email, $3 full name -> prints the token
  local response
  response="$(curl -s -o "$BODY" -w '%{http_code}' -X POST "$BASE$1" -H "Content-Type: application/json" \
      -d "{\"email\":\"$2\",\"password\":\"$PASSWORD\",\"fullName\":\"$3\"}")"
  [ "$response" = 201 ] || { fail "sign-up $2 answered $response"; return; }
  response="$(curl -s -o "$BODY" -w '%{http_code}' -X POST "$BASE/api/v1/authentication/sign-in" \
      -H "Content-Type: application/json" -d "{\"email\":\"$2\",\"password\":\"$PASSWORD\"}")"
  [ "$response" = 200 ] || { fail "sign-in $2 answered $response"; return; }
  json "d['token']" < "$BODY"
}

wait_synced_after() {  # $1 instant (epoch seconds, may be empty) -> prints last_success_at as epoch seconds
  local synced=""
  for _ in $(seq 1 90); do
    synced="$(sql "SELECT floor(extract(epoch FROM last_success_at)) FROM feed_sync_status WHERE feed = 'IGP-CENSIS'")"
    if [ -n "$synced" ] && { [ -z "${1:-}" ] || [ "$synced" -gt "$1" ]; }; then break; fi
    synced=""; sleep 1
  done
  printf '%s' "$synced"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services are up and Seismic has read the IGP (provider: $PROVIDER)"
# shellcheck disable=SC2086
wait_started $SERVICES
FIRST_SYNC="$(wait_synced_after "")"
check "Seismic synchronized with the IGP" yes "$([ -n "$FIRST_SYNC" ] && echo yes || echo no)"

step "2. An administrator and a resident (the resident has no building yet)"
TOKEN_A="$(sign_up_and_in /api/v1/authentication/sign-up "seis.admin.$RUN@rumi.dev" "Administrador Sismos")"
TOKEN_R="$(sign_up_and_in /api/v1/authentication/resident-sign-up "seis.res.$RUN@rumi.dev" "Residente Sismos")"

step "3. Both read the recent earthquakes from Seismic's database"
response="$(get /api/v1/seismic-events/recent "$TOKEN_R")"
check "R: GET /seismic-events/recent" 200 "${response%% *}"
recent="${response#* }"
check "feed" IGP-CENSIS "$(printf '%s' "$recent" | json "d['feed']")"
check "not stale right after a sync" False "$(printf '%s' "$recent" | json "d['stale']")"
check "lastSyncAt is set" yes "$(printf '%s' "$recent" | json "'yes' if d['lastSyncAt'] else 'no'")"
check "no notice field (the frontend shows it, translated)" False "$(printf '%s' "$recent" | json "'notice' in d")"
check "events newest first" True \
      "$(printf '%s' "$recent" | json "[e['occurredAt'] for e in d['events']] == sorted([e['occurredAt'] for e in d['events']], reverse=True)")"
check "every event carries its IGP code" True "$(printf '%s' "$recent" | json "all(e['igpCode'] for e in d['events'])")"
if [ "$PROVIDER" = fake ]; then
  check "20 events of the saved answer" 20 "$(printf '%s' "$recent" | json "len(d['events'])")"
  check "the latest is 2026-838" "2026-838 4.5 M III Pimentel" \
        "$(printf '%s' "$recent" | json "' '.join([d['events'][0]['igpCode'], str(d['events'][0]['magnitude']['value']), d['events'][0]['magnitude']['scale'], d['events'][0]['intensity']])")"
else
  check "at least one event" True "$(printf '%s' "$recent" | json "len(d['events']) >= 1")"
fi
check "A: GET /seismic-events/recent" 200 "$(get /api/v1/seismic-events/recent "$TOKEN_A" | cut -d' ' -f1)"
check "limit=5 gives 5 events" 5 "$(get '/api/v1/seismic-events/recent?limit=5' "$TOKEN_R" | cut -d' ' -f2- | json "len(d['events'])")"
check "limit=0 is rejected" 400 "$(get '/api/v1/seismic-events/recent?limit=0' "$TOKEN_R" | cut -d' ' -f1)"
check "limit=51 is rejected" 400 "$(get '/api/v1/seismic-events/recent?limit=51' "$TOKEN_R" | cut -d' ' -f1)"
response="$(get /api/v1/seismic-events/latest "$TOKEN_R")"
check "R: GET /seismic-events/latest" 200 "${response%% *}"
check "latest = first recent event" "$(printf '%s' "$recent" | json "d['events'][0]['igpCode']")" \
      "$(printf '%s' "${response#* }" | json "d['igpCode']")"
check "without token: 401" 401 "$(get /api/v1/seismic-events/recent | cut -d' ' -f1)"
check "R reads the history of /seismic-events (F1)" 200 "$(get /api/v1/seismic-events "$TOKEN_R" | cut -d' ' -f1)"
check "A reads the history of /seismic-events" 200 "$(get /api/v1/seismic-events "$TOKEN_A" | cut -d' ' -f1)"

step "4. The next syncs do not duplicate the stored events"
STORED="$(sql "SELECT count(*) FROM seismic_events WHERE igp_code IS NOT NULL")"
NEXT_SYNC="$(wait_synced_after "$FIRST_SYNC")"
check "another sync happened" yes "$([ -n "$NEXT_SYNC" ] && echo yes || echo no)"
if [ "$PROVIDER" = fake ]; then
  check "still the same stored events" "$STORED" "$(sql "SELECT count(*) FROM seismic_events WHERE igp_code IS NOT NULL")"
fi
check "one row per IGP code" 0 "$(sql "SELECT count(*) - count(DISTINCT igp_code) FROM seismic_events WHERE igp_code IS NOT NULL")"

if [ -n "${DEGRADE_CHECK:-}" ]; then
  step "5. The IGP goes down: the dashboards keep the stored events and say they are stale (QA-05)"
  [ "$PROVIDER" = fake ] || { fail "DEGRADE_CHECK needs IGP_PROVIDER=fake exported"; exit "$FAILURES"; }
  STALE_WAIT="${STALE_WAIT_SECONDS:-20}"
  IGP_FAKE_FAIL=true docker compose up -d rumi-seismic-service >/dev/null 2>&1
  sleep 5; wait_started rumi-seismic-service
  for _ in $(seq 1 60); do
    failures="$(sql "SELECT consecutive_failures FROM feed_sync_status WHERE feed = 'IGP-CENSIS'")"
    [ "${failures:-0}" -ge 1 ] && break; sleep 1
  done
  check "the failed syncs are counted" yes "$([ "${failures:-0}" -ge 1 ] && echo yes || echo no)"
  sleep "$STALE_WAIT"
  response="$(get /api/v1/seismic-events/recent "$TOKEN_R")"
  check "R: /recent still answers" 200 "${response%% *}"
  check "the stored events are still there" "$STORED" "$(printf '%s' "${response#* }" | json "len(d['events'])")"
  check "stale after IGP_STALE_AFTER" True "$(printf '%s' "${response#* }" | json "d['stale']")"
  check "lastSyncAt is still the last success" yes \
        "$(printf '%s' "${response#* }" | json "'yes' if d['lastSyncAt'] else 'no'")"
  check "R: /latest still answers" 200 "$(get /api/v1/seismic-events/latest "$TOKEN_R" | cut -d' ' -f1)"

  IGP_FAKE_FAIL=false docker compose up -d rumi-seismic-service >/dev/null 2>&1
  sleep 5; wait_started rumi-seismic-service
  BEFORE="$(date +%s)"
  RECOVERED="$(wait_synced_after "$BEFORE")"
  check "the IGP is back: a new successful sync" yes "$([ -n "$RECOVERED" ] && echo yes || echo no)"
  check "not stale anymore" False "$(get /api/v1/seismic-events/recent "$TOKEN_R" | cut -d' ' -f2- | json "d['stale']")"
fi

printf '\n%s\n' "$([ "$FAILURES" = 0 ] && echo 'ALL CHECKS PASSED' || echo "$FAILURES CHECK(S) FAILED")"
exit "$FAILURES"
