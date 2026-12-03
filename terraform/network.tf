resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "${var.name}-vpc" }
}

resource "aws_subnet" "private" {
  for_each          = { for i, az in var.azs : az => i }
  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, each.value + 1)
  tags              = { Name = "${var.name}-private-${each.key}" }
}

locals {
  subnet_ids = [for az in var.azs : aws_subnet.private[az].id]
}

# Proxies: DB traffic from clients (NLB keeps the client IP) + NLB health checks.
resource "aws_security_group" "proxy" {
  name        = "${var.name}-proxy"
  description = "Heimdall proxy nodes"
  vpc_id      = aws_vpc.this.id

  ingress {
    description = "DB protocol via NLB"
    from_port   = var.proxy_port
    to_port     = var.proxy_port
    protocol    = "tcp"
    cidr_blocks = distinct(concat(var.client_cidrs, [var.vpc_cidr]))
  }

  dynamic "ingress" {
    for_each = var.proxy_health_check_port == null ? [] : [var.proxy_health_check_port]
    content {
      description = "Heimdall /status health check"
      from_port   = ingress.value
      to_port     = ingress.value
      protocol    = "tcp"
      cidr_blocks = [var.vpc_cidr]
    }
  }

  egress {
    description = "Central Manager, RDS, Redis, licence DNS"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.name}-proxy" }
}

resource "aws_security_group" "rds" {
  name        = "${var.name}-rds"
  description = "Aurora PostgreSQL - proxies only"
  vpc_id      = aws_vpc.this.id

  ingress {
    description     = "PostgreSQL from Heimdall proxies"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.proxy.id]
  }

  tags = { Name = "${var.name}-rds" }
}
