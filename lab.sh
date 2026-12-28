#!/usr/bin/env bash
# Builds and destroys the AWS Ops Agent lab.
#
#   ./lab.sh build      create everything (safe to run again)
#   ./lab.sh destroy    remove everything (safe to run again)
#
# Optional environment variables, read by the first build and remembered until destroy:
#   LAB_REGION          AWS region                        (default: us-east-1)
#   LAB_NAME            prefix for all resource names     (default: ops-lab)
# Read by every build:
#   LAB_GRAFANA_CIDRS   networks allowed to open Grafana, comma separated
#                       (default: your current public IP address only)

set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$ROOT/terraform"
SETTINGS="$TF_DIR/lab.auto.tfvars.json" # Terraform loads this file by itself
export KUBECONFIG="$ROOT/.kubeconfig"   # keeps ~/.kube/config untouched
export AWS_PAGER=""
export TF_IN_AUTOMATION=1

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
tf()  { terraform -chdir="$TF_DIR" "$@"; }

usage() {
  echo "Usage: $0 build | destroy" >&2
  exit 2
}

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' is not installed. See README.md."
  done
}

# Reads one string from the settings file.
setting() {
  sed -n "s/.*\"$1\": *\"\([^\"]*\)\".*/\1/p" "$SETTINGS"
}

# Sets ACCOUNT, NAME and REGION. A saved lab always wins over the environment: running
# Terraform with the wrong account or region would make it lose track of real resources.
load_context() {
  ACCOUNT="$(aws sts get-caller-identity --query Account --output text)" ||
    die "AWS credentials are missing or expired."

  if [ -f "$SETTINGS" ]; then
    NAME="$(setting name)"
    REGION="$(setting region)"
    local saved
    saved="$(setting account_id)"
    [ "$saved" = "$ACCOUNT" ] ||
      die "This lab was built in account $saved, but your credentials are for $ACCOUNT."
    [ "${LAB_REGION:-$REGION}" = "$REGION" ] && [ "${LAB_NAME:-$NAME}" = "$NAME" ] ||
      die "This lab already exists as '$NAME' in $REGION. Destroy it before changing LAB_NAME or LAB_REGION."
  elif [ -s "$TF_DIR/terraform.tfstate" ]; then
    die "Found Terraform state but no $SETTINGS. Restore that file, then try again."
  else
    NAME="${LAB_NAME:-ops-lab}"
    REGION="${LAB_REGION:-us-east-1}"
  fi
  export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
}

# ------------------------------------------------------------------ build

save_settings() {
  local cidrs="${LAB_GRAFANA_CIDRS:-}" ip
  if [ -z "$cidrs" ]; then
    ip="$(curl -fsS --max-time 10 https://checkip.amazonaws.com)" || ip=""
    [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] ||
      die "Could not detect your public IP address. Set LAB_GRAFANA_CIDRS, for example 203.0.113.7/32."
    cidrs="$ip/32"
  fi
  cidrs="$(printf '%s' "$cidrs" | tr -d ' ' | sed 's/,/", "/g')"
  cat >"$SETTINGS" <<EOF
{
  "name": "$NAME",
  "account_id": "$ACCOUNT",
  "region": "$REGION",
  "grafana_allowed_cidrs": ["$cidrs"]
}
EOF
}

# Pushes with a temporary login file instead of "docker login". That command saves the login
# in the macOS keychain, which fails with error -25308 when the keychain is locked.
push_image() {
  local engine="$1" image="$2" password auth host
  password="$(aws ecr get-login-password)"
  auth="$(printf 'AWS:%s' "$password" | base64 | tr -d '\n')"

  LOGIN_DIR="$(mktemp -d)" # readable by you only
  trap 'rm -rf "$LOGIN_DIR"' EXIT
  printf '{"auths": {"%s": {"auth": "%s"}}}\n' "${image%%/*}" "$auth" >"$LOGIN_DIR/config.json"

  if [ "$engine" = docker ]; then
    # A different config folder also hides the active Docker context, so pass its address on.
    host="${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}')}"
    DOCKER_CONFIG="$LOGIN_DIR" DOCKER_HOST="$host" docker push "$image"
  else
    REGISTRY_AUTH_FILE="$LOGIN_DIR/config.json" "$engine" push "$image"
  fi
  rm -rf "$LOGIN_DIR"
}

