# The load balancer is managed here and not by a controller inside the cluster. Terraform
# therefore knows about every AWS resource, and destroy cannot leave a load balancer behind.
#
#   internet -> ALB :80   -> node port 30080 -> app pods
#   you      -> ALB :3000 -> node port 30300 -> Grafana

locals {
  endpoints = {
    app = {
      listen_port = 80
      node_port   = 30080
      health_path = "/healthz"
      cidrs       = var.app_allowed_cidrs
    }
    grafana = {
      listen_port = 3000
      node_port   = 30300
      health_path = "/api/health"
      cidrs       = var.grafana_allowed_cidrs
    }
  }

  allowed_sources = merge([
    for name, endpoint in local.endpoints : {
      for cidr in endpoint.cidrs : "${name}-${cidr}" => { port = endpoint.listen_port, cidr = cidr }
    }
  ]...)
}

resource "aws_security_group" "alb" {
  name        = "${var.name}-alb"
  description = "Load balancer for the app and Grafana"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_ingress_rule" "alb" {
  for_each = local.allowed_sources

  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = each.value.cidr
  ip_protocol       = "tcp"
  from_port         = each.value.port
  to_port           = each.value.port
}

resource "aws_vpc_security_group_egress_rule" "alb" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = aws_vpc.this.cidr_block
  ip_protocol       = "-1"
}

resource "aws_vpc_security_group_ingress_rule" "nodes_from_alb" {
  for_each = local.endpoints

  security_group_id            = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
  referenced_security_group_id = aws_security_group.alb.id
  description                  = "${each.key} from the load balancer"
  ip_protocol                  = "tcp"
  from_port                    = each.value.node_port
  to_port                      = each.value.node_port
}

resource "aws_lb" "this" {
  name               = var.name
  load_balancer_type = "application"
  subnets            = aws_subnet.public[*].id
  security_groups    = [aws_security_group.alb.id]

  depends_on = [aws_internet_gateway.this]
}

resource "aws_lb_target_group" "this" {
  for_each = local.endpoints

  name                 = "${var.name}-${each.key}"
  vpc_id               = aws_vpc.this.id
  port                 = each.value.node_port
  protocol             = "HTTP"
  deregistration_delay = 30

  health_check {
    path                = each.value.health_path
    interval            = 10
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_listener" "this" {
  for_each = local.endpoints

  load_balancer_arn = aws_lb.this.arn
  port              = each.value.listen_port
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this[each.key].arn
  }
}

# Replacement nodes join the target groups automatically.
resource "aws_autoscaling_attachment" "this" {
  for_each = local.endpoints

  autoscaling_group_name = aws_eks_node_group.this.resources[0].autoscaling_groups[0].name
  lb_target_group_arn    = aws_lb_target_group.this[each.key].arn
}
