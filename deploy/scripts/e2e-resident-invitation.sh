#!/usr/bin/env bash
# End-to-end check through the API gateway of the resident invitation flow (US06):
#   administrator invites (OWNER) -> resident signs up and accepts -> Building outbox -> RabbitMQ -> IAM link
#   -> the resident reissues its token and reads the alerts of the building.
# Also checks: accepting twice publishes once, a second resident gets 409, an administrator cannot accept,
# another administrator cannot invite, a resident cannot list invitations, and (optionally) expiry.
#
# Usage (from anywhere; deploy/.env must hold JWT_SECRET):
#   bash deploy/scripts/e2e-resident-invitation.sh
#   EXPIRY_WAIT_SECONDS=12 bash deploy/scripts/e2e-resident-invitation.sh
#       also checks that an expired invitation answers 410; start the stack with a short TTL for that, e.g.
#       INVITATION_TTL=PT10S docker compose up -d   (only in a test project: the default is P7D)
# Optional: BASE (default http://localhost:8080), SERVICES (services to wait for), COMPOSE_PROJECT_NAME.
# Needs: docker compose, curl, python (only to read JSON). Exit code = number of failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

BASE="${BASE:-http://localhost:8080}"
PASSWORD="Sismo-Seguro-2026"
RUN="$(date +%s)"
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-notification-service}"
FAILURES=0

