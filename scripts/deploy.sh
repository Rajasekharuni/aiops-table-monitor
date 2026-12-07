#!/usr/bin/env bash
# ==============================================================================
# Deployment Script: AIOps Generic Table Activity Monitor
# ==============================================================================
# Deploys the Lambda monitor, IAM role, SSM parameters, SNS topics,
# and EventBridge cron scheduler using AWS CLI.
#
# Prerequisites:
#   - AWS CLI configured with administrator or deployment credentials
#   - Python 3.10+ and pip installed
# ==============================================================================

set -euo pipefail

# Configuration Defaults (override via env variables)
AWS_REGION="${AWS_REGION:-us-east-1}"
AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ENVIRONMENT="${ENVIRONMENT:-prod}"

TABLE_NAME="${TABLE_NAME:-Table_Transactions}"
DATABASE_NAME="${DATABASE_NAME:-analytics_db}"
TIMESTAMP_COLUMN="${TIMESTAMP_COLUMN:-created_at}"
ATHENA_WORKGROUP="${ATHENA_WORKGROUP:-primary}"
ATHENA_OUTPUT_S3="${ATHENA_OUTPUT_S3:-s3://aiops-table-monitor-athena-${AWS_ACCOUNT_ID}-${AWS_REGION}/}"

FUNCTION_NAME="aiops-${TABLE_NAME,,}-monitor"
ROLE_NAME="${FUNCTION_NAME}-role"
POLICY_NAME="${FUNCTION_NAME}-policy"

SNS_ALERT_TOPIC_NAME="aiops-${TABLE_NAME,,}-alerts"
SNS_ESCALATE_TOPIC_NAME="aiops-${TABLE_NAME,,}-escalations"
SCHEDULE_NAME="aiops-${TABLE_NAME,,}-hourly-trigger"

SSM_STATE_PARAM="/aiops/${TABLE_NAME,,}/state"
SSM_API_KEY_PARAM="/aiops/anthropic-api-key"

echo "=========================================================================="
echo "Deploying AIOps Table Monitor for: ${TABLE_NAME}"
echo "Region: ${AWS_REGION} | Account: ${AWS_ACCOUNT_ID}"
echo "=========================================================================="

# 1. Create S3 Bucket for Athena Query Results if it doesn't exist
S3_BUCKET_NAME="aiops-table-monitor-athena-${AWS_ACCOUNT_ID}-${AWS_REGION}"
if ! aws s3api head-bucket --bucket "${S3_BUCKET_NAME}" 2>/dev/null; then
    echo "Creating S3 bucket for Athena results: ${S3_BUCKET_NAME}..."
    if [ "${AWS_REGION}" = "us-east-1" ]; then
        aws s3api create-bucket --bucket "${S3_BUCKET_NAME}" --region "${AWS_REGION}"
    else
        aws s3api create-bucket --bucket "${S3_BUCKET_NAME}" --region "${AWS_REGION}" \
            --create-bucket-configuration LocationConstraint="${AWS_REGION}"
    fi
    aws s3api put-bucket-encryption --bucket "${S3_BUCKET_NAME}" \
        --server-side-encryption-configuration '{"Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]}'
fi

# 2. Create SNS Topics for Alert and Escalation
echo "Ensuring SNS topics exist..."
SNS_ALERT_ARN=$(aws sns create-topic --name "${SNS_ALERT_TOPIC_NAME}" --region "${AWS_REGION}" --query TopicArn --output text)
SNS_ESCALATE_ARN=$(aws sns create-topic --name "${SNS_ESCALATE_TOPIC_NAME}" --region "${AWS_REGION}" --query TopicArn --output text)
echo "  • Ops Alert Topic ARN      : ${SNS_ALERT_ARN}"
echo "  • Escalation Topic ARN     : ${SNS_ESCALATE_ARN}"

