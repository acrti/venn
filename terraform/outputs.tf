output "app_url" {
  value = "http://${aws_lb.this.dns_name}"
}

output "grafana_url" {
  value = "http://${aws_lb.this.dns_name}:3000"
}

output "grafana_secret_name" {
  value = aws_secretsmanager_secret.grafana.name
}

output "image" {
  value = local.image
}

output "manifests" {
  value = local.manifests

  # Do not hand out the manifests before the cluster can run them.
  depends_on = [
    aws_eks_addon.cloudwatch,
    aws_eks_pod_identity_association.app,
    aws_iam_role_policy.app,
    aws_eks_pod_identity_association.grafana,
    aws_iam_role_policy.grafana,
    aws_vpc_security_group_ingress_rule.db_from_nodes,
  ]
}
