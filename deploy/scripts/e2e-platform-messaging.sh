#!/usr/bin/env bash
# End-to-end check of T10e (messaging of the platform) through the API gateway, Mailpit, RabbitMQ and the audit log:
#   - email (IAM): a PLATFORM_ADMIN writes to a user with a PDF; the email reaches Mailpit with the PDF attached and
#     the text escaped; the send is in the audit log with its reason and without its content; only a PDF of up to
#     5 MB, a reason and a single-line subject are accepted;
#   - SMS (Notification): a member gives an alert phone with consent; the admin previews the closed templates
#     (CHANNEL_TEST, DRILL_SCHEDULED, LATEST_EARTHQUAKE) and confirms one with a reason; the fake provider gets one SMS
#     per member with consent; the preview cannot be sent twice; IAM records PLATFORM_SMS_SENT with the reason;
#   - who reaches what: 401 without a token, 403 for an ADMINISTRATOR, a RESIDENT and PLATFORM_SUPPORT.
# Prints a table: servicio | endpoint | quién | esperado | obtenido.
#
# Run it on its own stack, with the bootstrap on and the fake SMS provider:
#   export PLATFORM_ADMIN_EMAIL=e2e.admin@rumi.dev PLATFORM_ADMIN_PASSWORD='<at least 8 characters>'
#   FIREBASE_CREDENTIALS_PATH= FIREBASE_PROJECT_ID= PAYMENTS_PROVIDER=fake SMS_PROVIDER=fake IGP_PROVIDER=fake \
#     PLATFORM_BOOTSTRAP_ENABLED=true COMPOSE_PROJECT_NAME=rumi-t10e docker compose up --build -d
#   COMPOSE_PROJECT_NAME=rumi-t10e bash scripts/e2e-platform-messaging.sh
# Optional: BASE (default http://localhost:8080), MAILPIT (default http://127.0.0.1:8025), SERVICES.
# Needs: docker compose, curl, python (only to read JSON and write the test PDF). Exit code = failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# In Git Bash on Windows, curl and python are Windows programs: they do not understand /tmp in "-F name=@/tmp/...",
# so the folder goes as C:/... (Git Bash, curl and python all read that form).
command -v cygpath >/dev/null 2>&1 && WORK="$(cygpath -m "$WORK")"
# Python on Windows reads a pipe in the code page of the system, so the "·" of the Mailpit JSON would not match.
export PYTHONUTF8=1
BODY="$WORK/body"

BASE="${BASE:-http://localhost:8080}"
MAILPIT="${MAILPIT:-http://127.0.0.1:8025}"
PASSWORD="Sismo-Seguro-2026"
NEW_PASSWORD="Soporte-Rumi-2026"
RUN="$(date +%s)"
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-notification-service}"
: "${PLATFORM_ADMIN_EMAIL:?Export PLATFORM_ADMIN_EMAIL (the same one the stack was started with)}"
: "${PLATFORM_ADMIN_PASSWORD:?Export PLATFORM_ADMIN_PASSWORD (the same one the stack was started with)}"
REASON="Prueba e2e de T10e: mensajeria de la plataforma"
SUBJECT="Simulacro nacional del 5 de diciembre"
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

email() {  # $1 token, then curl -F arguments -> prints "<status> <body>"
  local token="$1"; shift
  local args=(-s -o "$BODY" -w '%{http_code}' -X POST "$BASE/api/v1/platform/communications/email")
  [ -n "$token" ] && args+=(-H "Authorization: Bearer $token")
  curl "${args[@]}" "$@"
  printf ' '; cat "$BODY"
}

record() {  # $1 service, $2 endpoint, $3 who, $4 expected, $5 got
  ROWS+=("$1|$2|$3|$4|$5")
  [ "$4" = "$5" ] || FAILURES=$((FAILURES + 1))
}

check() {  # $1 service, $2 endpoint, $3 who, $4 expected status, $5 method, $6 path, $7 token, $8 body (optional)
  record "$1" "$2" "$3" "$4" "$(call "$5" "$6" "$7" "${8:-}" | cut -d' ' -f1)"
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

mail_id() {  # $1 address, $2 subject -> the id of the last email with that subject in Mailpit (waits up to 30 s)
  local id=""
  for _ in $(seq 1 60); do
    id="$(curl -s --get "$MAILPIT/api/v1/search" --data-urlencode "query=to:\"$1\" subject:\"$2\"" \
          | json "d['messages'][0]['ID'] if d['messages'] else ''")"
    [ -n "$id" ] && break
    sleep 0.5
  done
  printf '%s' "$id"
}