step()  { printf '\n=== %s\n' "$*"; }
pass()  { printf '  PASS  %s\n' "$*"; }
fail()  { printf '  FAIL  %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1 ($3)"; else fail "$1: expected $2, got $3"; fi; }
json()  { python -c "import sys,json; d=json.load(sys.stdin); print(eval('d' + sys.argv[1]))" "$1"; }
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

# POST JSON; prints "<status> <body>"
post() {  # $1 path, $2 body, $3 token (optional)
  local auth=()
  [ -n "${3:-}" ] && auth=(-H "Authorization: Bearer $3")
  curl -s -o "$BODY" -w '%{http_code}' -X POST "$BASE$1" -H "Content-Type: application/json" "${auth[@]}" -d "$2"
  printf ' '; cat "$BODY"
}

get_status() {  # $1 path, $2 token (optional)
  local auth=()
  [ -n "${2:-}" ] && auth=(-H "Authorization: Bearer $2")
  curl -s -o /dev/null -w '%{http_code}' "$BASE$1" "${auth[@]}"
}

sign_up_and_in() {  # $1 sign-up path, $2 email, $3 full name -> prints "<userId> <token>"
  local response
  response="$(post "$1" "{\"email\":\"$2\",\"password\":\"$PASSWORD\",\"fullName\":\"$3\"}")"
  [ "${response%% *}" = 201 ] || { fail "sign-up $2 answered ${response%% *}"; return; }
  response="$(post /api/v1/authentication/sign-in "{\"email\":\"$2\",\"password\":\"$PASSWORD\"}")"
  [ "${response%% *}" = 200 ] || { fail "sign-in $2 answered ${response%% *}"; return; }
  printf '%s %s' "$(printf '%s' "${response#* }" | json "['userId']")" "$(printf '%s' "${response#* }" | json "['token']")"
}

invite() {  # $1 admin token, $2 building, $3 occupancy -> prints "<status> <body>"
  post /api/v1/invitations "{\"buildingId\":\"$2\",\"occupancy\":\"$3\"}" "$1"
}

accept() {  # $1 resident token, $2 invitation token -> prints status
  local response
  response="$(post /api/v1/invitations/accept "{\"token\":\"$2\"}" "$1")"
  printf '%s' "${response%% *}"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services are up"
# shellcheck disable=SC2086
wait_started $SERVICES
check "gateway health" 200 "$(get_status /api/v1/gateway/health)"

step "2. Administrators A and B, residents R and R2"
read -r ADMIN_A TOKEN_A <<<"$(sign_up_and_in /api/v1/authentication/sign-up "inv.admin.a.$RUN@rumi.dev" "Administrador A")"
read -r ADMIN_B TOKEN_B <<<"$(sign_up_and_in /api/v1/authentication/sign-up "inv.admin.b.$RUN@rumi.dev" "Administrador B")"
read -r RESIDENT TOKEN_R <<<"$(sign_up_and_in /api/v1/authentication/resident-sign-up "inv.res.$RUN@rumi.dev" "Residente R")"
read -r RESIDENT_2 TOKEN_R2 <<<"$(sign_up_and_in /api/v1/authentication/resident-sign-up "inv.res2.$RUN@rumi.dev" "Residente R2")"
check "R signed up as RESIDENT" RESIDENT "$(sql iamdb "SELECT role FROM users WHERE id = '$RESIDENT'")"

step "3. A registers a building and invites an OWNER"
response="$(post /api/v1/buildings "{\"name\":\"Torre Invitaciones $RUN\",\"address\":\"Av. Arequipa 100\",\"floors\":10,\"constructionYear\":2018,\"units\":40}" "$TOKEN_A")"
check "POST /api/v1/buildings by A" 201 "${response%% *}"
BUILDING="$(printf '%s' "${response#* }" | json "['id']")"
response="$(invite "$TOKEN_A" "$BUILDING" OWNER)"
check "A invites an OWNER" 201 "${response%% *}"
INVITATION_TOKEN="$(printf '%s' "${response#* }" | json "['token']")"
check "the link carries the token in the fragment" yes \
      "$(printf '%s' "${response#* }" | json "['invitationUrl']" | grep -q "#token=$INVITATION_TOKEN" && echo yes || echo no)"
check "only the SHA-256 of the token is stored" 1 \
      "$(sql buildingsdb "SELECT count(*) FROM resident_invitations WHERE token_hash = encode(sha256('$INVITATION_TOKEN'::bytea), 'hex')")"
check "the token is not stored in clear text" 0 \
      "$(sql buildingsdb "SELECT count(*) FROM resident_invitations WHERE token_hash = '$INVITATION_TOKEN'")"
check "B cannot invite to the building of A" 403 "$(invite "$TOKEN_B" "$BUILDING" TENANT | cut -d' ' -f1)"
check "R cannot list the invitations" 403 "$(get_status "/api/v1/invitations?buildingId=$BUILDING" "$TOKEN_R")"

step "4. R accepts; ResidentJoinedBuilding goes through the outbox and IAM links R"
check "A (administrator) cannot accept" 403 "$(accept "$TOKEN_A" "$INVITATION_TOKEN")"
check "R accepts the invitation" 200 "$(accept "$TOKEN_R" "$INVITATION_TOKEN")"
check "the membership is OWNER" OWNER \
      "$(sql buildingsdb "SELECT occupancy FROM building_residents WHERE building_id = '$BUILDING' AND user_id = '$RESIDENT'")"
for _ in $(seq 1 30); do
  published="$(sql buildingsdb "SELECT published_at IS NOT NULL FROM outbox_events WHERE aggregate_id = '$BUILDING' AND event_type = 'ResidentJoinedBuilding'")"
  [ "$published" = t ] && break; sleep 1
done
check "ResidentJoinedBuilding has published_at" t "$published"
for _ in $(seq 1 30); do
  linked="$(sql iamdb "SELECT count(*) FROM user_building_ids WHERE user_id = '$RESIDENT' AND building_id = '$BUILDING'")"
  [ "$linked" = 1 ] && break; sleep 1
done
check "IAM links R to the building" 1 "$linked"

step "5. R reissues its token and reads the alerts of the building"
for attempt in $(seq 1 20); do
  response="$(post /api/v1/users/me/token '{}' "$TOKEN_R")"
  if [ "${response%% *}" = 200 ] && printf '%s' "${response#* }" | json "['buildingIds']" | grep -q "$BUILDING"; then
    TOKEN_R="$(printf '%s' "${response#* }" | json "['token']")"; break
  fi
  sleep 0.5
done
check "the reissued token of R carries the building (attempt $attempt)" yes \
      "$(printf '%s' "${response#* }" | json "['buildingIds']" | grep -q "$BUILDING" && echo yes || echo no)"
check "R: GET /api/v1/alerts?buildingId=<building>" 200 "$(get_status "/api/v1/alerts?buildingId=$BUILDING" "$TOKEN_R")"

step "6. Accepting again, and other users"
check "R accepts again: same result" 200 "$(accept "$TOKEN_R" "$INVITATION_TOKEN")"
check "only one ResidentJoinedBuilding for the building" 1 \
      "$(sql buildingsdb "SELECT count(*) FROM outbox_events WHERE aggregate_id = '$BUILDING' AND event_type = 'ResidentJoinedBuilding'")"
check "R2 cannot use the same token" 409 "$(accept "$TOKEN_R2" "$INVITATION_TOKEN")"
check "an unknown token is not found" 404 "$(accept "$TOKEN_R2" "not-a-real-token-$RUN")"

if [ -n "${EXPIRY_WAIT_SECONDS:-}" ]; then
  step "7. An expired invitation answers 410 (INVITATION_TTL must be shorter than ${EXPIRY_WAIT_SECONDS}s)"
  response="$(invite "$TOKEN_A" "$BUILDING" TENANT)"
  check "A invites a TENANT" 201 "${response%% *}"
  EXPIRING_TOKEN="$(printf '%s' "${response#* }" | json "['token']")"
  sleep "$EXPIRY_WAIT_SECONDS"
  check "R2 accepts after the TTL" 410 "$(accept "$TOKEN_R2" "$EXPIRING_TOKEN")"
  check "the expired invitation is listed as EXPIRED" EXPIRED "$(curl -s "$BASE/api/v1/invitations?buildingId=$BUILDING" \
      -H "Authorization: Bearer $TOKEN_A" | python -c "import sys,json; print([i['status'] for i in json.load(sys.stdin) if i['occupancy']=='TENANT'][0])")"
fi

printf '\n%s\n' "$([ "$FAILURES" = 0 ] && echo 'ALL CHECKS PASSED' || echo "$FAILURES CHECK(S) FAILED")"
exit "$FAILURES"
