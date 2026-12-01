#!/usr/bin/env bash
# End-to-end check of the photo uploads (F2) through the API gateway, rumi-maintenance-service and MinIO:
#   the administrator asks for a presigned URL -> uploads a JPEG straight to MinIO -> reports a damage with the
#   returned photoUrl -> the report and the board answer the photo as a signed read URL that serves the same bytes.
# Also checks: the bucket is private, the storage refuses another size or type than the signed ones, the upload URL
# lasts 5 minutes, an administrator of another building can neither sign photos of this building nor reuse its
# photo, a resident cannot upload the photo of a finding, and only jpeg, png and webp are signed.
#
# Usage (deploy/.env must hold JWT_SECRET; the stack must use STORAGE_PROVIDER=s3, the default):
#   bash deploy/scripts/e2e-photo-upload.sh
# Optional: BASE (default http://localhost:8080), MINIO (default http://127.0.0.1:9000), SERVICES,
#           COMPOSE_PROJECT_NAME.
# Needs: docker compose, curl, python (only to read JSON and write the test image). Exit code = failed checks.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
BODY="$WORK/body"

BASE="${BASE:-http://localhost:8080}"
MINIO="${MINIO:-http://127.0.0.1:9000}"
BUCKET="rumi-maintenance-photos"
PASSWORD="Sismo-Seguro-2026"
RUN="$(date +%s)"
SERVICES="${SERVICES:-rumi-api-gateway rumi-building-service rumi-iam-service rumi-maintenance-service}"
FAILURES=0

