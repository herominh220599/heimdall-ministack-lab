resource "aws_lb" "proxy" {
  name                             = "${var.name}-proxy-nlb"
  load_balancer_type               = "network"
  internal                         = true
  subnets                          = local.subnet_ids
  enable_cross_zone_load_balancing = true
}

resource "aws_lb_target_group" "proxy" {
  name                   = "${var.name}-proxy-${var.proxy_port}"
  port                   = var.proxy_port
  protocol               = "TCP"
  vpc_id                 = aws_vpc.this.id
  target_type            = "instance"
  deregistration_delay   = 60
  connection_termination = true # close pooled DB sessions when a proxy is deregistered

  health_check {
    enabled             = true
    protocol            = var.proxy_health_check_port == null ? "TCP" : "HTTP"
    port                = var.proxy_health_check_port == null ? "traffic-port" : tostring(var.proxy_health_check_port)
    path                = var.proxy_health_check_port == null ? null : "/status"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_listener" "proxy" {
  load_balancer_arn = aws_lb.proxy.arn
  port              = var.proxy_port
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.proxy.arn
  }
}
