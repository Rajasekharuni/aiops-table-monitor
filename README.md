# AWS Claude AIOps Table Activity Monitor

An automated, cost-efficient Site Reliability Engineering (SRE) and AIOps pipeline that monitors transaction ingestion health across mission-critical database tables (e.g. `Table_Transactions`). 

It detects silent ingestion drops, dispatches **Ops Alerts after 1 hour of zero records**, escalates to **Management after 2 consecutive hours**, and enriches notifications with **Claude AI root-cause diagnostics and triage action plans**.

---

## Architecture Overview

```
 ┌────────────────────────┐
 │  EventBridge Scheduler │ (Every hour at :15 UTC)
 └───────────┬────────────┘
             │
             ▼
 ┌────────────────────────┐       Queries hourly count       ┌────────────────────────┐
 │   AWS Lambda Monitor   │ ────────────────────────────────►│   Amazon Athena / S3   │
 │   (Deterministic Rule  │◄──────────────────────────────── │  (Table_Transactions)  │
 │         Engine)        │
 └─────┬────────────┬─────┘
       │            │
       │            │ If 0 records detected:
       │            │ Fetches recent error logs
       │            ▼
       │     ┌────────────────────────┐
       │     │ CloudWatch Logs Filter │
       │     └──────────┬─────────────┘
       │                │
       │                ▼
       │     ┌────────────────────────┐
       │     │  Local PII Sanitizer   │ (Redacts JWTs, Bearer tokens,
       │     └──────────┬─────────────┘  passwords, emails, phone numbers)
       │                │
       │                ▼
       │     ┌────────────────────────┐
       │     │   Claude AI Analyzer   │ (Generates root-cause diagnosis
       │     │ (Sonnet 3.7 / Haiku)   │  & 2-3 immediate triage checks)
       │     └──────────┬─────────────┘
       │                │
       │                ├────────────────────────────────────────┐
       │                ▼                                        ▼
       ▼     ┌────────────────────────┐              ┌────────────────────────┐
 ┌───────────┤  SSM Parameter Store   │              │   Langfuse Dashboard   │ (LLM traces, latency,
 │           │ (Consecutive breaches) │              │   (OpenTelemetry)      │  prompts & token usage)
 │           └──────────┬─────────────┘              └────────────────────────┘
 │                      │
 └──────────────────────┼────────────────────────────────────────┐
                        ▼                                        ▼
             ┌────────────────────────┐              ┌────────────────────────┐
             │    SNS: Ops Alerts     │              │  SNS: Escalations      │
             │ (Triggered on Hour 1)  │              │ (Triggered on Hour 2)  │
             └────────────────────────┘              └────────────────────────┘
```

---

## Key Design Principles

1. **Deterministic Alerting (Code Decides, AI Enriches)**:
   - Claude **never** decides whether to alert or escalate. All alerting, state transitions, and escalation thresholds are strictly governed by deterministic Python logic.
   - If the LLM API is unavailable or times out, alerts and escalations still dispatch with raw telemetry.
2. **Strict Escalation SLA**:
   - **Hour 1 Breach (0 records)**: Dispatches a **Level 1 Ops Alert** with Claude's technical root cause diagnosis and 3 actionable verification checks.
   - **Hour 2 Breach (0 records)**: Escalates to **Level 2 Manager Escalation** (Ops + Managers) with executive impact analysis.
   - **Recovery**: When record counts return to normal, an automated **Incident Resolved** notification is broadcast to both Ops and Management with the total outage duration.
3. **Local PII & Credential Masking**:
   - Application logs often contain sensitive data. Before any log excerpt is passed to Claude, regex sanitization strips Bearer tokens, JWTs, API keys, passwords, email addresses, phone numbers, and payment details locally inside Lambda.
4. **Cost Optimized Architecture**:
   - Claude is invoked **only** during alert state changes (not during normal healthy hours).
   - Uses AWS CloudWatch Logs `FilterLogEvents` with zero-cost filter patterns, avoiding expensive CloudWatch Insights per-GB scanning charges.
   - Persistent state is stored in AWS Systems Manager (SSM) Parameter Store standard tier (free).
   - Total operational cost: **~$0.10/month** idle, plus **~$0.05–$0.10 per incident**.

---

