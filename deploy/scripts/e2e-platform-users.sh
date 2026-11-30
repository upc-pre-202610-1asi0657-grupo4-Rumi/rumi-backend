#!/usr/bin/env bash
# End-to-end check of T10c (users and support accounts of the platform) through the API gateway, Mailpit and the
# events between services:
#   - who reaches what: 401 without a token, 403 for an ADMINISTRATOR or RESIDENT, 403 for PLATFORM_SUPPORT on the
#     actions of a PLATFORM_ADMIN (create, role, anonymize, support accounts);
#   - a user and a support account created by the admin are pending activation, get an activation email (Mailpit),
#     choose their password with it and then sign in;
#   - the list (search, role, subscribed, order by subscription), the detail (masked phone, no password) and the
#     summary (12 months of sign-ups, Lima time);
#   - support corrects a name (Building learns it) and removes an alert phone (Notification forgets it), and sends a
#     reset link; it can never set a phone;
#   - the role changes only without buildings and revokes the tokens; anonymizing deletes the personal data, revokes
#     the tokens, and Building and Notification follow; an administrator of a building is not anonymized (409);
#   - every action is in the view of the platform with its reason.
# Prints a table: servicio | endpoint | quién | esperado | obtenido.
#
# Run it on its own stack, with the bootstrap on:
#   export PLATFORM_ADMIN_EMAIL=e2e.admin@rumi.dev PLATFORM_ADMIN_PASSWORD='<at least 8 characters>'
#   FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake IGP_PROVIDER=fake \
#     PLATFORM_BOOTSTRAP_ENABLED=true COMPOSE_PROJECT_NAME=rumi-t10c docker compose up --build -d
#   COMPOSE_PROJECT_NAME=rumi-t10c bash scripts/e2e-platform-users.sh
# Optional: BASE (default http://localhost:8080), MAILPIT (default http://127.0.0.1:8025), SERVICES.
# Needs: docker compose, curl, python (only to read JSON). Exit code = number of failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

BASE="${BASE:-http://localhost:8080}"
MAILPIT="${MAILPIT:-http://127.0.0.1:8025}"
PASSWORD="Sismo-Seguro-2026"
NEW_PASSWORD="Clave-Activada-2026"
RUN="$(date +%s)"
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-notification-service rumi-billing-service}"
: "${PLATFORM_ADMIN_EMAIL:?Export PLATFORM_ADMIN_EMAIL (the same one the stack was started with)}"
: "${PLATFORM_ADMIN_PASSWORD:?Export PLATFORM_ADMIN_PASSWORD (the same one the stack was started with)}"
REASON="Prueba e2e de T10c: gestion de usuarios de plataforma"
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

body_of() {  # $1 method, $2 path, $3 token, $4 python expression on the JSON body
  call "$1" "$2" "$3" | cut -d' ' -f2- | json "$4"
}

