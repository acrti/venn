# Kubernetes manifests, filled in here and applied by lab.sh with kubectl.

locals {
  app_dir = "${path.module}/../app"

  # The tag changes when the app's files change, which triggers a rolling update.
  image_tag = substr(sha1(join("", [
    for file in ["Dockerfile", "app.py", "requirements.txt", "write_secret.py"] : filesha1("${local.app_dir}/${file}")
  ])), 0, 12)
  image = "${aws_ecr_repository.app.repository_url}:${local.image_tag}"

  dashboard = templatefile("${path.module}/k8s/dashboard.json.tftpl", {
    name             = var.name
    region           = var.region
    load_balancer    = aws_lb.this.arn_suffix
    target_group     = aws_lb_target_group.this["app"].arn_suffix
    db_instance      = aws_db_instance.this.identifier
    metric_namespace = local.metric_namespace
    log_group_name   = aws_cloudwatch_log_group.containers["application"].name
    log_group_arn    = "${aws_cloudwatch_log_group.containers["application"].arn}:*"
  })

  manifests = join("\n---\n", [
    templatefile("${path.module}/k8s/app.yaml.tftpl", {
      image         = local.image
      region        = var.region
      node_port     = local.endpoints.app.node_port
      db_host       = aws_db_instance.this.address
      db_name       = aws_db_instance.this.db_name
      db_secret_arn = local.db_secret_arn
    }),
    templatefile("${path.module}/k8s/grafana.yaml.tftpl", {
      image            = local.image
      node_port        = local.endpoints.grafana.node_port
      region           = var.region
      admin_secret_arn = aws_secretsmanager_secret.grafana.arn
      # A new password also restarts Grafana, which reads it only when it starts.
      secret_version = aws_secretsmanager_secret_version.grafana.version_id
      dashboard      = local.dashboard
      dashboard_hash = sha1(local.dashboard)
    }),
  ])
}