step()  { printf '\n=== %s\n' "$*"; }
pass()  { printf '  PASS  %s\n' "$*"; }
fail()  { printf '  FAIL  %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1 ($3)"; else fail "$1: expected $2, got $3"; fi; }
json()  { python -c "import sys,json; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }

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

call() {  # $1 method, $2 path, $3 token (may be empty), $4 body (optional) -> prints "<status> <body>"
  local args=(-s -o "$BODY" -w '%{http_code}' -X "$1" "$BASE$2")
  [ -n "$3" ] && args+=(-H "Authorization: Bearer $3")
  [ -n "${4:-}" ] && args+=(-H "Content-Type: application/json" -d "$4")
  curl "${args[@]}"
  printf ' '; cat "$BODY"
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

presign() {  # $1 token, $2 building, $3 purpose, $4 content type, $5 size -> prints "<status> <body>"
  call POST /api/v1/uploads/presigned "$1" \
       "{\"buildingId\":\"$2\",\"purpose\":\"$3\",\"contentType\":\"$4\",\"sizeBytes\":$5}"
}

put_file() {  # $1 url, $2 content type, $3 file -> prints the status of the PUT
  curl -s -o "$WORK/put" -w '%{http_code}' -X PUT -H "Content-Type: $2" --data-binary "@$3" "$1"
}

get_status() {  # $1 url, $2 output file (optional) -> prints the status of the GET
  curl -s -o "${2:-$WORK/get}" -w '%{http_code}' "$1"
}

# A small JPEG (SOI, JFIF header, random payload, EOI): MinIO stores bytes, it does not decode the image.
python -c "import os,sys; open(sys.argv[1],'wb').write(b'\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00' + os.urandom(20000) + b'\xff\xd9')" "$WORK/photo.jpg"
python -c "import os,sys; open(sys.argv[1],'wb').write(os.urandom(30000))" "$WORK/bigger.jpg"
SIZE="$(wc -c < "$WORK/photo.jpg" | tr -d ' ')"

# ---------------------------------------------------------------------------------------------------------
step "1. Wait until the services and MinIO are up"
# shellcheck disable=SC2086
wait_started $SERVICES
check "MinIO is alive on this machine" 200 "$(curl -s -o /dev/null -w '%{http_code}' "$MINIO/minio/health/live")"
check "minio-init created the bucket of the photos" 0 \
      "$(docker compose exec -T minio sh -c "test -d '/data/$BUCKET'" >/dev/null 2>&1 && echo 0 || echo 1)"

step "2. Administrators A and B register a building each; resident R signs up"
read -r _ TOKEN_A <<<"$(sign_up_and_in /api/v1/authentication/sign-up "photo.admin.a.$RUN@rumi.dev" "Administradora A")"
read -r _ TOKEN_B <<<"$(sign_up_and_in /api/v1/authentication/sign-up "photo.admin.b.$RUN@rumi.dev" "Administrador B")"
BUILDING_A="$(register_building "$TOKEN_A" "Torre Fotos A $RUN")"
BUILDING_B="$(register_building "$TOKEN_B" "Torre Fotos B $RUN")"
TOKEN_A="$(token_with_building "$TOKEN_A" "$BUILDING_A")"
TOKEN_B="$(token_with_building "$TOKEN_B" "$BUILDING_B")"

step "3. A asks for a presigned URL for the photo of a damage"
response="$(presign "$TOKEN_A" "$BUILDING_A" DAMAGE_REPORT image/jpeg "$SIZE")"
check "POST /api/v1/uploads/presigned" 201 "${response%% *}"
printf '%s' "${response#* }" > "$WORK/upload.json"
UPLOAD_URL="$(json "d['uploadUrl']" < "$WORK/upload.json")"
PHOTO_URL="$(json "d['photoUrl']" < "$WORK/upload.json")"
READ_URL="$(json "d['readUrl']" < "$WORK/upload.json")"
OBJECT_KEY="$(json "d['objectKey']" < "$WORK/upload.json")"
check "the key is under the folder of the building" True \
      "$(python -c "import sys; print(sys.argv[1].startswith('buildings/$BUILDING_A/damage-reports/') and sys.argv[1].endswith('.jpg'))" "$OBJECT_KEY")"
check "the photoUrl is the stable address in MinIO" "$MINIO/$BUCKET/$OBJECT_KEY" \
      "$(printf '%s' "$PHOTO_URL" | sed 's#http://localhost:9000#'"$MINIO"'#')"
check "the upload URL lasts 5 minutes" True "$(python -c "import sys; print('X-Amz-Expires=300' in sys.argv[1])" "$UPLOAD_URL")"
check "the PUT must carry the signed Content-Type" image/jpeg "$(json "d['headers']['Content-Type']" < "$WORK/upload.json")"

step "4. The storage refuses what was not signed, then accepts the photo"
check "PUT of a file of another size" 403 "$(put_file "$UPLOAD_URL" image/jpeg "$WORK/bigger.jpg")"
check "PUT with another Content-Type" 403 "$(put_file "$UPLOAD_URL" image/png "$WORK/photo.jpg")"
check "PUT of the photo with the signed URL" 200 "$(put_file "$UPLOAD_URL" image/jpeg "$WORK/photo.jpg")"
check "the object is in MinIO" 0 \
      "$(docker compose exec -T minio sh -c "test -e '/data/$BUCKET/$OBJECT_KEY'" >/dev/null 2>&1 && echo 0 || echo 1)"

step "5. The bucket is private; the read URL serves the same bytes"
check "GET of the photoUrl without signature" 403 "$(get_status "$PHOTO_URL")"
check "GET of the read URL" 200 "$(get_status "$READ_URL" "$WORK/read.jpg")"
check "same bytes as the uploaded photo" True \
      "$(python -c "import sys; print(open(sys.argv[1],'rb').read() == open(sys.argv[2],'rb').read())" "$WORK/photo.jpg" "$WORK/read.jpg")"

step "6. A reports the damage with the photo; the report and the board answer a signed read URL"
response="$(call POST /api/v1/damage-reports "$TOKEN_A" "{\"buildingId\":\"$BUILDING_A\",\"description\":\"Crack in the ceiling of the lobby\",\"zone\":\"LOBBY\",\"photoUrl\":\"$PHOTO_URL\"}")"
check "POST /api/v1/damage-reports with the photoUrl" 201 "${response%% *}"
SIGNED="$(printf '%s' "${response#* }" | json "d['photoUrl']")"
check "the report answers a signed URL of the same object" True \
      "$(python -c "import sys; print(sys.argv[1].startswith(sys.argv[2] + '?') and 'X-Amz-Signature=' in sys.argv[1])" "$SIGNED" "$PHOTO_URL")"
check "the signed URL of the report opens the photo" 200 "$(get_status "$SIGNED")"
response="$(call GET "/api/v1/damage-reports/board?buildingId=$BUILDING_A" "$TOKEN_A")"
check "GET the damage board" 200 "${response%% *}"
check "the board answers the photo signed" True \
      "$(printf '%s' "${response#* }" | json "all('X-Amz-Signature=' in r['photoUrl'] for z in d['zones'] for g in z['groups'] for r in g['reports'])")"

step "7. Rules of the building and of the role"
check "B signs a photo for the building of A" 403 "$(presign "$TOKEN_B" "$BUILDING_A" DAMAGE_REPORT image/jpeg "$SIZE" | cut -d' ' -f1)"
check "B reports in its building with the photo of A" 400 \
      "$(call POST /api/v1/damage-reports "$TOKEN_B" "{\"buildingId\":\"$BUILDING_B\",\"description\":\"Borrowed photo\",\"zone\":\"LOBBY\",\"photoUrl\":\"$PHOTO_URL\"}" | cut -d' ' -f1)"
check "A signs the photo of an inspection finding" 201 "$(presign "$TOKEN_A" "$BUILDING_A" INSPECTION_FINDING image/png 1000 | cut -d' ' -f1)"
read -r _ TOKEN_R <<<"$(sign_up_and_in /api/v1/authentication/resident-sign-up "photo.res.$RUN@rumi.dev" "Residente R")"
check "a resident without the building signs a photo" 403 "$(presign "$TOKEN_R" "$BUILDING_A" DAMAGE_REPORT image/jpeg 1000 | cut -d' ' -f1)"
check "a GIF is not signed" 400 "$(presign "$TOKEN_A" "$BUILDING_A" DAMAGE_REPORT image/gif 1000 | cut -d' ' -f1)"
check "a photo larger than 5 MB is not signed" 400 "$(presign "$TOKEN_A" "$BUILDING_A" DAMAGE_REPORT image/jpeg 5242881 | cut -d' ' -f1)"
check "without a token" 401 "$(presign '' "$BUILDING_A" DAMAGE_REPORT image/jpeg 1000 | cut -d' ' -f1)"

printf '\n%s failed check(s)\n' "$FAILURES"
exit "$FAILURES"
