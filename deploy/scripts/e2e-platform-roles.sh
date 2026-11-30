#!/usr/bin/env bash
# End-to-end check of T10a (platform roles, bootstrap and revocation) through the API gateway:
#   - the bootstrap created the PLATFORM_ADMIN of PLATFORM_ADMIN_EMAIL in a slot, and only one;
#   - /api/v1/platform/** answers 401 without a token and 403 to an ADMINISTRATOR or RESIDENT; the critical operations
#     answer 403 to PLATFORM_SUPPORT; the staff of Rumi gets 403 on the data of a building;
#   - revoking the sessions or suspending a user makes the token it already has stop working (401: at once in IAM,
#     within the 10 s the gateway caches a version), its token cannot be reissued, a new sign-in works at once, and a
#     suspended user cannot sign in (403) until it is reactivated;
#   - a support account past its access expiry date loses its token within seconds and cannot sign in;
#   - every platform action needs a reason (400) and the suspension an explicit confirmation (400); they are audited;
#   - without Redis the gateway refuses every request with a token (503) and recovers when Redis is back.
# Prints a table: servicio | endpoint | quién | esperado | obtenido.
#
# Run it on its own stack, with the bootstrap on and a fast expiry check:
#   export PLATFORM_ADMIN_EMAIL=e2e.admin@rumi.dev PLATFORM_ADMIN_PASSWORD='<at least 8 characters>'
#   FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake \
#     PLATFORM_BOOTSTRAP_ENABLED=true PLATFORM_SUPPORT_EXPIRY_CHECK=PT5S \
#     COMPOSE_PROJECT_NAME=rumi-t10a docker compose up --build -d
#   COMPOSE_PROJECT_NAME=rumi-t10a bash scripts/e2e-platform-roles.sh
# Optional: BASE (default http://localhost:8080), SERVICES, COMPOSE_PROJECT_NAME.
# Needs: docker compose, curl, python (only to read JSON). Exit code = number of failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

BASE="${BASE:-http://localhost:8080}"
PASSWORD="Sismo-Seguro-2026"
RUN="$(date +%s)"
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-notification-service rumi-monitoring-service}"
: "${PLATFORM_ADMIN_EMAIL:?Export PLATFORM_ADMIN_EMAIL (the same one the stack was started with)}"
: "${PLATFORM_ADMIN_PASSWORD:?Export PLATFORM_ADMIN_PASSWORD (the same one the stack was started with)}"
REASON="Prueba e2e de T10a: accion de plataforma con motivo"
FAILURES=0
ROWS=()