# 3. Create SSM State Parameter if not present
if ! aws ssm get-parameter --name "${SSM_STATE_PARAM}" --region "${AWS_REGION}" 2>/dev/null; then
    echo "Initializing SSM state parameter: ${SSM_STATE_PARAM}..."
    aws ssm put-parameter \
        --name "${SSM_STATE_PARAM}" \
        --value '{"status": "OK", "consecutive_breaches": 0, "incident_started_at": null}' \
        --type "String" \
        --region "${AWS_REGION}"
fi

# Prompt for Anthropic API key if not yet in SSM
if ! aws ssm get-parameter --name "${SSM_API_KEY_PARAM}" --region "${AWS_REGION}" 2>/dev/null; then
    if [ -n "${ANTHROPIC_API_KEY:-}" ]; then
        echo "Storing ANTHROPIC_API_KEY in SSM Parameter Store (${SSM_API_KEY_PARAM})..."
        aws ssm put-parameter \
            --name "${SSM_API_KEY_PARAM}" \
            --value "${ANTHROPIC_API_KEY}" \
            --type "SecureString" \
            --region "${AWS_REGION}"
    else
        echo "[WARNING] ${SSM_API_KEY_PARAM} does not exist in SSM."
        echo "Run: aws ssm put-parameter --name \"${SSM_API_KEY_PARAM}\" --value \"<your-key>\" --type SecureString"
    fi
fi

# 4. Build Lambda Deployment Package
BUILD_DIR=$(mktemp -d)
trap 'rm -rf "${BUILD_DIR}"' EXIT

echo "Packaging Lambda artifacts in ${BUILD_DIR}..."
cp lambda/monitor.py "${BUILD_DIR}/"
cp lambda/claude_analyzer.py "${BUILD_DIR}/"
cp lambda/sanitizer.py "${BUILD_DIR}/"
cp lambda/langfuse_tracer.py "${BUILD_DIR}/"

pip install -r lambda/requirements.txt -t "${BUILD_DIR}" --platform manylinux2014_x86_64 --only-binary=:all: --quiet || \
pip install -r lambda/requirements.txt -t "${BUILD_DIR}" --quiet

(cd "${BUILD_DIR}" && zip -r -q "${OLDPWD}/function.zip" .)
echo "Created package: function.zip ($(du -h function.zip | cut -f1))"

# 5. Create IAM Role and Least-Privilege Policy
TRUST_POLICY='{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"Service": "lambda.amazonaws.com"},
      "Action": "sts:AssumeRole"
    }
  ]
}'

if ! aws iam get-role --role-name "${ROLE_NAME}" 2>/dev/null; then
    echo "Creating IAM Role: ${ROLE_NAME}..."
    aws iam create-role --role-name "${ROLE_NAME}" --assume-role-policy-document "${TRUST_POLICY}"
    sleep 5
fi

POLICY_DOC=$(cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "logs:CreateLogGroup",
        "logs:CreateLogStream",
        "logs:PutLogEvents",
        "logs:FilterLogEvents"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "ssm:GetParameter",
        "ssm:PutParameter"
      ],
      "Resource": [
        "arn:aws:ssm:${AWS_REGION}:${AWS_ACCOUNT_ID}:parameter${SSM_STATE_PARAM}",
        "arn:aws:ssm:${AWS_REGION}:${AWS_ACCOUNT_ID}:parameter${SSM_API_KEY_PARAM}"
      ]
    },
    {
      "Effect": "Allow",
      "Action": [
        "sns:Publish"
      ],
      "Resource": [
        "${SNS_ALERT_ARN}",
        "${SNS_ESCALATE_ARN}"
      ]
    },
    {
      "Effect": "Allow",
      "Action": [
        "athena:StartQueryExecution",
        "athena:GetQueryExecution",
        "athena:GetQueryResults"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "glue:GetTable",
        "glue:GetPartitions",
        "glue:GetDatabase"
      ],
      "Resource": "*"
    },
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetBucketLocation",
        "s3:GetObject",
        "s3:ListBucket",
        "s3:PutObject"
      ],
      "Resource": [
        "arn:aws:s3:::${S3_BUCKET_NAME}",
        "arn:aws:s3:::${S3_BUCKET_NAME}/*"
      ]
    }
  ]
}
EOF
)

