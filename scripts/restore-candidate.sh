#!/usr/bin/env bash
# Puts a deleted scholar login back on the candidate list.
# Runs on the GitHub runner while the database is public, and inside CodeBuild after.
# Needs DB_HOST, DB_PORT, DB_NAME, DB_USER, DB_PASSWORD and EMAIL.
set -euo pipefail

: "${DB_HOST:?}" "${DB_PORT:?}" "${DB_NAME:?}" "${DB_USER:?}" "${DB_PASSWORD:?}"
EMAIL="${EMAIL:?EMAIL is required}"

if [[ ! "$EMAIL" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
  echo "ERROR: Invalid email format" >&2
  exit 1
fi

export PGPASSWORD="$DB_PASSWORD"
export PGSSLMODE="${PGSSLMODE:-require}"
# Email already matched the pattern above, so it cannot break out of this literal.
QUOTED="${EMAIL//\'/\'\'}"

echo "Looking up ${EMAIL}"
psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -c \
  "SELECT u.id, u.email, u.name, u.user_type, s.id AS scholar_id, s.program_stage FROM \"user\" u LEFT JOIN scholars s ON s.user_id = u.id WHERE lower(trim(u.email)) = lower(trim('${QUOTED}'));"

echo "Restoring as a Prep Year candidate when the login exists and the profile does not"
# -q drops the "INSERT 0 n" tag that -tA still prints, so empty means nothing inserted.
RESTORED=$(psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -qtA -c \
  "INSERT INTO scholars (user_id, status, program, year, university, start_date, program_stage) SELECT u.id, 'active', 'TBD', 'TBD', 'TBD', NOW(), 'prep_year' FROM \"user\" u WHERE lower(trim(u.email)) = lower(trim('${QUOTED}')) AND u.user_type = 'scholar' AND NOT EXISTS (SELECT 1 FROM scholars s WHERE s.user_id = u.id) RETURNING id;")
if [ -z "$RESTORED" ]; then
  echo "ERROR: nothing was restored. The account is missing, is not a scholar, or already has a profile." >&2
  exit 1
fi
echo "Restored scholar id: ${RESTORED}"
