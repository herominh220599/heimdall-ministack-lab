resource "aws_db_subnet_group" "pg" {
  name       = "${var.name}-pg"
  subnet_ids = local.subnet_ids
}

resource "aws_rds_cluster" "pg" {
  cluster_identifier     = "${var.name}-pg"
  engine                 = "aurora-postgresql"
  engine_version         = var.pg_engine_version
  database_name          = var.pg_database_name
  master_username        = var.pg_master_username
  master_password        = var.pg_master_password
  db_subnet_group_name   = aws_db_subnet_group.pg.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  storage_encrypted      = true
  skip_final_snapshot    = true
  apply_immediately      = true
}

# Writer first, then readers: on MiniStack the first member becomes the writer and
# each reader is bootstrapped with pg_basebackup from it, so ordering matters.
resource "aws_rds_cluster_instance" "writer" {
  identifier           = "${var.name}-pg-1"
  cluster_identifier   = aws_rds_cluster.pg.id
  engine               = aws_rds_cluster.pg.engine
  engine_version       = aws_rds_cluster.pg.engine_version
  instance_class       = var.pg_instance_class
  db_subnet_group_name = aws_db_subnet_group.pg.name
  promotion_tier       = 0
  apply_immediately    = true
}

resource "aws_rds_cluster_instance" "reader" {
  count                = var.pg_reader_count
  identifier           = "${var.name}-pg-${count.index + 2}"
  cluster_identifier   = aws_rds_cluster.pg.id
  engine               = aws_rds_cluster.pg.engine
  engine_version       = aws_rds_cluster.pg.engine_version
  instance_class       = var.pg_instance_class
  db_subnet_group_name = aws_db_subnet_group.pg.name
  promotion_tier       = 1
  apply_immediately    = true

  depends_on = [aws_rds_cluster_instance.writer]
}
