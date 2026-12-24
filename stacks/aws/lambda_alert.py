"""Alert handler: every CloudWatch alarm sent to SNS is stored as an incident file in S3.

It must not publish to the same SNS topic, because that would trigger it again in a loop."""
import json
import os
from datetime import datetime, timezone

import boto3

s3 = boto3.client("s3")


def handler(event, context):
    saved = []
    for record in event["Records"]:
        raw = record["Sns"]["Message"]
        try:
            alarm = json.loads(raw)
        except ValueError:
            alarm = {}
        if not isinstance(alarm, dict):
            alarm = {}
        name, state = alarm.get("AlarmName", "manual-test"), alarm.get("NewStateValue", "INFO")
        incident = {"time": datetime.now(timezone.utc).isoformat(), "alarm": name, "state": state,
                    "severity": "CRITICAL" if "integrity" in name else "HIGH",
                    "reason": alarm.get("NewStateReason", raw)[:500]}
        key = f"incidents/{datetime.now(timezone.utc):%Y%m%dT%H%M%S}-{name}.json"
        s3.put_object(Bucket=os.environ["ASSET_BUCKET"], Key=key, Body=json.dumps(incident, indent=2))
        print("INCIDENT", json.dumps(incident))
        saved.append(key)
    return {"saved": saved}
