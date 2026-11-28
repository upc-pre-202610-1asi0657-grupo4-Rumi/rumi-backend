#!/usr/bin/env bash
# End-to-end check through the API gateway of the password reset email (US03, EmailSender task 1):
#   forgot-password -> IAM stores the token and, after the commit, emails the link through Mailpit
#   -> the link (#token=) resets the password -> the new password signs in.
# Also checks: an unknown email gets the same 202 and no email, the link works once, a user gets at most 3 emails
# per hour, email_deliveries holds no address, and neither the token nor the address reaches the IAM log.
#
# Usage (from anywhere; deploy/.env must hold JWT_SECRET; the stack must use EMAIL_PROVIDER=smtp, the default):
#   bash deploy/scripts/e2e-password-reset-email.sh
# Optional: BASE (default http://localhost:8080), MAILPIT (default http://127.0.0.1:8025), SERVICES,
#           COMPOSE_PROJECT_NAME.
# Needs: docker compose, curl, python (only to read JSON). Exit code = number of failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

BASE="${BASE:-http://localhost:8080}"
MAILPIT="${MAILPIT:-http://127.0.0.1:8025}"
PASSWORD="Sismo-Seguro-2026"
NEW_PASSWORD="Nueva-Clave-Sismo-2026"
RUN="$(date +%s)"
EMAIL="reset.$RUN@rumi.dev"
SERVICES="${SERVICES:-rumi-api-gateway rumi-iam-service}"
FAILURES=0

step()  { printf '\n=== %s\n' "$*"; }
pass()  { printf '  PASS  %s\n' "$*"; }
fail()  { printf '  FAIL  %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1 ($3)"; else fail "$1: expected $2, got $3"; fi; }
json()  { python -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }
sql()   { docker compose exec -T postgres psql -U rumi -d iamdb -tAc "$1" | tr -d '\r'; }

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

post() {  # $1 path, $2 body -> prints "<status> <body>"
  curl -s -o "$BODY" -w '%{http_code}' -X POST "$BASE$1" -H "Content-Type: application/json" -d "$2"
  printf ' '; cat "$BODY"
}

emails_to() {  # $1 address -> number of messages Mailpit holds for it
  curl -s --get "$MAILPIT/api/v1/search" --data-urlencode "query=to:\"$1\"" | json "d['messages_count']"
}

wait_emails_to() {  # $1 address, $2 expected count -> prints the count reached (waits up to 20 s)
  local count=0
  for _ in $(seq 1 40); do
    count="$(emails_to "$1")"
    [ "$count" -ge "$2" ] && break; sleep 0.5
  done
  printf '%s' "$count"
}

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services and Mailpit are up"
# shellcheck disable=SC2086
wait_started $SERVICES
check "Mailpit API" 200 "$(curl -s -o /dev/null -w '%{http_code}' "$MAILPIT/api/v1/info")"

step "2. A user signs up and forgets the password"
check "sign-up" 201 "$(post /api/v1/authentication/sign-up "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\",\"fullName\":\"Ana Torres\"}" | cut -d' ' -f1)"
check "forgot-password" 202 "$(post /api/v1/authentication/forgot-password "{\"email\":\"$EMAIL\"}" | cut -d' ' -f1)"
check "one email reaches Mailpit" 1 "$(wait_emails_to "$EMAIL" 1)"

step "3. The email: Spanish, HTML and text, link with #token="
ID="$(curl -s --get "$MAILPIT/api/v1/search" --data-urlencode "query=to:\"$EMAIL\"" | json "d['messages'][0]['ID']")"
curl -s "$MAILPIT/api/v1/message/$ID" > "$BODY"
check "subject" "Restablece tu contraseña de Rumi" "$(json "d['Subject']" < "$BODY")"
check "sender" "no-reply@rumi.local" "$(json "d['From']['Address']" < "$BODY")"
check "text in Spanish" True "$(json "'Si no pediste este cambio' in d['Text'] and 'hora de Lima' in d['Text']" < "$BODY")"
check "HTML version" True "$(json "'<html lang=\"es\">' in d['HTML']" < "$BODY")"
TOKEN="$(json "__import__('re').search(r'reset-password#token=([A-Za-z0-9_-]+)', d['Text']).group(1)" < "$BODY")"
check "the link carries the token in the fragment" yes "$([ -n "$TOKEN" ] && echo yes || echo no)"
check "the email does not repeat the address in the body" False "$(json "'$EMAIL' in d['Text'] or '$EMAIL' in d['HTML']" < "$BODY")"

step "4. The link resets the password once"
check "reset-password with the link" 204 "$(post /api/v1/authentication/reset-password "{\"token\":\"$TOKEN\",\"newPassword\":\"$NEW_PASSWORD\"}" | cut -d' ' -f1)"
check "sign-in with the new password" 200 "$(post /api/v1/authentication/sign-in "{\"email\":\"$EMAIL\",\"password\":\"$NEW_PASSWORD\"}" | cut -d' ' -f1)"
check "sign-in with the old password" 401 "$(post /api/v1/authentication/sign-in "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" | cut -d' ' -f1)"
check "the link works only once" 400 "$(post /api/v1/authentication/reset-password "{\"token\":\"$TOKEN\",\"newPassword\":\"Otra-Clave-Sismo-2026\"}" | cut -d' ' -f1)"

step "5. What IAM stores and logs"
check "email_deliveries: SENT, without address" "SENT 0" \
      "$(sql "SELECT d.status || ' ' || (d.idempotency_key LIKE '%@%')::int FROM email_deliveries d JOIN password_reset_tokens t ON d.idempotency_key = 'password-reset:' || t.id JOIN users u ON u.id = t.user_id WHERE u.email = '$EMAIL'")"
IAM_LOG="$(docker compose logs rumi-iam-service 2>/dev/null)"
check "the token is not in the IAM log" no "$(printf '%s' "$IAM_LOG" | grep -q -- "$TOKEN" && echo yes || echo no)"
check "the address is not in the IAM log" no "$(printf '%s' "$IAM_LOG" | grep -q -- "$EMAIL" && echo yes || echo no)"
check "the log shows the masked address" yes "$(printf '%s' "$IAM_LOG" | grep -q "r\*\*\*@rumi.dev" && echo yes || echo no)"

step "6. An unknown email: same answer, no email"
UNKNOWN="nobody.$RUN@rumi.dev"
check "forgot-password for an unknown email" 202 "$(post /api/v1/authentication/forgot-password "{\"email\":\"$UNKNOWN\"}" | cut -d' ' -f1)"
sleep 3
check "no email for the unknown address" 0 "$(emails_to "$UNKNOWN")"

step "7. At most 3 reset emails per user per hour"
for _ in 1 2; do  # requests 2 and 3 of the hour (the first was in step 2)
  post /api/v1/authentication/forgot-password "{\"email\":\"$EMAIL\"}" > /dev/null
done
check "the 4th request still answers 202" 202 "$(post /api/v1/authentication/forgot-password "{\"email\":\"$EMAIL\"}" | cut -d' ' -f1)"
wait_emails_to "$EMAIL" 3 > /dev/null; sleep 3
check "only 3 emails in the hour" 3 "$(emails_to "$EMAIL")"

printf '\n%s\n' "$([ "$FAILURES" = 0 ] && echo 'ALL CHECKS PASSED' || echo "$FAILURES CHECK(S) FAILED")"
exit "$FAILURES"
