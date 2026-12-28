# AWS Ops Agent (formerly DevOps Agent; the API still uses the old name).

locals {
  agent_space_arns = "arn:aws:aidevops:${var.region}:${var.account_id}:agentspace/*"
}

data "aws_iam_policy_document" "ops_agent_trust" {
  # The web app role also needs sts:TagSession.
  for_each = {
    space    = ["sts:AssumeRole"]
    operator = ["sts:AssumeRole", "sts:TagSession"]
  }

  statement {
    actions = each.value

    principals {
      type        = "Service"
      identifiers = ["aidevops.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [local.agent_space_arns]
    }
  }
}

# What the agent uses to read this account during an investigation.
resource "aws_iam_role" "ops_agent" {
  name               = "${var.name}-ops-agent"
  assume_role_policy = data.aws_iam_policy_document.ops_agent_trust["space"].json
}

resource "aws_iam_role_policy_attachment" "ops_agent" {
  role       = aws_iam_role.ops_agent.name
  policy_arn = "arn:aws:iam::aws:policy/AIDevOpsAgentAccessPolicy"
}

resource "aws_iam_role_policy" "ops_agent" {
  name = "create-resource-explorer-role"
  role = aws_iam_role.ops_agent.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "iam:CreateServiceLinkedRole"
      Resource = "arn:aws:iam::${var.account_id}:role/aws-service-role/resource-explorer-2.amazonaws.com/AWSServiceRoleForResourceExplorer"
    }]
  })
}

# What you use when you open the agent's web app from the AWS console.
resource "aws_iam_role" "ops_agent_operator" {
  name               = "${var.name}-ops-agent-operator"
  assume_role_policy = data.aws_iam_policy_document.ops_agent_trust["operator"].json
}

resource "aws_iam_role_policy_attachment" "ops_agent_operator" {
  role       = aws_iam_role.ops_agent_operator.name
  policy_arn = "arn:aws:iam::aws:policy/AIDevOpsOperatorAppAccessPolicy"
}

# New IAM roles are not usable immediately.
resource "time_sleep" "ops_agent_iam" {
  create_duration = "30s"

  depends_on = [
    aws_iam_role_policy_attachment.ops_agent,
    aws_iam_role_policy.ops_agent,
    aws_iam_role_policy_attachment.ops_agent_operator,
  ]
}

resource "awscc_devopsagent_agent_space" "this" {
  name        = var.name
  description = "Investigates the ${var.name} sandbox application"

  operator_app = {
    iam = {
      operator_app_role_arn = aws_iam_role.ops_agent_operator.arn
    }
  }

  depends_on = [time_sleep.ops_agent_iam]
}

resource "awscc_devopsagent_association" "account" {
  agent_space_id = awscc_devopsagent_agent_space.this.agent_space_id
  service_id     = "aws"

  configuration = {
    aws = {
      account_id         = var.account_id
      account_type       = "monitor"
      assumable_role_arn = aws_iam_role.ops_agent.arn
      resources          = []
    }
  }
}

# Read-only kubectl access for the agent.
resource "aws_eks_access_entry" "ops_agent" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_iam_role.ops_agent.arn
}

resource "aws_eks_access_policy_association" "ops_agent" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.ops_agent.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonAIOpsAssistantPolicy"

  access_scope {
    type = "cluster"
  }
}

# ---- Alarm -> EventBridge -> Lambda -> investigation ----

data "archive_file" "investigate" {
  type        = "zip"
  source_file = "${path.module}/lambda/investigate.py"
  output_path = "${path.module}/lambda/investigate.zip"
}

resource "aws_cloudwatch_log_group" "investigate" {
  name              = "/aws/lambda/${var.name}-investigate"
  retention_in_days = var.log_retention_days
}

resource "aws_iam_role" "investigate" {
  name = "${var.name}-investigate"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "investigate" {
  name = "start-investigation"
  role = aws_iam_role.investigate.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "aidevops:CreateBacklogTask"
        Resource = awscc_devopsagent_agent_space.this.arn
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${aws_cloudwatch_log_group.investigate.arn}:*"
      },
    ]
  })
}

resource "aws_lambda_function" "investigate" {
  function_name    = "${var.name}-investigate"
  role             = aws_iam_role.investigate.arn
  runtime          = "python3.13"
  handler          = "investigate.handler"
  filename         = data.archive_file.investigate.output_path
  source_code_hash = data.archive_file.investigate.output_base64sha256
  timeout          = 30

  environment {
    variables = {
      AGENT_SPACE_ID = awscc_devopsagent_agent_space.this.agent_space_id
      # Tells the agent where to look, not what is wrong.
      ENVIRONMENT = join("\n", [
        "EKS cluster: ${var.name} (application in namespace demo, deployment hello)",
        "RDS MySQL instance: ${var.name}",
        "Application load balancer: ${aws_lb.this.name}",
        "Container logs: ${aws_cloudwatch_log_group.containers["application"].name}",
        "Database logs: /aws/rds/instance/${var.name}/",
      ])
    }
  }

  depends_on = [
    aws_iam_role_policy.investigate,
    awscc_devopsagent_association.account,
  ]
}

resource "aws_cloudwatch_event_rule" "alarm" {
  name        = "${var.name}-alarm"
  description = "Starts an AWS Ops Agent investigation when a lab alarm fires"

  event_pattern = jsonencode({
    source      = ["aws.cloudwatch"]
    detail-type = ["CloudWatch Alarm State Change"]
    detail = {
      alarmName = [for alarm in aws_cloudwatch_metric_alarm.app : alarm.alarm_name]
      state     = { value = ["ALARM"] }
    }
  })
}

resource "aws_cloudwatch_event_target" "alarm" {
  rule = aws_cloudwatch_event_rule.alarm.name
  arn  = aws_lambda_function.investigate.arn
}

resource "aws_lambda_permission" "alarm" {
  function_name = aws_lambda_function.investigate.function_name
  action        = "lambda:InvokeFunction"
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.alarm.arn
}
