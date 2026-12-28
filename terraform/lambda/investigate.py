"""Starts an AWS Ops Agent investigation when a CloudWatch alarm fires."""
import os

import boto3

# The service was renamed to AWS Ops Agent, but its API is still called devops-agent.
client = boto3.client("devops-agent")


def handler(event, _context):
    alarm = event["detail"]
    description = "\n".join([
        f"CloudWatch alarm {alarm['alarmName']} went into ALARM at {event['time']} "
        f"in account {event['account']}, region {event['region']}.",
        alarm.get("configuration", {}).get("description", ""),
        f"Alarm reason: {alarm['state'].get('reason', 'not given')}",
        "",
        "Environment:",
        os.environ["ENVIRONMENT"],
        "",
        "Find the root cause, including who or what triggered it, and propose a fix.",
    ])
    task = client.create_backlog_task(
        agentSpaceId=os.environ["AGENT_SPACE_ID"],
        taskType="INVESTIGATION",
        title=f"Alarm: {alarm['alarmName']}"[:400],
        description=description[:10000],
        priority="HIGH",
        clientToken=event["id"],  # a retried event does not start a second investigation
    )["task"]
    print(f"Started investigation {task['taskId']} (status {task['status']})")
    return {"taskId": task["taskId"]}
