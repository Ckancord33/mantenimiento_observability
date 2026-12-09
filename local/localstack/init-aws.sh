#!/bin/bash
# Creates the same messaging setup used with MS Vehiculos: an SNS FIFO topic subscribed by an
# SQS FIFO queue with raw message delivery. LocalStack runs this script once it is ready.
set -euo pipefail

TOPIC_ARN=$(awslocal sns create-topic --name fleetops-maintenance-events.fifo \
  --attributes FifoTopic=true --query TopicArn --output text)

QUEUE_URL=$(awslocal sqs create-queue --queue-name vehicles-maintenance.fifo \
  --attributes FifoQueue=true --query QueueUrl --output text)
QUEUE_ARN=$(awslocal sqs get-queue-attributes --queue-url "$QUEUE_URL" \
  --attribute-names QueueArn --query Attributes.QueueArn --output text)

awslocal sns subscribe --topic-arn "$TOPIC_ARN" --protocol sqs \
  --notification-endpoint "$QUEUE_ARN" --attributes RawMessageDelivery=true

echo "SNS topic: $TOPIC_ARN -> SQS queue: $QUEUE_URL"
