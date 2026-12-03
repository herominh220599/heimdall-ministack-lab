data "aws_ssm_parameter" "proxy_ami" {
  count = var.proxy_ami_id == "" ? 1 : 0
  name  = var.proxy_ami_ssm_parameter
}

locals {
  proxy_ami_id = var.proxy_ami_id != "" ? var.proxy_ami_id : nonsensitive(data.aws_ssm_parameter.proxy_ami[0].value)
}

# ---- instance role (subset of Heimdall's least-privilege proxy policy) -----------
resource "aws_iam_role" "proxy" {
  name = "${var.name}-proxy"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "proxy" {
  name = "${var.name}-proxy"
  role = aws_iam_role.proxy.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "DiscoverPeersAndDatabases"
        Effect   = "Allow"
        Action   = ["ec2:DescribeInstances", "rds:DescribeDBClusters", "rds:DescribeDBInstances"]
        Resource = "*"
      },
      {
        Sid      = "ProxyMetricsAndLogs"
        Effect   = "Allow"
        Action   = ["cloudwatch:PutMetricData", "logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "*"
      },
      {
        Sid      = "VdbCredentialsFromSecretsManager"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = "arn:aws:secretsmanager:*:*:secret:heimdall/*"
      }
    ]
  })
}

resource "aws_iam_instance_profile" "proxy" {
  name = "${var.name}-proxy"
  role = aws_iam_role.proxy.name
}

# ---- launch template ---------------------------------------------------------------
resource "aws_launch_template" "proxy" {
  name_prefix   = "${var.name}-proxy-"
  image_id      = local.proxy_ami_id
  instance_type = var.proxy_instance_type

  iam_instance_profile {
    arn = aws_iam_instance_profile.proxy.arn
  }

  vpc_security_group_ids = [aws_security_group.proxy.id]

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  # Real AWS only - MiniStack ignores user_data (config is mounted via EC2_DOCKER_FLAGS).
  user_data = base64encode(templatefile("${path.module}/user_data.sh.tftpl", {
    hd_host        = var.heimdall_manager_host
    hd_port        = var.heimdall_manager_port
    vdb_name       = var.vdb_name
    vdb_access_key = var.vdb_access_key
    vdb_secret_key = var.vdb_secret_key
  }))

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${var.name}-proxy", Role = "heimdall-proxy" }
  }
}

# ---- auto scaling group ----------------------------------------------------------------
resource "aws_autoscaling_group" "proxy" {
  name                      = "${var.name}-proxy-asg"
  min_size                  = var.asg_min_size
  max_size                  = var.asg_max_size
  desired_capacity          = var.asg_desired_capacity
  vpc_zone_identifier       = local.subnet_ids
  target_group_arns         = [aws_lb_target_group.proxy.arn]
  health_check_type         = "ELB"
  health_check_grace_period = 180
  max_instance_lifetime     = var.max_instance_lifetime
  wait_for_capacity_timeout = local.ministack ? "0" : "10m"
  termination_policies      = ["OldestInstance"]

  launch_template {
    id      = aws_launch_template.proxy.id
    version = aws_launch_template.proxy.latest_version
  }

  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 50
    }
  }

  tag {
    key                 = "Name"
    value               = "${var.name}-proxy"
    propagate_at_launch = true
  }

  lifecycle {
    ignore_changes = [desired_capacity] # owned by scaling policy / set-desired-capacity after creation
  }
}

resource "aws_autoscaling_policy" "cpu" {
  name                   = "${var.name}-proxy-cpu"
  autoscaling_group_name = aws_autoscaling_group.proxy.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
    target_value = var.asg_cpu_target
  }
}