mail_token() {  # $1 address, $2 subject -> the token of the last email with that subject
  local id
  id="$(mail_id "$1" "$2")"
  [ -n "$id" ] || { printf ''; return; }
  curl -s "$MAILPIT/api/v1/message/$id" | json "__import__('re').search(r'#token=([A-Za-z0-9_-]+)', d['Text']).group(1)"
}

audit_reason() {  # $1 type, $2 python filter on an item -> the reason of the first matching audit entry (waits)
  local value=""
  for _ in $(seq 1 60); do
    value="$(call GET "/api/v1/platform/audit?types=$1&size=50" "$PA_TOKEN" | cut -d' ' -f2- \
             | json "next((i['reason'] for i in d['items'] if $2), '')" 2>/dev/null)"
    [ -n "$value" ] && break
    sleep 0.5
  done
  printf '%s' "$value"
}

# A small valid-looking PDF and a fake one.
printf '%%PDF-1.4\n1 0 obj << /Type /Catalog >> endobj\ntrailer << /Root 1 0 R >>\n%%%%EOF\n' > "$WORK/plan.pdf"
printf 'MZ this is not a pdf' > "$WORK/fake.pdf"
python -c "import sys; open(sys.argv[1],'wb').write(b'%PDF-1.4\n' + b'0' * (5 * 1024 * 1024))" "$WORK/big.pdf"

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services and Mailpit are up; the users of the test"
# shellcheck disable=SC2086
wait_started $SERVICES
record mailpit "GET /api/v1/info" "e2e" 200 "$(curl -s -o /dev/null -w '%{http_code}' "$MAILPIT/api/v1/info")"
read -r _ PA_ID PA_TOKEN <<<"$(sign_in "$PLATFORM_ADMIN_EMAIL" "$PLATFORM_ADMIN_PASSWORD")"
[ -n "${PA_TOKEN:-}" ] || fail "the platform admin could not sign in (is the bootstrap on?)"
A_EMAIL="t10e.admin.$RUN@rumi.dev"
R_EMAIL="t10e.res.$RUN@rumi.dev"
sign_up /api/v1/authentication/sign-up "$A_EMAIL" "Administradora Tdieze"
sign_up /api/v1/authentication/resident-sign-up "$R_EMAIL" "Residente Tdieze"
read -r _ A_ID A_TOKEN <<<"$(sign_in "$A_EMAIL" "$PASSWORD")"
read -r _ R_ID R_TOKEN <<<"$(sign_in "$R_EMAIL" "$PASSWORD")"

step "2. A support account created by the admin, activated by email"
S_EMAIL="t10e.soporte.$RUN@rumi.dev"
IN_30_DAYS="$(python -c "import datetime as d; print((d.datetime.now(d.timezone.utc) + d.timedelta(days=30)).strftime('%Y-%m-%dT%H:%M:%SZ'))")"
check iam "POST /platform/support-accounts" "admin Rumi" 201 POST /api/v1/platform/support-accounts "$PA_TOKEN" \
      "{\"email\":\"$S_EMAIL\",\"fullName\":\"Soporte Tdieze\",\"accessExpiresAt\":\"$IN_30_DAYS\",\"reason\":\"$REASON\"}"
S_LINK="$(mail_token "$S_EMAIL" "Activa tu cuenta de Rumi")"
check iam "reset-password con el enlace de activación" "soporte nuevo" 204 POST /api/v1/authentication/reset-password '' \
      "{\"token\":\"$S_LINK\",\"newPassword\":\"$NEW_PASSWORD\"}"
read -r _ _ S_TOKEN <<<"$(sign_in "$S_EMAIL" "$NEW_PASSWORD")"

step "3. Email of the platform with a PDF (IAM, Mailpit)"
response="$(email "$PA_TOKEN" -F "userId=$A_ID" -F "subject=$SUBJECT" \
            -F "body=El viernes a las 10:00 hay simulacro.
