#!/usr/bin/env bash
# Turns on RDS encryption at rest for one environment (ASH-128).
#
# RDS cannot encrypt an existing instance. This pauses the API, renames the
# unencrypted instance out of the way (it keeps running as the rollback),
# snapshots it, copies the snapshot with the aws/rds KMS key, and restores the
# copy under the original identifier. The endpoint, DB_HOST, and security group
# rules stay the same.
#
# The API is down from step 1 until the final terraform apply finishes.
# Needs AWS credentials in the environment (Terraform cannot read `aws login`
# sessions, so export them first):
#   eval "$(aws configure export-credentials --profile ashinaga --format env)"
#   unset AWS_PROFILE
#   infra/scripts/encrypt-rds.sh test
set -euo pipefail

ENVIRONMENT="${1:?environment (test or prod)}"
case "$ENVIRONMENT" in test|prod) ;; *) echo "Unknown environment: $ENVIRONMENT" >&2; exit 1 ;; esac

export AWS_REGION="${AWS_REGION:-eu-west-3}"
ID="ashinaga-postgres-${ENVIRONMENT}"
OLD="${ID}-unencrypted"
STAMP=$(date -u +%Y%m%d-%H%M)
SNAP="${ID}-pre-encryption-${STAMP}"
ENC="${ID}-encrypted-${STAMP}"
SERVICE="ashinaga-api-${ENVIRONMENT}"
TF_DIR="$(cd "$(dirname "$0")/../accounts/${ENVIRONMENT}" && pwd)"

log() { printf '\n[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

service_status() {
  aws apprunner describe-service --service-arn "$SERVICE_ARN" --query 'Service.Status' --output text
}

wait_service() {
  local want="$1"
  for _ in $(seq 1 90); do
    local s; s=$(service_status)
    [ "$s" = "$want" ] && return 0
    echo "  App Runner: $s"
    sleep 20
  done
  echo "App Runner did not reach $want" >&2
  exit 1
}

rollback_help() {
  cat >&2 <<EOF

Stopped before finishing. The unencrypted database is still running as ${OLD}.
To roll back:
  1. If ${ID} was created, delete it (or rename it aside).
  2. aws rds modify-db-instance --db-instance-identifier ${OLD} --new-db-instance-identifier ${ID} --apply-immediately
  3. cd ${TF_DIR} && terraform import aws_db_instance.postgres ${ID}
  4. aws apprunner resume-service --service-arn ${SERVICE_ARN:-<arn>} (if paused)
EOF
}

SERVICE_ARN=$(aws apprunner list-services --query "ServiceSummaryList[?ServiceName=='${SERVICE}'].ServiceArn" --output text)
[ -n "$SERVICE_ARN" ] && [ "$SERVICE_ARN" != "None" ] || { echo "App Runner service ${SERVICE} not found" >&2; exit 1; }

log "Preflight"
ENCRYPTED=$(aws rds describe-db-instances --db-instance-identifier "$ID" --query 'DBInstances[0].StorageEncrypted' --output text)
if [ "$ENCRYPTED" = "True" ]; then echo "${ID} is already encrypted. Nothing to do."; exit 0; fi
if aws rds describe-db-instances --db-instance-identifier "$OLD" >/dev/null 2>&1; then
  echo "${OLD} already exists. Finish or clean up the previous run first." >&2; exit 1
fi
[ "$(service_status)" = "RUNNING" ] || { echo "App Runner ${SERVICE} is not RUNNING (deploy in progress?)" >&2; exit 1; }
(cd "$TF_DIR" && terraform init -input=false >/dev/null)
(cd "$TF_DIR" && terraform state show aws_db_instance.postgres >/dev/null)

cat <<EOF

About to encrypt ${ID}. The ${ENVIRONMENT} API will be DOWN until this finishes.
  snapshot:  ${SNAP}
  encrypted: ${ENC}
  rollback:  ${OLD} (kept running)
EOF
read -r -p "Type '${ENVIRONMENT}' to continue: " CONFIRM
[ "$CONFIRM" = "$ENVIRONMENT" ] || { echo "Aborted."; exit 1; }
trap rollback_help ERR

log "1/6 Pausing App Runner so nothing writes after the snapshot"
aws apprunner pause-service --service-arn "$SERVICE_ARN" >/dev/null
wait_service PAUSED

log "2/6 Renaming ${ID} to ${OLD}"
aws rds modify-db-instance --db-instance-identifier "$ID" --new-db-instance-identifier "$OLD" --apply-immediately >/dev/null
for _ in $(seq 1 60); do
  aws rds describe-db-instances --db-instance-identifier "$OLD" >/dev/null 2>&1 && break
  sleep 10
done
aws rds wait db-instance-available --db-instance-identifier "$OLD"

log "3/6 Snapshotting ${OLD} as ${SNAP}"
aws rds create-db-snapshot --db-instance-identifier "$OLD" --db-snapshot-identifier "$SNAP" >/dev/null
aws rds wait db-snapshot-available --db-snapshot-identifier "$SNAP"

# The old hostname is gone, so the resumed API cannot write anywhere.
# Resuming now lets it be RUNNING again by the time Terraform updates it.
log "4/6 Resuming App Runner (API still has no database until step 6)"
aws apprunner resume-service --service-arn "$SERVICE_ARN" >/dev/null

log "5/6 Copying ${SNAP} to ${ENC} with the aws/rds KMS key"
aws rds copy-db-snapshot --source-db-snapshot-identifier "$SNAP" --target-db-snapshot-identifier "$ENC" --kms-key-id alias/aws/rds >/dev/null
aws rds wait db-snapshot-available --db-snapshot-identifier "$ENC"
wait_service RUNNING

log "6/6 Restoring ${ENC} as ${ID} with Terraform"
(cd "$TF_DIR" && terraform state rm aws_db_instance.postgres)
# Interactive: review the plan, then type yes.
(cd "$TF_DIR" && terraform apply \
  -var "db_storage_encrypted=true" \
  -var "db_restore_snapshot_identifier=${ENC}")
trap - ERR

log "Done"
aws rds describe-db-instances --db-instance-identifier "$ID" \
  --query 'DBInstances[0].{id:DBInstanceIdentifier,status:DBInstanceStatus,encrypted:StorageEncrypted,public:PubliclyAccessible}' --output table
cat <<EOF

Set these in infra/accounts/${ENVIRONMENT}/terraform.tfvars so plans stay clean:
  db_storage_encrypted           = true
  db_restore_snapshot_identifier = "${ENC}"

Keep ${OLD} until the encrypted database is verified, then delete it
(disable deletion protection first on prod). Keep ${SNAP} and ${ENC}.
EOF