sign_in() {  # $1 email, $2 password -> prints "<status> <userId> <token>"
  local response
  response="$(call POST /api/v1/authentication/sign-in '' "{\"email\":\"$1\",\"password\":\"$2\"}")"
  if [ "${response%% *}" = 200 ]; then
    printf '200 %s %s' "$(printf '%s' "${response#* }" | json "d['userId']")" \
                       "$(printf '%s' "${response#* }" | json "d['token']")"
  else
    printf '%s' "${response%% *}"
  fi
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

mail_token() {  # $1 address, $2 subject -> the token of the last email with that subject (waits up to 30 s)
  local id=""
  for _ in $(seq 1 60); do
    id="$(curl -s --get "$MAILPIT/api/v1/search" --data-urlencode "query=to:\"$1\" subject:\"$2\"" \
          | json "d['messages'][0]['ID'] if d['messages'] else ''")"
    [ -n "$id" ] && break
    sleep 0.5
  done
  [ -n "$id" ] || { printf ''; return; }
  curl -s "$MAILPIT/api/v1/message/$id" | json "__import__('re').search(r'#token=([A-Za-z0-9_-]+)', d['Text']).group(1)"
}

confirmed() {  # $1 target id -> a confirmed body with the reason
  printf '{"reason":"%s","confirm":true,"confirmTarget":"%s"}' "$REASON" "$1"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services are up; the building, its resident and its paid subscription"
# shellcheck disable=SC2086
wait_started $SERVICES
read -r _ PA_ID PA_TOKEN <<<"$(sign_in "$PLATFORM_ADMIN_EMAIL" "$PLATFORM_ADMIN_PASSWORD")"
A_EMAIL="t10c.admin.$RUN@rumi.dev"; R_EMAIL="t10c.res.$RUN@rumi.dev"
sign_up /api/v1/authentication/sign-up "$A_EMAIL" "Administradora Tdiezc"
sign_up /api/v1/authentication/resident-sign-up "$R_EMAIL" "Residente Tdiezc"
read -r _ A_ID A_TOKEN <<<"$(sign_in "$A_EMAIL" "$PASSWORD")"
read -r _ R_ID R_TOKEN <<<"$(sign_in "$R_EMAIL" "$PASSWORD")"
response="$(call POST /api/v1/buildings "$A_TOKEN" "{\"name\":\"Torre Tdiezc $RUN\",\"address\":\"Av. Arequipa 300\",\"floors\":8,\"constructionYear\":2020,\"units\":32}")"
BUILDING="$(printf '%s' "${response#* }" | json "d['id']")"
A_TOKEN="$(token_with_building "$A_TOKEN" "$BUILDING")"
INVITATION="$(call POST /api/v1/invitations "$A_TOKEN" "{\"buildingId\":\"$BUILDING\",\"occupancy\":\"TENANT\"}" | cut -d' ' -f2- | json "d['token']")"
call POST /api/v1/invitations/accept "$R_TOKEN" "{\"token\":\"$INVITATION\"}" > /dev/null
R_TOKEN="$(token_with_building "$R_TOKEN" "$BUILDING")"
SUBSCRIPTION="$(call POST /api/v1/subscriptions "$A_TOKEN" "{\"buildingId\":\"$BUILDING\",\"planCode\":\"MONTHLY\"}" | cut -d' ' -f2- | json "d['id']")"
PAYMENT_ID="$(call POST "/api/v1/subscriptions/$SUBSCRIPTION/checkout" "$A_TOKEN" '{}' | cut -d' ' -f2- | json "d['checkoutUrl']" | python -c "import sys,urllib.parse as u; print(u.parse_qs(u.urlparse(sys.stdin.read().strip()).query)['payment_id'][0])")"
call POST "/api/v1/subscriptions/$SUBSCRIPTION/checkout/confirm" "$A_TOKEN" "{\"paymentId\":\"$PAYMENT_ID\"}" > /dev/null
call PUT /api/v1/users/me/alert-phone "$R_TOKEN" '{"phone":"+51987001122","smsConsent":true,"consentVersion":"sms-emergencia-v1"}' > /dev/null
record notification "teléfono de R en alert_recipients (control)" "IAM → Notification" "+51987001122" \
       "$(wait_for "+51987001122" "sql notificationsdb \"SELECT coalesce(max(phone), '') FROM alert_recipients WHERE user_id = '$R_ID'\"")"
record iam "user_subscriptions: A activa (control)" "Billing → IAM" "MONTHLY ACTIVE" \
       "$(wait_for "MONTHLY ACTIVE" "sql iamdb \"SELECT plan_code || ' ' || status FROM user_subscriptions WHERE user_id = '$A_ID'\"")"

step "2. A support account created by the admin, activated by email"
S_EMAIL="t10c.soporte.$RUN@rumi.dev"
TOO_LATE="$(python -c "import datetime as d; print((d.datetime.now(d.timezone.utc) + d.timedelta(days=91)).strftime('%Y-%m-%dT%H:%M:%SZ'))")"
IN_30_DAYS="$(python -c "import datetime as d; print((d.datetime.now(d.timezone.utc) + d.timedelta(days=30)).strftime('%Y-%m-%dT%H:%M:%SZ'))")"
check iam "POST /platform/support-accounts a 91 días" "admin Rumi" 400 POST /api/v1/platform/support-accounts "$PA_TOKEN" "{\"email\":\"$S_EMAIL\",\"fullName\":\"Soporte Tdiezc\",\"accessExpiresAt\":\"$TOO_LATE\",\"reason\":\"$REASON\"}"
response="$(call POST /api/v1/platform/support-accounts "$PA_TOKEN" "{\"email\":\"$S_EMAIL\",\"fullName\":\"Soporte Tdiezc\",\"accessExpiresAt\":\"$IN_30_DAYS\",\"reason\":\"$REASON\"}")"
record iam "POST /platform/support-accounts a 30 días" "admin Rumi" "201 PENDING_ACTIVATION" \
       "${response%% *} $(printf '%s' "${response#* }" | json "d['status']")"
S_ID="$(printf '%s' "${response#* }" | json "d['id']")"
record iam "GET /platform/support-accounts: la nueva, pendiente" "admin Rumi" PENDING_ACTIVATION \
       "$(body_of GET /api/v1/platform/support-accounts "$PA_TOKEN" "[a['status'] for a in d if a['id'] == '$S_ID'][0]")"
# Before the activation the password is a random secret: any password is wrong (401, the status is not revealed).
record iam "sign-in antes de activar" "soporte nuevo" 401 "$(sign_in "$S_EMAIL" "$NEW_PASSWORD" | cut -d' ' -f1)"
S_LINK="$(mail_token "$S_EMAIL" "Activa tu cuenta de Rumi")"
check iam "reset-password con el enlace de activación" "soporte nuevo" 204 POST /api/v1/authentication/reset-password '' "{\"token\":\"$S_LINK\",\"newPassword\":\"$NEW_PASSWORD\"}"
read -r status _ S_TOKEN <<<"$(sign_in "$S_EMAIL" "$NEW_PASSWORD")"
record iam "sign-in después de activar" "soporte Rumi" 200 "$status"

step "3. Who reaches what"
for path in "GET /api/v1/platform/users" "GET /api/v1/platform/users/summary" "GET /api/v1/platform/users/$A_ID" \
            "GET /api/v1/platform/support-accounts"; do
  method="${path%% *}"; route="${path#* }"; label="$method ${route//$A_ID/\{A\}}"
  check gateway "$label" "sin token" 401 "$method" "$route" ""
  check gateway "$label" "admin edificio" 403 "$method" "$route" "$A_TOKEN"
  check gateway "$label" "residente" 403 "$method" "$route" "$R_TOKEN"
done
check iam "GET /platform/users" "soporte Rumi" 200 GET /api/v1/platform/users "$S_TOKEN"
check iam "GET /platform/users/summary" "soporte Rumi" 200 GET /api/v1/platform/users/summary "$S_TOKEN"
check iam "GET /platform/users/{A}" "soporte Rumi" 200 GET "/api/v1/platform/users/$A_ID" "$S_TOKEN"
check gateway "GET /platform/support-accounts" "soporte Rumi" 403 GET /api/v1/platform/support-accounts "$S_TOKEN"
check gateway "POST /platform/users" "soporte Rumi" 403 POST /api/v1/platform/users "$S_TOKEN" "{\"email\":\"x@rumi.dev\",\"fullName\":\"X\",\"role\":\"RESIDENT\",\"reason\":\"$REASON\"}"
check gateway "PATCH /platform/users/{A}/role" "soporte Rumi" 403 PATCH "/api/v1/platform/users/$A_ID/role" "$S_TOKEN" "$(confirmed "$A_ID")"
check gateway "POST /platform/users/{A}/anonymization" "soporte Rumi" 403 POST "/api/v1/platform/users/$A_ID/anonymization" "$S_TOKEN" "$(confirmed "$A_ID")"
check gateway "POST /platform/support-accounts" "soporte Rumi" 403 POST /api/v1/platform/support-accounts "$S_TOKEN" "{\"email\":\"y@rumi.dev\",\"fullName\":\"Y\",\"accessExpiresAt\":\"$IN_30_DAYS\",\"reason\":\"$REASON\"}"

step "4. A user created by the admin, activated by email"
C_EMAIL="t10c.creada.$RUN@rumi.dev"
response="$(call POST /api/v1/platform/users "$PA_TOKEN" "{\"email\":\"$C_EMAIL\",\"fullName\":\"Carla Creada\",\"role\":\"RESIDENT\",\"reason\":\"$REASON\"}")"
record iam "POST /platform/users" "admin Rumi" "201 PENDING_ACTIVATION RESIDENT" \
       "${response%% *} $(printf '%s' "${response#* }" | json "d['status'] + ' ' + d['role']")"
C_ID="$(printf '%s' "${response#* }" | json "d['id']")"
check iam "POST /platform/users con el mismo correo" "admin Rumi" 409 POST /api/v1/platform/users "$PA_TOKEN" "{\"email\":\"$C_EMAIL\",\"fullName\":\"Otra\",\"role\":\"RESIDENT\",\"reason\":\"$REASON\"}"
check iam "POST /platform/users/{C}/password-reset (pendiente)" "soporte Rumi" 409 POST "/api/v1/platform/users/$C_ID/password-reset" "$S_TOKEN" "{\"reason\":\"$REASON\"}"
check iam "POST /platform/users/{C}/activation (reenviar)" "soporte Rumi" 202 POST "/api/v1/platform/users/$C_ID/activation" "$S_TOKEN" "{\"reason\":\"$REASON\"}"
C_LINK="$(mail_token "$C_EMAIL" "Activa tu cuenta de Rumi")"
check iam "reset-password con el enlace reenviado" "usuaria creada" 204 POST /api/v1/authentication/reset-password '' "{\"token\":\"$C_LINK\",\"newPassword\":\"$NEW_PASSWORD\"}"
read -r status _ C_TOKEN <<<"$(sign_in "$C_EMAIL" "$NEW_PASSWORD")"
record iam "sign-in de la usuaria activada" "usuaria creada" 200 "$status"
record building "user_directory: Carla ACTIVE" "IAM → Building" "Carla Creada ACTIVE" \
       "$(wait_for "Carla Creada ACTIVE" "sql buildingsdb \"SELECT full_name || ' ' || status FROM user_directory WHERE user_id = '$C_ID'\"")"
check iam "POST /platform/users/{C}/activation (ya activa)" "soporte Rumi" 409 POST "/api/v1/platform/users/$C_ID/activation" "$S_TOKEN" "{\"reason\":\"$REASON\"}"

step "5. List, detail and summary"
record iam "GET /platform/users?q=admin.<run>&role=ADMINISTRATOR" "soporte Rumi" "$A_ID" \
       "$(body_of GET "/api/v1/platform/users?q=ADMIN.$RUN&role=ADMINISTRATOR" "$S_TOKEN" "','.join(i['id'] for i in d['items'])")"
record iam "GET /platform/users?subscribed=true&sort=subscription: A activa" "soporte Rumi" "True MONTHLY" \
       "$(body_of GET "/api/v1/platform/users?subscribed=true&sort=subscription&size=100" "$S_TOKEN" "' '.join(str(i['subscription'][k]) for i in d['items'] if i['id'] == '$A_ID' for k in ('active','planCode'))")"
record iam "GET /platform/users?size=101" "soporte Rumi" 400 "$(call GET "/api/v1/platform/users?size=101" "$S_TOKEN" | cut -d' ' -f1)"
record iam "GET /platform/users/{R}: teléfono enmascarado, sin contraseña" "soporte Rumi" "+51******122 False" \
       "$(body_of GET "/api/v1/platform/users/$R_ID" "$S_TOKEN" "d['alertPhone'] + ' ' + str('passwordHash' in d or 'password' in d)")"
LIMA_MONTH="$(python -c "import datetime as d, zoneinfo as z; print(d.datetime.now(z.ZoneInfo('America/Lima')).strftime('%Y-%m'))" 2>/dev/null || TZ=America/Lima date +%Y-%m)"
record iam "GET /platform/users/summary: 12 meses, el último es el mes de Lima" "soporte Rumi" "12 $LIMA_MONTH True" \
       "$(body_of GET /api/v1/platform/users/summary "$S_TOKEN" "str(len(d['signupsByMonth'])) + ' ' + d['signupsByMonth'][-1]['month'] + ' ' + str(d['signupsByMonth'][-1]['count'] >= 3)")"

step "6. Support corrects a name, removes a phone and sends a reset link"
check iam "PATCH /platform/users/{R} sin motivo" "soporte Rumi" 400 PATCH "/api/v1/platform/users/$R_ID" "$S_TOKEN" '{"fullName":"Residente Corregido"}'
check iam "PATCH /platform/users/{R} nombre y teléfono" "soporte Rumi" 204 PATCH "/api/v1/platform/users/$R_ID" "$S_TOKEN" "{\"fullName\":\"Residente Corregido\",\"removeAlertPhone\":true,\"reason\":\"$REASON\"}"
record building "user_directory: nombre corregido" "IAM → Building" "Residente Corregido" \
       "$(wait_for "Residente Corregido" "sql buildingsdb \"SELECT full_name FROM user_directory WHERE user_id = '$R_ID'\"")"
record notification "alert_recipients: teléfono de R borrado" "IAM → Notification" "" \
       "$(wait_for "" "sql notificationsdb \"SELECT coalesce(max(phone), '') FROM alert_recipients WHERE user_id = '$R_ID'\"")"
record iam "user_alert_phones: R sin teléfono" "sistema" 0 "$(sql iamdb "SELECT count(*) FROM user_alert_phones WHERE user_id = '$R_ID'")"
check iam "POST /platform/users/{A}/password-reset" "soporte Rumi" 202 POST "/api/v1/platform/users/$A_ID/password-reset" "$S_TOKEN" "{\"reason\":\"$REASON\"}"
record iam "correo de restablecimiento para A" "Mailpit" True "$( [ -n "$(mail_token "$A_EMAIL" "Restablece")" ] && echo True || echo False)"

step "7. Role change: only without buildings, and it revokes the tokens"
check iam "PATCH /platform/users/{C}/role sin confirmar" "admin Rumi" 400 PATCH "/api/v1/platform/users/$C_ID/role" "$PA_TOKEN" "{\"role\":\"ADMINISTRATOR\",\"reason\":\"$REASON\"}"
check iam "PATCH /platform/users/{R}/role (en un edificio)" "admin Rumi" 409 PATCH "/api/v1/platform/users/$R_ID/role" "$PA_TOKEN" "{\"role\":\"ADMINISTRATOR\",\"reason\":\"$REASON\",\"confirm\":true,\"confirmTarget\":\"$R_ID\"}"
check iam "PATCH /platform/users/{C}/role → ADMINISTRATOR" "admin Rumi" 204 PATCH "/api/v1/platform/users/$C_ID/role" "$PA_TOKEN" "{\"role\":\"ADMINISTRATOR\",\"reason\":\"$REASON\",\"confirm\":true,\"confirmTarget\":\"$C_ID\"}"
sleep 11  # the gateway may reuse the version it read for up to 10 s
check gateway "token anterior de C (rol viejo)" "usuaria creada" 401 POST /api/v1/users/me/token "$C_TOKEN" '{}'
read -r status _ C_TOKEN <<<"$(sign_in "$C_EMAIL" "$NEW_PASSWORD")"
record iam "token nuevo de C: rol ADMINISTRATOR" "usuaria creada" ADMINISTRATOR \
       "$(body_of POST /api/v1/users/me/token "$C_TOKEN" "d['role']")"

step "8. Anonymization"
check iam "POST /platform/users/{A}/anonymization (administra un edificio)" "admin Rumi" 409 POST "/api/v1/platform/users/$A_ID/anonymization" "$PA_TOKEN" "$(confirmed "$A_ID")"
check iam "POST /platform/users/{R}/anonymization" "admin Rumi" 204 POST "/api/v1/platform/users/$R_ID/anonymization" "$PA_TOKEN" "$(confirmed "$R_ID")"
record iam "GET /platform/users/{R} anonimizado" "soporte Rumi" "Usuario eliminado DELETED deleted+$R_ID@anon.rumi.invalid None" \
       "$(body_of GET "/api/v1/platform/users/$R_ID" "$S_TOKEN" "d['fullName'] + ' ' + d['status'] + ' ' + d['email'] + ' ' + str(d['alertPhone'])")"
record iam "sign-in con el correo anterior" "residente R" 401 "$(sign_in "$R_EMAIL" "$PASSWORD" | cut -d' ' -f1)"
sleep 11
check gateway "token anterior de R" "residente R" 401 GET "/api/v1/buildings/$BUILDING" "$R_TOKEN"
record building "user_directory: R anonimizado" "IAM → Building" "Usuario eliminado DELETED" \
       "$(wait_for "Usuario eliminado DELETED" "sql buildingsdb \"SELECT full_name || ' ' || status FROM user_directory WHERE user_id = '$R_ID'\"")"
record notification "alert_recipients: R olvidado" "IAM → Notification" 0 \
       "$(wait_for 0 "sql notificationsdb \"SELECT count(*) FROM alert_recipients WHERE user_id = '$R_ID'\"")"
record iam "historial de R conservado (UUID)" "sistema" True \
       "$(sql iamdb "SELECT count(*) >= 3 FROM audit_entries WHERE subject_user_id = '$R_ID'" | sed 's/t/True/;s/f/False/')"

step "9. Every action is in the view of the platform with its reason"
EXPECTED="PLATFORM_ACTIVATION_SENT PLATFORM_PASSWORD_RESET_SENT PLATFORM_ROLE_CHANGED PLATFORM_SUPPORT_ACCOUNT_CREATED PLATFORM_USER_ANONYMIZED PLATFORM_USER_CREATED PLATFORM_USER_UPDATED"
record iam "GET /platform/audit: tipos de esta prueba con motivo" "admin Rumi" "$EXPECTED" \
       "$(body_of GET "/api/v1/platform/audit?size=100&from=$(date -u -d "@$RUN" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || python -c "import datetime as d; print(d.datetime.fromtimestamp($RUN, d.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))")" "$PA_TOKEN" "' '.join(sorted({i['type'] for i in d['items'] if i['reason'] == '$REASON'}))")"
record iam "auditoría sin correos ni teléfonos" "sistema" 0 \
       "$(sql iamdb "SELECT count(*) FROM audit_entries WHERE details::text LIKE '%@%' OR details::text LIKE '%+51%'")"

step "10. Result"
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