## Incident Lifecycle & Notification Matrix

| Consecutive Breach | State | Target Audience | Claude Invoked? | Email Subject Example |
| :--- | :--- | :--- | :---: | :--- |
| **0 Hours** | `OK` | None (Healthy) | No | *(None)* |
| **1 Hour** | `BREACH_LEVEL_1` | Operations Team | Yes | `[ALERT] Table_Transactions Zero Records Detected (1 Hour Outage)` |
| **2 Hours** | `ESCALATED` | Managers & Ops | Yes | `[ESCALATION] Table_Transactions Zero Records Detected (2 Hours Outage)` |
| **> 2 Hours** | `ESCALATED` | Operations Team | No (Telemetry only) | `[BREACH CONTINUING] Table_Transactions Still Inactive (3h)` |
| **Recovery** | `OK` | Managers & Ops | No | `[RESOLVED] Table_Transactions Ingestion Restored (Outage: 2h 15m)` |

---

## Sample Incident Notification (Level 1 Alert)

```email
======================================================================
AIOPS ALERT: LEVEL 1 - OPS ALERT
======================================================================
Target Table       : Table_Transactions
Breach Description : Zero records ingested in monitored window
Current Hour Count : 0 (Expected: > 0)
Consecutive Outage : 1 hour(s)
Incident Started At: 2026-11-25 15:00:00 UTC
Timestamp (UTC)    : 2026-11-25 16:32:58 UTC

----------------------------------------------------------------------
HOURLY INGESTION TREND (PAST 6 HOURS)
----------------------------------------------------------------------
  • 2026-11-25 15:00:00 UTC: 0 records
  • 2026-11-25 14:00:00 UTC: 1,420 records
  • 2026-11-25 13:00:00 UTC: 1,395 records
  • 2026-11-25 12:00:00 UTC: 1,510 records
  • 2026-11-25 11:00:00 UTC: 1,280 records
  • 2026-11-25 10:00:00 UTC: 1,465 records

----------------------------------------------------------------------
CLAUDE AIOPS ROOT-CAUSE DIAGNOSIS & ACTION PLAN
----------------------------------------------------------------------
SUMMARY: Ingestion into Table_Transactions collapsed from ~1,400 records/hr to 0 starting 15:00 UTC.

LIKELY CAUSES:
1. Database connection pool exhaustion (HikariPool timeout with 85 threads waiting).
2. Consumer partition eviction (Kafka CommitFailedException triggered by prolonged write latency).
3. Upstream queue stall resulting in zero message acknowledgments.

IMMEDIATE TRIAGE:
1. Inspect database connection metrics (pg_stat_activity / MySQL Threads_connected) for hung lock queries.
2. Verify consumer group lag and restart stalled ingestion worker nodes.
3. Confirm database storage and CPU limits are not throttled.

----------------------------------------------------------------------
INCIDENT RUNBOOK & ESCALATION POLICY:
- 1st Breaching Hour : Alert sent to Operations & On-Call Engineering.
- 2nd Breaching Hour : Escalated to Incident Managers & Engineering Leads.
- Recovery           : Automated notification dispatched upon stream resumption.
======================================================================
```

---

## Repository Structure

```
aiops-table-monitor/
├── README.md                           # Architecture and runbook documentation
├── lambda/
│   ├── monitor.py                      # Core AWS Lambda handler and decision engine
│   ├── claude_analyzer.py              # Anthropic Claude API client & prompt engineer
│   ├── langfuse_tracer.py              # Zero-dependency Langfuse OpenTelemetry tracer
│   ├── sanitizer.py                    # Local PII & secret redactor
│   └── requirements.txt                # Python runtime dependencies
├── scripts/
│   ├── test_preview.py                 # Standalone local simulator & test harness
│   └── deploy.sh                       # Automated AWS CLI deployment script
├── sql/
│   ├── hourly_count.sql                # Production Athena hourly aggregation query
│   └── calibrate.sql                   # Calibration and schema verification query
└── terraform/
    ├── main.tf                         # Complete Terraform infrastructure
    ├── variables.tf                    # Configurable Terraform parameters
    └── outputs.tf                      # Exported ARNs and resource identifiers
```

---

## Quickstart: Local Diagnostic Preview

