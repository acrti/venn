locals {
  metric_namespace = "${var.name}/app"
}

# ---- All container and node logs to CloudWatch (Fluent Bit), plus Container Insights ----

# Fluent Bit would create these itself, but then destroy would not know about them.
resource "aws_cloudwatch_log_group" "containers" {
  for_each = toset(["application", "dataplane", "host", "performance"])

  name              = "/aws/containerinsights/${var.name}/${each.key}"
  retention_in_days = var.log_retention_days
}

resource "aws_iam_role" "cloudwatch_agent" {
  name               = "${var.name}-cloudwatch-agent"
  assume_role_policy = data.aws_iam_policy_document.pod_identity.json
}

resource "aws_iam_role_policy_attachment" "cloudwatch_agent" {
  role       = aws_iam_role.cloudwatch_agent.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_eks_addon" "cloudwatch" {
  cluster_name = aws_eks_cluster.this.name
  addon_name   = "amazon-cloudwatch-observability"

  pod_identity_association {
    role_arn        = aws_iam_role.cloudwatch_agent.arn
    service_account = "cloudwatch-agent"
  }

  # Do not inject tracing agents into the pods.
  configuration_values = jsonencode({
    manager = { applicationSignals = { autoMonitor = { monitorAllServices = false } } }
  })

  depends_on = [
    aws_eks_addon.pod_identity,
    aws_iam_role_policy_attachment.cloudwatch_agent,
    aws_cloudwatch_log_group.containers,
  ]
}

# ---- Grafana: admin password in Secrets Manager, read-only access to CloudWatch ----

# Ephemeral and write-only: the password is never written to the Terraform state.
ephemeral "random_password" "grafana" {
  length  = 20
  special = false
}

resource "aws_secretsmanager_secret" "grafana" {
  name                    = "${var.name}/grafana-admin"
  description             = "Password of the Grafana user admin"
  recovery_window_in_days = 0 # really delete it on destroy, so that the name can be reused
}

resource "aws_secretsmanager_secret_version" "grafana" {
  secret_id                = aws_secretsmanager_secret.grafana.id
  secret_string_wo         = ephemeral.random_password.grafana.result
  secret_string_wo_version = 1 # raise this number to generate a new password
}

resource "aws_iam_role" "grafana" {
  name               = "${var.name}-grafana"
  assume_role_policy = data.aws_iam_policy_document.pod_identity.json
}

resource "aws_iam_role_policy_attachment" "grafana" {
  role       = aws_iam_role.grafana.name
  policy_arn = "arn:aws:iam::aws:policy/CloudWatchReadOnlyAccess"
}

resource "aws_iam_role_policy" "grafana" {
  name = "read-admin-secret"
  role = aws_iam_role.grafana.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "secretsmanager:GetSecretValue"
      Resource = aws_secretsmanager_secret.grafana.arn
    }]
  })
}

resource "aws_eks_pod_identity_association" "grafana" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = "grafana"
  service_account = "grafana"
  role_arn        = aws_iam_role.grafana.arn

  depends_on = [aws_eks_addon.pod_identity]
}

# ---- Alarms: app log line -> metric -> alarm ----

locals {
  # `event` is the marker that app.py writes to its log.
  alarms = {
    database-unreachable = {
      event       = "DB_CHECK_FAILED"
      metric      = "DatabaseCheckFailures"
      minutes     = 2
      description = "The app cannot run SELECT 1 on its MySQL database, so it is answering HTTP 503."
    }
    app-crashed = {
      event       = "APP_SUICIDE"
      metric      = "AppCrashes"
      minutes     = 1
      description = "An app container terminated with an error and was restarted by Kubernetes."
    }
  }
}

resource "aws_cloudwatch_log_metric_filter" "app" {
  for_each = local.alarms

  name           = "${var.name}-${each.key}"
  log_group_name = aws_cloudwatch_log_group.containers["application"].name
  pattern        = "\"${each.value.event}\""

  metric_transformation {
    namespace = local.metric_namespace
    name      = each.value.metric
    value     = "1"
  }
}

resource "aws_cloudwatch_metric_alarm" "app" {
  for_each = local.alarms

  alarm_name          = "${var.name}-${each.key}"
  alarm_description   = each.value.description
  namespace           = local.metric_namespace
  metric_name         = each.value.metric
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = each.value.minutes
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
}