<b>Lleven</b> su kit." -F "reason=$REASON" -F "attachment=@$WORK/plan.pdf;type=application/pdf;filename=Plan de simulacro.pdf")"
record iam "POST /platform/communications/email con PDF" "admin Rumi" "202 1" \
       "${response%% *} $(printf '%s' "${response#* }" | json "d['recipients']" 2>/dev/null)"
MESSAGE_ID="$(printf '%s' "${response#* }" | json "d['messageId']" 2>/dev/null)"
ID="$(mail_id "$A_EMAIL" "$SUBJECT")"
record mailpit "el correo llegó a la administradora" "e2e" yes "$([ -n "$ID" ] && echo yes || echo no)"
curl -s "$MAILPIT/api/v1/message/$ID" > "$WORK/message.json"
record mailpit "adjunto: un PDF con su nombre" "e2e" "Plan de simulacro.pdf application/pdf" \
       "$(json "' '.join([d['Attachments'][0]['FileName'], d['Attachments'][0]['ContentType']]) if d['Attachments'] else 'none'" < "$WORK/message.json")"
record mailpit "el texto del staff va escapado en el HTML" "e2e" True \
       "$(json "'&lt;b&gt;Lleven&lt;/b&gt;' in d['HTML'] and '<b>Lleven</b>' not in d['HTML']" < "$WORK/message.json")"
record mailpit "saludo y pie de Rumi" "e2e" True \
       "$(json "d['Text'].startswith('Hola, Administradora Tdieze:') and 'Rumi · Kuntur Labs' in d['Text']" < "$WORK/message.json")"
record iam "auditoría PLATFORM_EMAIL_SENT con el motivo" "admin Rumi" "$REASON" \
       "$(audit_reason PLATFORM_EMAIL_SENT "i.get('details', {}).get('messageId') == '$MESSAGE_ID'")"
record iam "el log de IAM no tiene el asunto ni el cuerpo" "e2e" 0 \
       "$(docker compose logs rumi-iam-service 2>/dev/null | grep -c -e "$SUBJECT" -e "Lleven")"
response="$(email "$PA_TOKEN" -F "role=ADMINISTRATOR" -F "subject=Aviso a administradores" -F "body=Hola" \
            -F "reason=$REASON")"
record iam "POST /platform/communications/email a un rol" "admin Rumi" 202 "${response%% *}"
record iam "adjunto que no es PDF" "admin Rumi" 400 "$(email "$PA_TOKEN" -F "userId=$A_ID" -F "subject=Aviso" \
       -F "body=Hola" -F "reason=$REASON" -F "attachment=@$WORK/fake.pdf;type=application/pdf" | cut -d' ' -f1)"
record iam "PDF de más de 5 MB" "admin Rumi" 413 "$(email "$PA_TOKEN" -F "userId=$A_ID" -F "subject=Aviso" \
       -F "body=Hola" -F "reason=$REASON" -F "attachment=@$WORK/big.pdf;type=application/pdf" | cut -d' ' -f1)"
record iam "sin motivo suficiente" "admin Rumi" 400 "$(email "$PA_TOKEN" -F "userId=$A_ID" -F "subject=Aviso" \
       -F "body=Hola" -F "reason=corto" | cut -d' ' -f1)"
record gateway "correo de la plataforma" "soporte Rumi" 403 "$(email "$S_TOKEN" -F "userId=$A_ID" -F "subject=Aviso" \
       -F "body=Hola" -F "reason=$REASON" | cut -d' ' -f1)"
record gateway "correo de la plataforma" "administrador" 403 "$(email "$A_TOKEN" -F "userId=$A_ID" -F "subject=Aviso" \
       -F "body=Hola" -F "reason=$REASON" | cut -d' ' -f1)"
record gateway "correo de la plataforma" "sin token" 401 "$(email '' -F "userId=$A_ID" -F "subject=Aviso" \
       -F "body=Hola" -F "reason=$REASON" | cut -d' ' -f1)"

step "4. A member gives an alert phone with consent; Notification learns it"
response="$(call POST /api/v1/buildings "$A_TOKEN" "{\"name\":\"Torre Tdieze $RUN\",\"address\":\"Av. Arequipa 100\",\"floors\":10,\"constructionYear\":2018,\"units\":40}")"
BUILDING="$(printf '%s' "${response#* }" | json "d['id']")"
A_TOKEN="$(token_with_building "$A_TOKEN" "$BUILDING")"
PHONE="+5199$(printf '%07d' $((RUN % 10000000)))"
check iam "PUT /users/me/alert-phone con consentimiento" "administradora" 200 PUT /api/v1/users/me/alert-phone "$A_TOKEN" \
      "{\"phone\":\"$PHONE\",\"smsConsent\":true,\"consentVersion\":\"sms-emergencia-v1\"}"
record notification "alert_recipients con el teléfono" "e2e" t \
       "$(wait_for t "sql notificationsdb \"SELECT count(*) > 0 FROM alert_recipients WHERE user_id = '$A_ID' AND phone IS NOT NULL\"")"

step "5. SMS of the platform with closed templates (Notification)"
response="$(call POST /api/v1/platform/communications/sms/preview "$PA_TOKEN" '{"template":"CHANNEL_TEST"}')"
record notification "POST /platform/communications/sms/preview CHANNEL_TEST" "admin Rumi" 201 "${response%% *}"
PREVIEW="$(printf '%s' "${response#* }" | json "d['previewId']")"
record notification "la vista previa cuenta a la administradora" "admin Rumi" True \
       "$(printf '%s' "${response#* }" | json "d['recipients'] >= 1 and d['length'] <= 160 and d['text'].startswith('Rumi:')")"
DRILL_AT="$(python -c "import datetime as d; print((d.datetime.now(d.timezone(d.timedelta(hours=-5))) + d.timedelta(days=5)).replace(hour=10, minute=0, second=0, microsecond=0).isoformat())")"
response="$(call POST /api/v1/platform/communications/sms/preview "$PA_TOKEN" "{\"template\":\"DRILL_SCHEDULED\",\"params\":{\"scheduledAt\":\"$DRILL_AT\"}}")"
record notification "vista previa DRILL_SCHEDULED" "admin Rumi" "201 True" \
       "${response%% *} $(printf '%s' "${response#* }" | json "'a las 10:00 (hora de Lima)' in d['text']")"
record notification "DRILL_SCHEDULED sin fecha" "admin Rumi" 400 "$(call POST /api/v1/platform/communications/sms/preview "$PA_TOKEN" '{"template":"DRILL_SCHEDULED"}' | cut -d' ' -f1)"
record notification "plantilla de texto libre" "admin Rumi" 400 "$(call POST /api/v1/platform/communications/sms/preview "$PA_TOKEN" '{"template":"FREE_TEXT"}' | cut -d' ' -f1)"
status="$(call POST /api/v1/platform/communications/sms/preview "$PA_TOKEN" '{"template":"LATEST_EARTHQUAKE"}' | cut -d' ' -f1)"
record notification "vista previa LATEST_EARTHQUAKE (201 con sismo del IGP, 409 sin él)" "admin Rumi" yes \
       "$([ "$status" = 201 ] || [ "$status" = 409 ] && echo yes || echo "$status")"
record notification "envío sin confirm" "admin Rumi" 400 "$(call POST /api/v1/platform/communications/sms "$PA_TOKEN" "{\"previewId\":\"$PREVIEW\",\"reason\":\"$REASON\",\"confirm\":false}" | cut -d' ' -f1)"
response="$(call POST /api/v1/platform/communications/sms "$PA_TOKEN" "{\"previewId\":\"$PREVIEW\",\"reason\":\"$REASON\",\"confirm\":true}")"
record notification "POST /platform/communications/sms confirmado" "admin Rumi" 202 "${response%% *}"
record notification "la misma vista previa otra vez" "admin Rumi" 409 "$(call POST /api/v1/platform/communications/sms "$PA_TOKEN" "{\"previewId\":\"$PREVIEW\",\"reason\":\"$REASON\",\"confirm\":true}" | cut -d' ' -f1)"
record notification "el proveedor fake recibió el SMS de la administradora" "e2e" 1 \
       "$(wait_for 1 "docker compose logs rumi-notification-service 2>/dev/null | grep -c 'Fake SMS platform-sms:$PREVIEW:$A_ID'")"
record notification "el log no tiene el teléfono completo" "e2e" 0 \
       "$(docker compose logs rumi-notification-service 2>/dev/null | grep -c -- "$PHONE")"
record iam "auditoría PLATFORM_SMS_SENT con el motivo" "admin Rumi" "$REASON" \
       "$(audit_reason PLATFORM_SMS_SENT "i.get('details', {}).get('campaignId') == '$PREVIEW'")"
check gateway "POST /platform/communications/sms/preview" "soporte Rumi" 403 POST /api/v1/platform/communications/sms/preview "$S_TOKEN" '{"template":"CHANNEL_TEST"}'
check gateway "POST /platform/communications/sms/preview" "residente" 403 POST /api/v1/platform/communications/sms/preview "$R_TOKEN" '{"template":"CHANNEL_TEST"}'
check gateway "POST /platform/communications/sms" "sin token" 401 POST /api/v1/platform/communications/sms '' "{\"previewId\":\"$PREVIEW\",\"reason\":\"$REASON\",\"confirm\":true}"

# ---------------------------------------------------------------------------------------------------------
printf '\n%-13s | %-62s | %-14s | %-22s | %s\n' servicio endpoint quién esperado obtenido
printf '%s\n' "--------------+----------------------------------------------------------------+----------------+------------------------+---------"
for row in "${ROWS[@]}"; do
  IFS='|' read -r service endpoint who expected got <<<"$row"
  mark=""; [ "$expected" = "$got" ] || mark="  <- FALLA"
  printf '%-13s | %-62s | %-14s | %-22s | %s%s\n' "$service" "$endpoint" "$who" "$expected" "$got" "$mark"
done
printf '\n%s failed check(s)\n' "$FAILURES"
exit "$FAILURES"
