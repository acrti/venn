locals {
  db_log_types = ["error", "general", "slowquery"]
}

resource "aws_db_subnet_group" "this" {
  name       = var.name
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_security_group" "db" {
  name        = "${var.name}-db"
  description = "MySQL, reachable from the EKS nodes only"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_ingress_rule" "db_from_nodes" {
  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  description                  = "MySQL from EKS"
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
}

# RDS writes the general and slow query logs only when they are switched on here.
resource "aws_db_parameter_group" "this" {
  name   = var.name
  family = "mysql8.4"

  parameter {
    name  = "general_log"
    value = "1"
  }

  parameter {
    name  = "slow_query_log"
    value = "1"
  }

  parameter {
    name  = "log_output"
    value = "FILE"
  }
}

# Created here, not by RDS, so that destroy removes them.
resource "aws_cloudwatch_log_group" "db" {
  for_each = toset(local.db_log_types)

  name              = "/aws/rds/instance/${var.name}/${each.key}"
  retention_in_days = var.log_retention_days
}

resource "aws_db_instance" "this" {
  identifier     = var.name
  engine         = "mysql"
  engine_version = "8.4"
  instance_class = var.db_instance_class
  multi_az       = var.db_multi_az

  allocated_storage = 20
  storage_type      = "gp3"
  storage_encrypted = true

  db_name  = "app"
  username = "appadmin"

  # RDS creates the password, stores it in Secrets Manager, rotates it every 7 days and
  # deletes the secret together with the instance. Terraform never sees it.
  manage_master_user_password = true
  apply_immediately           = true

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db.id]
  parameter_group_name   = aws_db_parameter_group.this.name
  publicly_accessible    = false

  enabled_cloudwatch_logs_exports = local.db_log_types

  # Throwaway lab data: leave nothing behind on destroy.
  backup_retention_period  = 0
  skip_final_snapshot      = true
  delete_automated_backups = true
  deletion_protection      = false

  engine_lifecycle_support = "open-source-rds-extended-support-disabled"

  depends_on = [aws_cloudwatch_log_group.db]
}

# The ARN of the secret that RDS created. Read through a data source because, when an
# existing instance is switched to a managed password, the resource itself does not know
# the ARN until after the change.
data "aws_db_instance" "this" {
  db_instance_identifier = aws_db_instance.this.identifier

  depends_on = [aws_db_instance.this]
}

locals {
  db_secret_arn = data.aws_db_instance.this.master_user_secret[0].secret_arn
}

# ---- Lets the app's pods, and nothing else in the cluster, read that secret ----

resource "aws_iam_role" "app" {
  name               = "${var.name}-app"
  assume_role_policy = data.aws_iam_policy_document.pod_identity.json
}

resource "aws_iam_role_policy" "app" {
  name = "read-database-secret"
  role = aws_iam_role.app.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "secretsmanager:GetSecretValue"
      Resource = local.db_secret_arn
    }]
  })
}

resource "aws_eks_pod_identity_association" "app" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = "demo"
  service_account = "hello"
  role_arn        = aws_iam_role.app.arn

  depends_on = [aws_eks_addon.pod_identity]
}
