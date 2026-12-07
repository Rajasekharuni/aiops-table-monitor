#!/usr/bin/env python3
"""
Local Diagnostic Preview & Test Harness
=======================================
Allows testing Claude's diagnostic output locally using mock pipeline telemetry
and simulated application error logs without needing an active AWS deployment.

Usage:
    export ANTHROPIC_API_KEY="your-anthropic-key"
    python scripts/test_preview.py
"""

import os
import sys

# Add lambda directory to path
sys.path.insert(0, os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "lambda")))

from sanitizer import sanitize_log_lines
from claude_analyzer import ClaudeAnalyzer
from langfuse_tracer import LangfuseTracer
from monitor import format_alert_email, format_recovery_email

def run_preview():
    print("=" * 70)
    print("AIOps Generic Table Activity Monitor - Diagnostic Preview Harness")
    print("=" * 70)

    api_key = os.environ.get("ANTHROPIC_API_KEY")
    lf_secret = os.environ.get("LANGFUSE_SECRET_KEY")
    lf_public = os.environ.get("LANGFUSE_PUBLIC_KEY")
    lf_url = os.environ.get("LANGFUSE_BASE_URL", "https://us.cloud.langfuse.com")

    if not api_key:
        print("\n[NOTE] ANTHROPIC_API_KEY environment variable not detected.")
        print("Set it via: export ANTHROPIC_API_KEY=\"your-key\" to generate live Claude insights.")
        print("Running in dry-run mode with simulated Claude output.\n")

    if lf_secret:
        print(f"[INFO] Langfuse tracing is enabled (Host: {lf_url})")
    else:
        print("[NOTE] LANGFUSE_SECRET_KEY not set. Set it to emit live Langfuse traces.\n")

    # Mock Data: Normal ingestion dropping to 0
    mock_trend = [
        {"hour": "2026-11-25 15:00:00 UTC", "count": 0},
        {"hour": "2026-11-25 14:00:00 UTC", "count": 1420},
        {"hour": "2026-11-25 13:00:00 UTC", "count": 1395},
        {"hour": "2026-11-25 12:00:00 UTC", "count": 1510},
        {"hour": "2026-11-25 11:00:00 UTC", "count": 1280},
        {"hour": "2026-11-25 10:00:00 UTC", "count": 1465},
    ]

    # Mock raw CloudWatch logs containing sensitive auth tokens and DB errors
    mock_raw_logs = [
        "2026-11-25T15:04:12Z [ERROR] HikariPool-1 - Connection is not available, request timed out after 30005ms.",
        "2026-11-25T15:04:15Z [ERROR] TransactionWriterService: Failed to persist batch payload. Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc123xyz789 secret_key=superSecretKey123",
        "2026-11-25T15:05:01Z [WARN] KafkaConsumer: CommitFailedException: Commit cannot be completed since the group has already rebalanced and assigned the partitions to another member.",
        "2026-11-25T15:10:22Z [FATAL] Database connection pool exhausted. Active: 100, Idle: 0, Waiting: 85. User: admin@company.internal, Phone: +1-555-019-2834.",
        "2026-11-25T15:15:00Z [ERROR] Ingestion worker stalled. 0 messages acknowledged in the last 15 minutes."
    ]

    # Test Local Sanitizer
    print("\n--- 1. Testing Local PII & Credential Sanitizer ---")
    sanitized_logs = sanitize_log_lines(mock_raw_logs)
    for idx, (raw, clean) in enumerate(zip(mock_raw_logs, sanitized_logs), start=1):
        print(f"\n[Raw #{idx}]:    {raw}")
        print(f"[Sanitized]: {clean}")

    # Test Claude Root Cause Diagnosis
    print("\n" + "=" * 70)
    print("--- 2. Simulating Hour 1: Level 1 Ops Alert ---")
    print("=" * 70)

    tracer = LangfuseTracer(secret_key=lf_secret, public_key=lf_public, base_url=lf_url) if lf_secret else None

    if api_key:
        print("Invoking Claude via Anthropic API...")
        analyzer = ClaudeAnalyzer(api_key=api_key, tracer=tracer)
        claude_diagnosis = analyzer.analyze_incident(
            table_name="Table_Transactions",
            consecutive_hours=1,
            current_hour_count=0,
            hourly_trend=mock_trend,
            error_logs=sanitized_logs,
            is_escalation=False
        )
    else:
        claude_diagnosis = (
            "SUMMARY: Ingestion into Table_Transactions collapsed from ~1,400 records/hr to 0 starting 15:00 UTC.\n\n"
            "LIKELY CAUSES:\n"
            "1. Database connection pool exhaustion (HikariPool timeout with 85 threads waiting).\n"
            "2. Consumer partition eviction (Kafka CommitFailedException triggered by prolonged write latency).\n"
            "3. Upstream queue stall resulting in zero message acknowledgments.\n\n"
            "IMMEDIATE TRIAGE:\n"
            "1. Inspect database connection metrics (pg_stat_activity / MySQL Threads_connected) for hung lock queries.\n"
            "2. Verify consumer group lag and restart stalled ingestion worker nodes.\n"
            "3. Confirm database storage and CPU limits are not throttled."
        )
        if tracer and tracer.is_enabled:
            import time
            now_sec = time.time()
            t_id = tracer.trace_incident(
                table_name="Table_Transactions",
                severity="LEVEL 1 - OPS ALERT",
                consecutive_hours=1,
                prompt="Preview simulation prompt: Table_Transactions 0 records",
                completion=claude_diagnosis,
                model="claude-3-7-sonnet-20250219",
                start_time_sec=now_sec - 1.2,
                end_time_sec=now_sec,
                usage={"input": 285, "output": 110, "total": 395}
            )
            print(f"[LANGFUSE] Trace sent to {lf_url}! Trace ID: {t_id}")

    alert_email = format_alert_email(
        severity="LEVEL 1 - OPS ALERT",
        table_name="Table_Transactions",
        consecutive_hours=1,
        current_count=0,
        incident_start="2026-11-25 15:00:00 UTC",
        claude_analysis=claude_diagnosis,
        hourly_trend=mock_trend
    )
    print(alert_email)

    # Test Level 2 Escalation (Hour 2)
    print("=" * 70)
    print("--- 3. Simulating Hour 2: Level 2 Manager Escalation ---")
    print("=" * 70)

    escalation_email = format_alert_email(
        severity="LEVEL 2 - MANAGER ESCALATION",
        table_name="Table_Transactions",
        consecutive_hours=2,
        current_count=0,
        incident_start="2026-11-25 15:00:00 UTC",
        claude_analysis=claude_diagnosis,
        hourly_trend=mock_trend
    )
    print(escalation_email)

    # Test Recovery
    print("=" * 70)
    print("--- 4. Simulating Incident Recovery ---")
    print("=" * 70)
    recovery_email = format_recovery_email(
        table_name="Table_Transactions",
        resumed_count=1380,
        outage_duration_str="2h 15m",
        incident_started_at="2026-11-25 15:00:00 UTC"
    )
    print(recovery_email)


if __name__ == "__main__":
    run_preview()