wait_for_app() {
  local url="$1" attempt
  for attempt in $(seq 1 60); do
    if curl -fsS --max-time 10 "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep 10
  done
  return 1
}

build() {
  need aws terraform kubectl curl
  local engine
  if command -v docker >/dev/null 2>&1; then engine=docker; else engine=podman; fi
  need "$engine"
  "$engine" info >/dev/null 2>&1 || die "$engine is installed but not running."

  load_context
  save_settings
  say "Building lab '$NAME' in account $ACCOUNT, region $REGION (expect 20 to 30 minutes)"
  trap 'printf "\nBuild stopped. AWS resources may exist and cost money. Run \"%s build\" to continue or \"%s destroy\" to remove them.\n" "$0" "$0" >&2' ERR

  say "Building the app image"
  "$engine" build --platform linux/amd64 -t "$NAME-app" "$ROOT/app"

  say "Creating AWS resources"
  tf init -input=false
  tf apply -input=false -auto-approve

  say "Pushing the app image"
  local image
  image="$(tf output -raw image)"
  "$engine" tag "$NAME-app" "$image"
  push_image "$engine" "$image"

  say "Deploying the app and Grafana"
  aws eks update-kubeconfig --name "$NAME" --kubeconfig "$KUBECONFIG" >/dev/null
  chmod 600 "$KUBECONFIG"
  tf output -raw manifests | kubectl apply -f -
  kubectl -n demo rollout status deployment/hello --timeout=10m
  kubectl -n grafana rollout status deployment/grafana --timeout=10m
  # Left over from versions of this lab that kept passwords in Kubernetes.
  kubectl -n demo delete secret database --ignore-not-found
  kubectl -n grafana delete secret grafana-admin --ignore-not-found

  local app grafana
  app="$(tf output -raw app_url)"
  grafana="$(tf output -raw grafana_url)"
  say "Waiting for the load balancer"
  wait_for_app "$app" ||
    die "The app does not answer with HTTP 200 at $app yet. Check with: curl -i $app"
  trap - ERR

  cat <<EOF

==> Ready

App         $app
Grafana     $grafana
            user admin, password from this command:
            aws secretsmanager get-secret-value --region $REGION --secret-id $(tf output -raw grafana_secret_name) --query SecretString --output text
Ops Agent   https://$REGION.console.aws.amazon.com/aidevops/home?region=$REGION
            open agent space '$NAME', then its web app ("Operator access")

Break something, then watch for a new investigation in the Ops Agent web app:

  Stop the database    aws rds stop-db-instance --region $REGION --db-instance-identifier $NAME
  Start it again       aws rds start-db-instance --region $REGION --db-instance-identifier $NAME
  Crash one app pod    curl $app/suicide
  Watch the restart    KUBECONFIG="$KUBECONFIG" kubectl -n demo get pods -w

Remove everything      $0 destroy
EOF
}

# ------------------------------------------------------------------ destroy

db_status() {
  aws rds describe-db-instances --db-instance-identifier "$NAME" \
    --query 'DBInstances[0].DBInstanceStatus' --output text 2>/dev/null || echo gone
}

# RDS rejects a delete while the instance is changing state, for example while stopping.
wait_for_database() {
  local status attempt
  for attempt in $(seq 1 180); do
    status="$(db_status)"
    case "$status" in
      available | stopped | gone | deleting | failed) return 0 ;;
    esac
    echo "Database is '$status', waiting until it can be deleted..."
    sleep 30
  done
}