echo "Applying IAM permissions..."
aws iam put-role-policy \
    --role-name "${ROLE_NAME}" \
    --policy-name "${POLICY_NAME}" \
    --policy-document "${POLICY_DOC}"

ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${ROLE_NAME}"
sleep 10

# 6. Create or Update Lambda Function
ENV_VARS="Variables={TABLE_NAME=${TABLE_NAME},DATABASE_NAME=${DATABASE_NAME},TIMESTAMP_COLUMN=${TIMESTAMP_COLUMN},ATHENA_WORKGROUP=${ATHENA_WORKGROUP},ATHENA_OUTPUT_S3=s3://${S3_BUCKET_NAME}/,SSM_STATE_PARAM=${SSM_STATE_PARAM},SSM_API_KEY_PARAM=${SSM_API_KEY_PARAM},SNS_ALERT_TOPIC_ARN=${SNS_ALERT_ARN},SNS_ESCALATE_TOPIC_ARN=${SNS_ESCALATE_ARN},THRESHOLD_MIN_RECORDS=0,ESCALATION_HOURS=2}"

if aws lambda get-function --function-name "${FUNCTION_NAME}" --region "${AWS_REGION}" 2>/dev/null; then
    echo "Updating existing Lambda code..."
    aws lambda update-function-code \
        --function-name "${FUNCTION_NAME}" \
        --zip-file "fileb://function.zip" \
        --region "${AWS_REGION}"
    
    echo "Updating Lambda environment configuration..."
    aws lambda update-function-configuration \
        --function-name "${FUNCTION_NAME}" \
        --timeout 120 \
        --memory-size 256 \
        --environment "${ENV_VARS}" \
        --region "${AWS_REGION}"
else
    echo "Creating new Lambda function: ${FUNCTION_NAME}..."
    aws lambda create-function \
        --function-name "${FUNCTION_NAME}" \
        --runtime python3.11 \
        --role "${ROLE_ARN}" \
        --handler monitor.lambda_handler \
        --timeout 120 \
        --memory-size 256 \
        --zip-file "fileb://function.zip" \
        --environment "${ENV_VARS}" \
        --region "${AWS_REGION}"
fi

# Clean up zip
rm -f function.zip

# 7. Create EventBridge Scheduler / CloudWatch Rule (Hourly at :15 past the hour)
LAMBDA_ARN="arn:aws:lambda:${AWS_REGION}:${AWS_ACCOUNT_ID}:function:${FUNCTION_NAME}"
echo "Configuring EventBridge Hourly Trigger..."

aws events put-rule \
    --name "${SCHEDULE_NAME}" \
    --schedule-expression "cron(15 * * * ? *)" \
    --description "Triggers ${FUNCTION_NAME} at 15 minutes past every hour" \
    --region "${AWS_REGION}"

aws lambda add-permission \
    --function-name "${FUNCTION_NAME}" \
    --statement-id "EventBridgeInvoke-${SCHEDULE_NAME}" \
    --action "lambda:InvokeFunction" \
    --principal events.amazonaws.com \
    --source-arn "arn:aws:events:${AWS_REGION}:${AWS_ACCOUNT_ID}:rule/${SCHEDULE_NAME}" \
    --region "${AWS_REGION}" 2>/dev/null || true

aws events put-targets \
    --rule "${SCHEDULE_NAME}" \
    --targets "Id"="1","Arn"="${LAMBDA_ARN}" \
    --region "${AWS_REGION}"

echo "=========================================================================="
echo "Deployment Complete!"
echo "Lambda Function : ${FUNCTION_NAME}"
echo "Schedule        : Every hour at :15 UTC (cron(15 * * * ? *))"
echo "Alert Topic     : ${SNS_ALERT_ARN}"
echo "Escalate Topic  : ${SNS_ESCALATE_ARN}"
echo "=========================================================================="
