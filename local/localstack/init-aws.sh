#!/bin/bash
# Messaging topology of the local mode. LocalStack runs this script every time it starts; every
# command is idempotent, so the demo can also run it again to recreate a deleted topic.
#
#   MS Incidentes ──SNS── fleetops-incident-events ──SQS── fleetops-maintenance-incidents ──▶ Mantenimiento
#                                                               └─(3 fallos)─▶ fleetops-maintenance-incidents-dlq
#
#   Mantenimiento ──SNS FIFO── fleetops-maintenance-events.fifo
#                     ├─ filtro event_type ─▶ vehicles-maintenance.fifo       (MS Vehiculos)
#                     ├─ filtro event_type ─▶ notifications-maintenance.fifo  (MS Notificaciones)
#                     └─ filtro event_type ─▶ identity-technicians.fifo       (dueño del User Pool de Cognito)
#
# "init-aws.sh restore-maintenance-topic" solo recrea el topic de Mantenimiento y sus tres
# suscripciones (las colas ya existen). Es rapido a proposito: la demo de caida de SNS lo usa y un
# mensaje publicado antes de que existan las suscripciones no llega a esas colas.
set -euo pipefail

REGION=us-east-2
export AWS_DEFAULT_REGION=$REGION

VEHICLES_FILTER='[\"maintenance_completed_event\",\"com.fleetops.mantenimiento.preventivo.requerido\"]'
NOTIFICATIONS_FILTER='[\"maintenance_technician_assigned_event\"]'
IDENTITY_FILTER='[\"maintenance_technician_registered_event\"]'

fifo_subscription_attributes() {
  echo "{\"RawMessageDelivery\":\"true\",\"FilterPolicy\":\"{\\\"event_type\\\":$1}\"}"
}

if [ "${1:-}" = "restore-maintenance-topic" ]; then
  TOPIC_ARN=$(awslocal sns create-topic --name fleetops-maintenance-events.fifo \
    --attributes FifoTopic=true,ContentBasedDeduplication=false --query TopicArn --output text)
  for pair in "vehicles-maintenance.fifo:$VEHICLES_FILTER" "notifications-maintenance.fifo:$NOTIFICATIONS_FILTER" \
              "identity-technicians.fifo:$IDENTITY_FILTER"; do
    awslocal sns subscribe --topic-arn "$TOPIC_ARN" --protocol sqs \
      --notification-endpoint "arn:aws:sqs:$REGION:000000000000:${pair%%:*}" \
      --attributes "$(fifo_subscription_attributes "${pair#*:}")" >/dev/null
  done
  echo "Topic de Mantenimiento restaurado: $TOPIC_ARN"
  exit 0
fi

queue_arn() {
  awslocal sqs get-queue-attributes --queue-url "$1" --attribute-names QueueArn \
    --query Attributes.QueueArn --output text
}

# Subscribes a queue to a topic only once (subscribe is idempotent only with the same attributes).
subscribe() {
  local topic_arn=$1 queue_arn=$2 attributes=$3
  if ! awslocal sns list-subscriptions-by-topic --topic-arn "$topic_arn" \
      --query 'Subscriptions[].Endpoint' --output text | tr '\t' '\n' | grep -qx "$queue_arn"; then
    awslocal sns subscribe --topic-arn "$topic_arn" --protocol sqs \
      --notification-endpoint "$queue_arn" --attributes "$attributes" >/dev/null
  fi
}

# ---------------------------------------------------------------------------------------------
# Entrada: incidentes reportados (HU-04). Topic estandar sin raw delivery: el mensaje llega con el
# sobre de SNS, igual que en AWS, y el parser del servicio lo desenvuelve.
# ---------------------------------------------------------------------------------------------
INCIDENT_TOPIC_ARN=$(awslocal sns create-topic --name fleetops-incident-events --query TopicArn --output text)

DLQ_URL=$(awslocal sqs create-queue --queue-name fleetops-maintenance-incidents-dlq --query QueueUrl --output text)
DLQ_ARN=$(queue_arn "$DLQ_URL")

INCIDENT_QUEUE_URL=$(awslocal sqs create-queue --queue-name fleetops-maintenance-incidents \
  --attributes "{\"VisibilityTimeout\":\"10\",\"RedrivePolicy\":\"{\\\"deadLetterTargetArn\\\":\\\"$DLQ_ARN\\\",\\\"maxReceiveCount\\\":\\\"3\\\"}\"}" \
  --query QueueUrl --output text)
subscribe "$INCIDENT_TOPIC_ARN" "$(queue_arn "$INCIDENT_QUEUE_URL")" '{}'

# ---------------------------------------------------------------------------------------------
# Salida: eventos de Mantenimiento. Cada consumidor recibe solo sus tipos (filtro por el atributo
# event_type que pone el relay del outbox), con raw delivery como en AWS.
# ---------------------------------------------------------------------------------------------
TOPIC_ARN=$(awslocal sns create-topic --name fleetops-maintenance-events.fifo \
  --attributes FifoTopic=true,ContentBasedDeduplication=false --query TopicArn --output text)

fifo_consumer() {
  local queue_name=$1 filter=$2
  local url
  url=$(awslocal sqs create-queue --queue-name "$queue_name" --attributes FifoQueue=true \
    --query QueueUrl --output text)
  subscribe "$TOPIC_ARN" "$(queue_arn "$url")" "$(fifo_subscription_attributes "$filter")"
}

fifo_consumer vehicles-maintenance.fifo "$VEHICLES_FILTER"
fifo_consumer notifications-maintenance.fifo "$NOTIFICATIONS_FILTER"
fifo_consumer identity-technicians.fifo "$IDENTITY_FILTER"

echo "Incidentes: $INCIDENT_TOPIC_ARN -> fleetops-maintenance-incidents (DLQ tras 3 intentos)"
echo "Mantenimiento: $TOPIC_ARN -> vehicles / notifications / identity (filtrado por event_type)"
