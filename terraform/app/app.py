"""Hello World app that depends on MySQL.

GET /              200 "Hello World" if `SELECT 1` works, else 503 + the database error
GET /healthz       200 while the process can serve requests (used by Kubernetes and the ALB)
GET .../suicide    answers 500, then the process exits with code 1

/healthz deliberately does not touch the database. If it did, a stopped database would
make Kubernetes restart every pod in a loop, and callers would get the load balancer's
generic error page instead of the 503 with the real database error.
"""
import json
import os
import signal
import ssl
import sys
import threading
import time

import boto3
import pymysql
from botocore.config import Config
from flask import Flask, Response, request
from pymysql.constants import ER
from waitress import serve

POD = os.environ.get("POD_NAME", "local")
CHECK_INTERVAL = int(os.environ.get("DB_CHECK_INTERVAL", "30"))

app = Flask(__name__)


def log(level, event, **fields):
    """One JSON object per line. The CloudWatch metric filters match on `event`."""
    record = {"level": level, "event": event, "pod": POD, **fields}
    print(json.dumps(record), flush=True)


def tls_context():
    """Verify the RDS certificate and host name against Amazon's CA bundle."""
    ca_file = os.environ.get("DB_SSL_CA")
    if not ca_file:
        return None  # local testing without TLS
    context = ssl.create_default_context(cafile=ca_file)
    # Python 3.13 turned on strict RFC 5280 checks, which some RDS CA certificates fail.
    context.verify_flags &= ~ssl.VERIFY_X509_STRICT
    return context


TLS = tls_context()

secrets_manager = boto3.client(
    "secretsmanager",
    config=Config(connect_timeout=3, read_timeout=3, retries={"total_max_attempts": 2}),
)
_credentials = None  # kept in memory only


def get_credentials(refresh=False):
    """Return the database username and password from AWS Secrets Manager."""
    global _credentials
    if refresh or _credentials is None:
        secret = secrets_manager.get_secret_value(SecretId=os.environ["DB_SECRET_ARN"])
        _credentials = json.loads(secret["SecretString"])
    return _credentials


def connect(credentials):
    return pymysql.connect(
        host=os.environ["DB_HOST"],
        port=int(os.environ.get("DB_PORT", "3306")),
        user=credentials["username"],
        password=credentials["password"],
        database=os.environ["DB_NAME"],
        connect_timeout=3,
        read_timeout=3,
        write_timeout=3,
        ssl=TLS,
    )


def check_database():
    """Return None if the database answers SELECT 1, otherwise the error message."""
    try:
        credentials = get_credentials()
    except Exception as error:
        # AWS errors name roles and account IDs: log the details, do not send them to callers.
        log("ERROR", "CREDENTIALS_FAILED", error=f"{type(error).__name__}: {error}")
        return "could not read the database credentials from Secrets Manager (see the app log)"

    try:
        try:
            connection = connect(credentials)
        except pymysql.err.OperationalError as error:
            if error.args[0] != ER.ACCESS_DENIED_ERROR:
                raise
            # RDS rotates the password every 7 days. Fetch the new one and try once more.
            log("INFO", "CREDENTIALS_REFRESHED")
            connection = connect(get_credentials(refresh=True))
        try:
            with connection.cursor() as cursor:
                cursor.execute("SELECT 1")
                cursor.fetchone()
        finally:
            connection.close()
        return None
    except pymysql.err.MySQLError as error:
        return f"{type(error).__name__}: {error}"
    except Exception as error:
        log("ERROR", "DB_CHECK_ERROR", error=f"{type(error).__name__}: {error}")
        return f"unexpected {type(error).__name__} (see the app log)"


def text(body, status):
    return Response(body + "\n", status=status, mimetype="text/plain")


@app.before_request
def suicide():
    if request.path.rstrip("/").endswith("/suicide"):
        log("CRITICAL", "APP_SUICIDE", path=request.path, message="terminating with exit code 1")
        # Leave time for this response to be sent, then exit without cleanup.
        threading.Timer(0.5, os._exit, args=[1]).start()
        return text(f"Terminating {POD} with exit code 1", 500)


@app.get("/healthz")
def healthz():
    return text("ok", 200)


@app.get("/")
def hello():
    error = check_database()
    if error:
        log("ERROR", "DB_CHECK_FAILED", source="request", error=error)
        return text(f"Database error: {error}", 503)
    return text("Hello World", 200)


@app.after_request
def access_log(response):
    if request.path != "/healthz":
        log("INFO", "REQUEST", method=request.method, path=request.path, status=response.status_code)
    return response


def watch_database():
    """Check in the background too, so an outage raises the alarm without any traffic."""
    was_down = False
    while True:
        error = check_database()
        if error:
            log("ERROR", "DB_CHECK_FAILED", source="background", error=error)
        elif was_down:
            log("INFO", "DB_RECOVERED")
        was_down = bool(error)
        time.sleep(CHECK_INTERVAL)


if __name__ == "__main__":
    # The app is PID 1 in its container, so it has to handle SIGTERM itself.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    log("INFO", "APP_STARTED")
    threading.Thread(target=watch_database, daemon=True).start()
    # One process on purpose: when it exits, the container exits and Kubernetes restarts it.
    serve(app, host="0.0.0.0", port=8080, threads=16)
