output "nlb_dns_name" {
  description = "Real AWS: point applications here. MiniStack: use localhost:6432 (hd-nlb) instead."
  value       = aws_lb.proxy.dns_name
}

output "asg_name" {
  value = aws_autoscaling_group.proxy.name
}

output "target_group_arn" {
  value = aws_lb_target_group.proxy.arn
}

output "pg_writer_endpoint" {
  description = "Heimdall data source - primary (read/write)."
  value       = aws_rds_cluster.pg.endpoint
}

output "pg_reader_endpoint" {
  value = aws_rds_cluster.pg.reader_endpoint
}

output "pg_instance_endpoints" {
  description = "Per-node endpoints - use the readers as Heimdall read sources for R/W split."
  value = merge(
    { (aws_rds_cluster_instance.writer.identifier) = aws_rds_cluster_instance.writer.endpoint },
    { for r in aws_rds_cluster_instance.reader : r.identifier => r.endpoint }
  )
}
