#!/usr/bin/env bash
# Crée les ressources AWS du contrat dans Floci. IDEMPOTENT : peut être relancé sans erreur.
# Exécuté par le service `init` (image amazon/aws-cli) avec AWS_ENDPOINT_URL=http://floci:4566.
set -euo pipefail

BUCKET_NAME="${BUCKET_NAME:-uploads}"
QUEUE_NAME="${QUEUE_NAME:-jobs}"
DLQ_NAME="${QUEUE_NAME}-dlq"
TABLE_NAME="${TABLE_NAME:-results}"
MAX_RECEIVE_COUNT=3

# En mode Swarm, les identifiants arrivent par Docker secrets (comme pour l'API et le worker)
[ -f /run/secrets/aws_access_key_id ] && AWS_ACCESS_KEY_ID="$(cat /run/secrets/aws_access_key_id)"
[ -f /run/secrets/aws_secret_access_key ] && AWS_SECRET_ACCESS_KEY="$(cat /run/secrets/aws_secret_access_key)"
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_PAGER=""

echo "==> Attente de Floci sur ${AWS_ENDPOINT_URL}"
for _ in $(seq 1 30); do
  aws s3api list-buckets >/dev/null 2>&1 && break
  sleep 2
done

# --- S3 : bucket ---
# head-bucket réussit si le bucket existe déjà : on ne le recrée pas.
if aws s3api head-bucket --bucket "$BUCKET_NAME" >/dev/null 2>&1; then
  echo "==> Bucket ${BUCKET_NAME} : déjà présent"
else
  echo "==> Bucket ${BUCKET_NAME} : création"
  aws s3api create-bucket --bucket "$BUCKET_NAME" >/dev/null   # us-east-1 : pas de LocationConstraint
fi

# --- SQS : DLQ puis queue principale ---
# get_or_create_queue <nom> : affiche l'URL de la queue, en la créant si besoin.
get_or_create_queue() {
  local url
  if url=$(aws sqs get-queue-url --queue-name "$1" --query QueueUrl --output text 2>/dev/null); then
    echo "==> Queue $1 : déjà présente" >&2
  else
    echo "==> Queue $1 : création" >&2
    url=$(aws sqs create-queue --queue-name "$1" --query QueueUrl --output text)
  fi
  echo "$url"
}

DLQ_URL=$(get_or_create_queue "$DLQ_NAME")
DLQ_ARN=$(aws sqs get-queue-attributes --queue-url "$DLQ_URL" \
  --attribute-names QueueArn --query Attributes.QueueArn --output text)

QUEUE_URL=$(get_or_create_queue "$QUEUE_NAME")

# La RedrivePolicy est une chaîne JSON placée dans une map JSON, d'où les \" échappés.
# set-queue-attributes écrase la valeur : relancer le script donne toujours le même état.
ATTRIBUTES=$(cat <<JSON
{"RedrivePolicy": "{\"deadLetterTargetArn\":\"${DLQ_ARN}\",\"maxReceiveCount\":\"${MAX_RECEIVE_COUNT}\"}"}
JSON
)
echo "==> Queue ${QUEUE_NAME} : RedrivePolicy -> ${DLQ_NAME} (maxReceiveCount=${MAX_RECEIVE_COUNT})"
aws sqs set-queue-attributes --queue-url "$QUEUE_URL" --attributes "$ATTRIBUTES"

# --- DynamoDB : table results ---
if aws dynamodb describe-table --table-name "$TABLE_NAME" >/dev/null 2>&1; then
  echo "==> Table ${TABLE_NAME} : déjà présente"
else
  echo "==> Table ${TABLE_NAME} : création"
  aws dynamodb create-table \
    --table-name "$TABLE_NAME" \
    --attribute-definitions AttributeName=job_id,AttributeType=S \
    --key-schema AttributeName=job_id,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST >/dev/null
fi
aws dynamodb wait table-exists --table-name "$TABLE_NAME"   # attend le statut ACTIVE
echo "==> Table ${TABLE_NAME} : active"

echo "==> Init terminée"