You can test the entire alerting flow, local PII sanitizer, and Claude diagnostic formatting on your local machine before deploying to AWS.

```bash
# Clone the repository
git clone https://github.com/your-username/aiops-table-monitor.git
cd aiops-table-monitor

# (Optional) Export Anthropic key to generate live Claude AI diagnosis
export ANTHROPIC_API_KEY="sk-ant-api03-..."

# Run local preview harness
python3 scripts/test_preview.py
```

The script will demonstrate:
1. Masking tokens, secrets, emails, and phone numbers from simulated logs.
2. Generating a Level 1 Ops Alert email template.
3. Generating a Level 2 Manager Escalation email template.
4. Generating a Recovery email with calculated duration.

---

## Deployment Guide

### Option 1: Automated Script (`deploy.sh`)

Ensure your AWS CLI is configured with appropriate credentials.

```bash
# Set custom variables or use defaults
export TABLE_NAME="Table_Transactions"
export DATABASE_NAME="analytics_db"
export TIMESTAMP_COLUMN="created_at"
export AWS_REGION="us-east-1"
export ANTHROPIC_API_KEY="sk-ant-api03-..."

# Run deploy script
chmod +x scripts/deploy.sh
./scripts/deploy.sh
```

### Option 2: Infrastructure as Code (`Terraform`)

```bash
cd terraform

terraform init
terraform plan \
  -var="table_name=Table_Transactions" \
  -var="database_name=analytics_db" \
  -var="anthropic_api_key=sk-ant-api03-..." \
  -var="ops_notification_email=ops-oncall@example.com" \
  -var="manager_notification_email=eng-managers@example.com"

terraform apply
```

---

## Environment Variables Reference

| Variable | Default | Description |
| :--- | :--- | :--- |
| `TABLE_NAME` | `Table_Transactions` | Name of the table being monitored |
| `DATABASE_NAME` | `analytics_db` | Athena / Glue catalog database |
| `TIMESTAMP_COLUMN` | `created_at` | Timestamp column used for time bucketing |
| `THRESHOLD_MIN_RECORDS`| `0` | Minimum expected records (breaches if `<= THRESHOLD`) |
| `ESCALATION_HOURS` | `2` | Number of consecutive breaching hours before manager escalation |
| `SSM_STATE_PARAM` | `/aiops/table_transactions/state` | SSM Parameter Store path for tracking state |
| `SSM_API_KEY_PARAM` | `/aiops/anthropic-api-key` | SSM Parameter Store path holding the Anthropic API key |
| `LANGFUSE_SECRET_KEY` | *(Optional)* | Langfuse Secret Key (`sk-lf-...`) for LLM observability |
| `LANGFUSE_PUBLIC_KEY` | *(Optional)* | Langfuse Public Key (`pk-lf-...`) |
| `LANGFUSE_BASE_URL` | `https://us.cloud.langfuse.com` | Langfuse Cloud or self-hosted API host |
| `SNS_ALERT_TOPIC_ARN` | *(Generated)* | Ops team alert topic |
| `SNS_ESCALATE_TOPIC_ARN`| *(Generated)* | Management team escalation topic |
| `LOG_GROUP_NAME` | `/aws/data-pipeline/table_transactions` | CloudWatch Log Group to query for errors |
| `CLAUDE_PRIMARY_MODEL` | `claude-3-7-sonnet-20250219` | Primary Claude model for root cause analysis |
| `CLAUDE_FALLBACK_MODEL`| `claude-3-5-haiku-20241022` | Fallback model in case of rate limit or timeout |

---

## Incident Runbook for On-Call Engineers

When an alert is received:
1. **Check Ingestion Worker Status**: Verify whether consumer instances or ingestion Lambda functions are running or throwing container crash-loop errors.
2. **Review Upstream Queues**: Inspect Kafka partition lag, SQS queue depth, or Kinesis iterator age to determine if incoming records are queuing upstream.
3. **Database Health**: Verify that the database instance has sufficient free storage, available connection pool capacity, and that long-running lock queries are not blocking writes.
4. **Permissions & Network**: Ensure that credentials, IAM roles, security group rules, or VPC endpoints connecting the pipeline to the database have not been altered or rotated.

---

## License

This project is licensed under the MIT License - see the LICENSE file for details.