step()  { printf '\n=== %s\n' "$*"; }
fail()  { printf '  FAIL  %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
json()  { python -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }
sql()   { docker compose exec -T postgres psql -U rumi -d "$1" -tAc "$2" | tr -d '\r'; }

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

record() {  # $1 service, $2 endpoint, $3 who, $4 expected, $5 got
  ROWS+=("$1|$2|$3|$4|$5")
  [ "$4" = "$5" ] || FAILURES=$((FAILURES + 1))
}

check() {  # $1 service, $2 endpoint, $3 who, $4 expected status, $5 method, $6 path, $7 token, $8 body (optional)
  record "$1" "$2" "$3" "$4" "$(call "$5" "$6" "$7" "${8:-}" | cut -d' ' -f1)"
}

sign_in() {  # $1 email, $2 password -> prints "<status> <token or empty>"
  local response
  response="$(call POST /api/v1/authentication/sign-in '' "{\"email\":\"$1\",\"password\":\"$2\"}")"
  if [ "${response%% *}" = 200 ]; then
    printf '200 %s' "$(printf '%s' "${response#* }" | json "d['token']")"
  else
    printf '%s' "${response%% *}"
  fi
}

sign_up_and_in() {  # $1 sign-up path, $2 email, $3 full name -> prints "<userId> <token>"
  local response
  response="$(call POST "$1" '' "{\"email\":\"$2\",\"password\":\"$PASSWORD\",\"fullName\":\"$3\"}")"
  [ "${response%% *}" = 201 ] || { fail "sign-up $2 answered ${response%% *}"; return; }
  response="$(call POST /api/v1/authentication/sign-in '' "{\"email\":\"$2\",\"password\":\"$PASSWORD\"}")"
  printf '%s %s' "$(printf '%s' "${response#* }" | json "d['userId']")" \
                 "$(printf '%s' "${response#* }" | json "d['token']")"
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

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services are up"
# shellcheck disable=SC2086
wait_started $SERVICES

step "2. The bootstrap created one PLATFORM_ADMIN; a building administrator, a resident and a support account"
read -r _ PA_TOKEN <<<"$(sign_in "$PLATFORM_ADMIN_EMAIL" "$PLATFORM_ADMIN_PASSWORD")"
PA_ID="$(sql iamdb "SELECT id FROM users WHERE email = lower('$PLATFORM_ADMIN_EMAIL')")"
record iam "bootstrap: PLATFORM_ADMIN en un slot" "sistema" "PLATFORM_ADMIN 1" \
       "$(sql iamdb "SELECT role || ' ' || count(*) FROM users WHERE role = 'PLATFORM_ADMIN' GROUP BY role")"
record iam "token del Admin: rol y edificios" "admin Rumi" "PLATFORM_ADMIN []" \
       "$(call POST /api/v1/users/me/token "$PA_TOKEN" '{}' | cut -d' ' -f2- | json "d['role'] + ' ' + str(d['buildingIds'])")"
read -r A_ID A_TOKEN <<<"$(sign_up_and_in /api/v1/authentication/sign-up "t10a.admin.$RUN@rumi.dev" "Administradora A")"
response="$(call POST /api/v1/buildings "$A_TOKEN" "{\"name\":\"Torre T10a $RUN\",\"address\":\"Av. Arequipa 100\",\"floors\":10,\"constructionYear\":2018,\"units\":40}")"
BUILDING_A="$(printf '%s' "${response#* }" | json "d['id']")"
A_TOKEN="$(token_with_building "$A_TOKEN" "$BUILDING_A")"
read -r _ R_TOKEN <<<"$(sign_up_and_in /api/v1/authentication/resident-sign-up "t10a.res.$RUN@rumi.dev" "Residente R")"
SUPPORT_EMAIL="t10a.support.$RUN@rumi.dev"
read -r SUPPORT_ID _ <<<"$(sign_up_and_in /api/v1/authentication/sign-up "$SUPPORT_EMAIL" "Soporte Rumi")"
# The endpoint that creates support accounts arrives in T10c: here the account is made support in the database.
sql iamdb "UPDATE users SET role = 'PLATFORM_SUPPORT', access_expires_at = now() + interval '30 days' WHERE id = '$SUPPORT_ID'" > /dev/null
read -r _ S_TOKEN <<<"$(sign_in "$SUPPORT_EMAIL" "$PASSWORD")"

step "3. Who reaches /api/v1/platform/**"
for path in "GET /api/v1/platform/users" "POST /api/v1/platform/users/$A_ID/session-revocation" \
            "GET /api/v1/platform/buildings" "GET /api/v1/platform/subscriptions" \
            "GET /api/v1/platform/audit/users/$A_ID" "POST /api/v1/platform/communications/sms/preview"; do
  method="${path%% *}"; route="${path#* }"; label="$method ${route//$A_ID/\{id\}}"
  check gateway "$label" "sin token" 401 "$method" "$route" ""
  check gateway "$label" "admin edificio" 403 "$method" "$route" "$A_TOKEN"
  check gateway "$label" "residente" 403 "$method" "$route" "$R_TOKEN"
done
for path in "POST /api/v1/platform/users" "PATCH /api/v1/platform/users/$A_ID/role" \
            "POST /api/v1/platform/users/$A_ID/suspension" "DELETE /api/v1/platform/users/$A_ID/suspension" \
            "POST /api/v1/platform/users/$A_ID/session-revocation" "POST /api/v1/platform/users/$A_ID/anonymization" \
            "POST /api/v1/platform/support-accounts" "PATCH /api/v1/platform/subscriptions/$A_ID" \
            "POST /api/v1/platform/buildings/$BUILDING_A/suspension" "PUT /api/v1/platform/buildings/$BUILDING_A/administrator" \
            "POST /api/v1/platform/communications/sms/preview" "POST /api/v1/platform/communications/sms"; do
  method="${path%% *}"; route="${path#* }"; label="$method ${route//$A_ID/\{id\}}"; label="${label//$BUILDING_A/\{id\}}"
  check gateway "$label" "soporte Rumi" 403 "$method" "$route" "$S_TOKEN" "{\"reason\":\"$REASON\"}"
done
check building "GET /buildings (lista)" "admin Rumi" 403 GET /api/v1/buildings "$PA_TOKEN"
check building "GET /buildings/{A}" "soporte Rumi" 403 GET "/api/v1/buildings/$BUILDING_A" "$S_TOKEN"
check notification "GET /alerts?buildingId=A" "admin Rumi" 403 GET "/api/v1/alerts?buildingId=$BUILDING_A" "$PA_TOKEN"
check monitoring "GET /readings/latest?A" "admin Rumi" 403 GET "/api/v1/readings/latest?buildingId=$BUILDING_A" "$PA_TOKEN"

step "4. Revoking the sessions of A: its token stops working at once"
check building "GET /buildings/{A} (control)" "admin edificio" 200 GET "/api/v1/buildings/$BUILDING_A" "$A_TOKEN"
check iam "POST /platform/users/{A}/session-revocation sin motivo" "admin Rumi" 400 POST "/api/v1/platform/users/$A_ID/session-revocation" "$PA_TOKEN" '{"reason":"x"}'
check iam "POST /platform/users/{A}/session-revocation" "admin Rumi" 204 POST "/api/v1/platform/users/$A_ID/session-revocation" "$PA_TOKEN" "{\"reason\":\"$REASON\"}"
check iam "POST /users/me/token con el token anterior (IAM, al instante)" "admin edificio" 401 POST /api/v1/users/me/token "$A_TOKEN" '{}'
sleep 11  # the gateway may reuse the version it read for up to 10 s (TOKEN_VERSION_CACHE_TTL)
check building "GET /buildings/{A} con el token anterior (≤ 10 s)" "admin edificio" 401 GET "/api/v1/buildings/$BUILDING_A" "$A_TOKEN"
read -r status A_TOKEN <<<"$(sign_in "t10a.admin.$RUN@rumi.dev" "$PASSWORD")"
record iam "sign-in de nuevo" "admin edificio" 200 "$status"
check building "GET /buildings/{A} con el token nuevo" "admin edificio" 200 GET "/api/v1/buildings/$BUILDING_A" "$A_TOKEN"

step "5. Suspending A: it cannot sign in until it is reactivated"
check iam "POST /platform/users/{A}/suspension sin confirmar" "admin Rumi" 400 POST "/api/v1/platform/users/$A_ID/suspension" "$PA_TOKEN" "{\"reason\":\"$REASON\"}"
check iam "POST /platform/users/{propio}/suspension" "admin Rumi" 409 POST "/api/v1/platform/users/$PA_ID/suspension" "$PA_TOKEN" "{\"reason\":\"$REASON\",\"confirm\":true,\"confirmTarget\":\"$PA_ID\"}"
check iam "POST /platform/users/{A}/suspension" "admin Rumi" 204 POST "/api/v1/platform/users/$A_ID/suspension" "$PA_TOKEN" "{\"reason\":\"$REASON\",\"confirm\":true,\"confirmTarget\":\"$A_ID\"}"
sleep 11
check building "GET /buildings/{A} suspendido (≤ 10 s)" "admin edificio" 401 GET "/api/v1/buildings/$BUILDING_A" "$A_TOKEN"
record iam "sign-in suspendido" "admin edificio" 403 "$(sign_in "t10a.admin.$RUN@rumi.dev" "$PASSWORD" | cut -d' ' -f1)"
check iam "DELETE /platform/users/{A}/suspension" "admin Rumi" 204 DELETE "/api/v1/platform/users/$A_ID/suspension" "$PA_TOKEN" "{\"reason\":\"$REASON\"}"
read -r status A_TOKEN <<<"$(sign_in "t10a.admin.$RUN@rumi.dev" "$PASSWORD")"
record iam "sign-in reactivado" "admin edificio" 200 "$status"
check building "GET /buildings/{A} reactivado (token nuevo, al instante)" "admin edificio" 200 GET "/api/v1/buildings/$BUILDING_A" "$A_TOKEN"
record iam "auditoría: 3 acciones con motivo" "sistema" 3 \
       "$(sql iamdb "SELECT count(*) FROM audit_entries WHERE subject_user_id = '$A_ID' AND actor_id = '$PA_ID' AND reason = '$REASON'")"

step "6. A support account past its access expiry date"
check iam "token de soporte (control)" "soporte Rumi" 200 POST /api/v1/users/me/token "$S_TOKEN" '{}'
sql iamdb "UPDATE users SET access_expires_at = now() - interval '1 second' WHERE id = '$SUPPORT_ID'" > /dev/null
for _ in $(seq 1 40); do
  [ "$(sql iamdb "SELECT status FROM users WHERE id = '$SUPPORT_ID'")" = EXPIRED ] && break; sleep 0.5
done
record iam "job de vencimiento marca EXPIRED" "sistema" EXPIRED "$(sql iamdb "SELECT status FROM users WHERE id = '$SUPPORT_ID'")"
sleep 11  # the gateway may reuse the old version for up to 10 s
check gateway "token de soporte vencido" "soporte Rumi" 401 GET /api/v1/platform/users "$S_TOKEN"
record iam "sign-in de soporte vencido" "soporte Rumi" 403 "$(sign_in "$SUPPORT_EMAIL" "$PASSWORD" | cut -d' ' -f1)"

step "7. Without Redis the gateway fails closed"
docker compose stop redis > /dev/null 2>&1
sleep 11
check gateway "GET /buildings/{A} sin Redis" "admin edificio" 503 GET "/api/v1/buildings/$BUILDING_A" "$A_TOKEN"
record gateway "POST /authentication/sign-in sin Redis (público)" "anónimo" 401 \
       "$(call POST /api/v1/authentication/sign-in '' '{"email":"nadie@rumi.dev","password":"incorrecta-123"}' | cut -d' ' -f1)"
docker compose start redis > /dev/null 2>&1
for _ in $(seq 1 30); do
  [ "$(call GET "/api/v1/buildings/$BUILDING_A" "$A_TOKEN" | cut -d' ' -f1)" = 200 ] && break; sleep 1
done
check gateway "GET /buildings/{A} con Redis de vuelta" "admin edificio" 200 GET "/api/v1/buildings/$BUILDING_A" "$A_TOKEN"

step "8. Secrets"
record iam "la contraseña del bootstrap no está en el log" "sistema" no \
       "$(docker compose logs rumi-iam-service 2>/dev/null | grep -qF -- "$PLATFORM_ADMIN_PASSWORD" && echo yes || echo no)"

step "9. Result"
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
