# AWS Ops Agent lab

A small application on EKS and RDS that you can break on purpose, so that AWS Ops Agent
(formerly DevOps Agent) investigates it.

```
./lab.sh build      # create everything, 20 to 30 minutes
./lab.sh destroy    # remove everything, 15 to 25 minutes
```

Both commands can be run again if they are interrupted, for example when sandbox
credentials expire. **Keep this folder until you have run destroy**: Terraform's record of
what exists is in `terraform/terraform.tfstate`.

## Before you start

- Install `aws` (v2), `terraform` (1.11+), `kubectl`, `curl`, and Docker or Podman, running.
- Sign in to the sandbox account with administrator rights. Check with `aws sts get-caller-identity`.
- Cost: roughly $0.35 to $0.40 per hour in us-east-1 while the lab exists (estimate), plus
  $0.0083 per second of Ops Agent work, about $5 for a 10-minute investigation. New Ops
  Agent customers get a two-month free trial.

## What you get

```
internet -> load balancer :80   -> 3 app pods on 3 nodes in 3 zones -> RDS MySQL (Multi-AZ)
your IP  -> load balancer :3000 -> Grafana (reads CloudWatch)

app log -> CloudWatch metric -> alarm -> EventBridge -> Lambda -> Ops Agent investigation
```

| URL | Response |
|---|---|
| `/` | `Hello World` (200), or the database error (503) |
| `/suicide`, or any path ending in it | 500, then the process exits with code 1 and Kubernetes restarts it |
| `/healthz` | 200 while the process works; used for health checks |

CloudWatch receives the container, node, EKS control plane and RDS logs.

## Passwords

All passwords are in AWS Secrets Manager. None are in the Terraform state, in
Kubernetes Secrets or in the pod definitions.

| Secret | Created by | Read by |
|---|---|---|
| `rds!db-...` (database user and password) | RDS, which also rotates it every 7 days | The app, when it connects. If the login is refused, it fetches the secret again, so a rotation needs no restart. |
| `ops-lab/grafana-admin` | Terraform, without saving it to its state | A start-up step in the Grafana pod, which hands it over in an in-memory file. |

Each workload has its own IAM role that can read only its own secret. To see the Grafana
password (user `admin`):

```
aws secretsmanager get-secret-value --region us-east-1 --secret-id ops-lab/grafana-admin \
  --query SecretString --output text
```

To change it, raise `secret_string_wo_version` in `terraform/observability.tf` and run `build`.

## Break it

`build` prints these commands with your values filled in.

| Do this | What happens |
|---|---|
| `aws rds stop-db-instance ...` | The app returns 503. Alarm `ops-lab-database-unreachable` fires after about 2 to 4 minutes of failures, even without traffic. A Multi-AZ database can take a long time to stop. |
| `curl http://.../suicide` | One pod restarts and the other two keep serving. Alarm `ops-lab-app-crashed` fires within a few minutes. Repeated calls make Kubernetes wait longer before each restart. |

To see the investigation, open the AWS Ops Agent console, choose the agent space `ops-lab`,
then its web app ("Operator access").

If no investigation appears, check in this order: the alarm in CloudWatch, then the Lambda
log group `/aws/lambda/ops-lab-investigate`.

An alarm starts an investigation only when it changes to ALARM. Fix the first problem and
let the alarm return to OK before you trigger it again.

## Settings

Environment variables for `./lab.sh build`:

| Variable | Default |
|---|---|
| `LAB_REGION` | `us-east-1`. Ops Agent limits this to us-east-1, us-west-2, ap-southeast-2, ap-northeast-1, eu-central-1 and eu-west-1. |
| `LAB_NAME` | `ops-lab` |
| `LAB_GRAFANA_CIDRS` | Your current public IP address. If your address changes, run `build` again. |

Everything else is in `terraform/variables.tf`. Put overrides in `terraform/terraform.tfvars`:

```
db_multi_az       = false              # stops faster, costs less, no standby
app_allowed_cidrs = ["203.0.113.7/32"] # by default anyone can open the app, and call /suicide
```

## Design choices

- **Health checks do not test the database.** Otherwise a stopped database would make
  Kubernetes restart all pods in a loop, and callers would see the load balancer's generic
  error instead of the 503 with the database message.
- **Terraform owns the load balancer**, not a controller in the cluster, so destroy cannot
  leave it behind.
- **Everything is plain HTTP**, because HTTPS needs a domain name. That includes the Grafana
  login, which is why Grafana only accepts your IP address.
- **One NAT gateway**, to save money. If its zone fails, running pods keep serving, but
  image pulls, log shipping and reading secrets stop, so a restarted pod answers 503.
- **Grafana has no persistent disk.** Dashboards made in the web interface are lost when its
  pod restarts. The included one is always there.

## What destroy does not touch

AWS creates some free, account-wide service-linked IAM roles the first time an account uses
EKS, RDS, load balancing or Ops Agent (which may also set up Resource Explorer). They are
shared with other workloads, so they stay. CloudWatch metrics cannot be deleted; they expire.