# Removes what AWS itself may have added to the lab's VPC and that blocks its deletion.
unblock() {
  local vpc id

  if [ "$(db_status)" = stopped ]; then
    echo "Starting the stopped database so that it can be deleted"
    aws rds start-db-instance --db-instance-identifier "$NAME" >/dev/null || true
    sleep 15
    wait_for_database
  fi

  vpc="$(aws ec2 describe-vpcs --query 'Vpcs[0].VpcId' --output text \
    --filters "Name=tag:Project,Values=$NAME" "Name=tag:ManagedBy,Values=ops-agent-lab")" || return 0
  case "$vpc" in vpc-*) ;; *) return 0 ;; esac

  # GuardDuty Runtime Monitoring adds an endpoint and a security group to every EKS VPC.
  for id in $(aws ec2 describe-vpc-endpoints --query 'VpcEndpoints[].VpcEndpointId' --output text \
    --filters "Name=vpc-id,Values=$vpc" "Name=tag:GuardDutyManaged,Values=true"); do
    echo "Deleting GuardDuty endpoint $id"
    aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$id" >/dev/null || true
  done

  # Network interfaces that terminated nodes left behind.
  for id in $(aws ec2 describe-network-interfaces --output text \
    --query 'NetworkInterfaces[].NetworkInterfaceId' \
    --filters "Name=vpc-id,Values=$vpc" "Name=status,Values=available"); do
    echo "Deleting unused network interface $id"
    aws ec2 delete-network-interface --network-interface-id "$id" || true
  done

  sleep 60

  for id in $(aws ec2 describe-security-groups --query 'SecurityGroups[].GroupId' --output text \
    --filters "Name=vpc-id,Values=$vpc" "Name=group-name,Values=GuardDutyManagedSecurityGroup-*"); do
    echo "Deleting GuardDuty security group $id"
    aws ec2 delete-security-group --group-id "$id" >/dev/null || true
  done
}

# Late log lines can make AWS re-create a log group after Terraform deleted it.
delete_log_groups() {
  local prefix group
  for prefix in "/aws/containerinsights/$NAME/" "/aws/eks/$NAME/" \
    "/aws/rds/instance/$NAME/" "/aws/lambda/$NAME-investigate"; do
    for group in $(aws logs describe-log-groups --log-group-name-prefix "$prefix" \
      --query 'logGroups[].logGroupName' --output text); do
      echo "Deleting log group $group"
      aws logs delete-log-group --log-group-name "$group" || true
    done
  done
}

destroy() {
  need aws terraform
  if [ ! -f "$SETTINGS" ] && [ ! -s "$TF_DIR/terraform.tfstate" ]; then
    say "Nothing to destroy: no lab was built from this folder."
    return 0
  fi

  load_context
  say "Destroying lab '$NAME' in account $ACCOUNT, region $REGION (expect 15 to 25 minutes)"

  # Tearing down the database must not start one last paid investigation.
  aws events disable-rule --name "$NAME-alarm" 2>/dev/null || true

  wait_for_database
  tf init -input=false

  local attempt done=no
  for attempt in 1 2 3; do
    if tf destroy -input=false -auto-approve; then
      done=yes
      break
    fi
    [ "$attempt" = 3 ] && break
    say "Something blocked the destroy. Clearing known blockers, then trying again"
    unblock
  done
  [ "$done" = yes ] ||
    die "Some resources could not be deleted (see above) and still cost money. Fix the cause, then run '$0 destroy' again."

  sleep 20
  delete_log_groups

  # Local leftovers.
  rm -f "$SETTINGS" "$KUBECONFIG" "$TF_DIR"/terraform.tfstate* "$TF_DIR/lambda/investigate.zip"
  say "Done. Every resource that this lab created has been removed."
}

[ "$#" -eq 1 ] || usage
case "$1" in
  build) build ;;
  destroy) destroy ;;
  *) usage ;;
esac
