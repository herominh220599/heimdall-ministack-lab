# ---- target -------------------------------------------------------------------
variable "ministack_endpoint" {
  description = "MiniStack URL (e.g. http://localhost:4566). Empty = real AWS."
  type        = string
  default     = ""
}

variable "region" {
  type    = string
  default = "ap-southeast-1"
}

variable "name" {
  description = "Prefix for every resource name."
  type        = string
  default     = "hd"
}

# ---- network ------------------------------------------------------------------
variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "azs" {
  description = "One private subnet per AZ; the ASG and NLB span all of them."
  type        = list(string)
  default     = ["ap-southeast-1a", "ap-southeast-1b", "ap-southeast-1c"]
}

variable "client_cidrs" {
  description = "Who may connect to the NLB on the proxy port (NLB preserves client IPs)."
  type        = list(string)
  default     = ["10.0.0.0/8"]
}

# ---- Heimdall proxies (ASG) ---------------------------------------------------
variable "proxy_ami_id" {
  description = "MiniStack: the AMI id printed by scripts/register-ami.sh. Real AWS: leave empty to use the Marketplace SSM parameter."
  type        = string
  default     = ""
}

variable "proxy_ami_ssm_parameter" {
  description = "Heimdall Marketplace AMI SSM path (default: ARM Enterprise Edition)."
  type        = string
  default     = "/aws/service/marketplace/prod-6k3x2q5j7vg32/latest"
}

variable "proxy_instance_type" {
  type    = string
  default = "m7g.large"
}

variable "proxy_port" {
  description = "Listen port configured on the Heimdall VDB."
  type        = number
  default     = 5432
}

variable "proxy_health_check_port" {
  description = "Heimdall healthCheckPort (HTTP GET /status). null = plain TCP check on proxy_port."
  type        = number
  default     = null
}

variable "asg_min_size" {
  type    = number
  default = 2
}

variable "asg_max_size" {
  type    = number
  default = 6
}

variable "asg_desired_capacity" {
  description = "Initial size only - later changes are made with set-desired-capacity / scaling policy."
  type        = number
  default     = 2
}

variable "asg_cpu_target" {
  description = "Target-tracking CPU % (acts on real AWS; MiniStack stores it but never fires it)."
  type        = number
  default     = 60
}

variable "max_instance_lifetime" {
  description = "Seconds before the ASG recycles a proxy (0 = off, min 86400). Useful against slow resource leaks."
  type        = number
  default     = 0
}

# ---- Heimdall Central Manager / VDB --------------------------------------------
variable "heimdall_manager_host" {
  type    = string
  default = "heimdall-manager"
}

variable "heimdall_manager_port" {
  type    = number
  default = 8087
}

variable "vdb_name" {
  type    = string
  default = "hd-pg-vdb"
}

variable "vdb_access_key" {
  description = "VDB access key, or secret:<name> to read it from Secrets Manager."
  type        = string
  default     = "CHANGE_ME_VDB_ACCESS_KEY"
}

variable "vdb_secret_key" {
  description = "VDB secret key (leave empty when vdb_access_key uses secret:)."
  type        = string
  default     = "CHANGE_ME_VDB_SECRET_KEY"
  sensitive   = true
}

# ---- Aurora PostgreSQL (3 nodes) ------------------------------------------------
variable "pg_engine_version" {
  description = "Must appear in: aws rds describe-db-engine-versions --engine aurora-postgresql"
  type        = string
  default     = "16.15"
}

variable "pg_instance_class" {
  type    = string
  default = "db.r6g.large"
}

variable "pg_reader_count" {
  description = "Readers in addition to the writer (2 = 3-node cluster)."
  type        = number
  default     = 2
}

variable "pg_database_name" {
  type    = string
  default = "appdb"
}

variable "pg_master_username" {
  type    = string
  default = "hdadmin"
}

variable "pg_master_password" {
  type      = string
  sensitive = true
}
