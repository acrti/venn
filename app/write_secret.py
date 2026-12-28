"""Copies one secret from AWS Secrets Manager to a file: write_secret.py SECRET_ARN PATH

Runs as an init container, for software such as Grafana that reads passwords from files.
"""
import os
import sys

import boto3

secret_arn, path = sys.argv[1:]
value = boto3.client("secretsmanager").get_secret_value(SecretId=secret_arn)["SecretString"]
with open(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as file:
    file.write(value)
print(f"Wrote the secret to {path}")
