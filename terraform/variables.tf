# ---- Written by lab.sh to lab.auto.tfvars.json, do not set these by hand ----

variable "name" {
  description = "Prefix for every resource name. Also the EKS cluster and RDS instance name."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,18}[a-z0-9]$", var.name)) && !strcontains(var.name, "--")
    error_message = "Use 3-20 characters: lowercase letters, digits and single hyphens, starting with a letter."
  }
}

variable "account_id" {
  type = string
}

variable "region" {
  type = string

  validation {
    condition = contains([
      "us-east-1", "us-west-2", "ap-southeast-2", "ap-northeast-1", "eu-central-1", "eu-west-1",
    ], var.region)
    error_message = "AWS Ops Agent is not available in that region. Use us-east-1, us-west-2, ap-southeast-2, ap-northeast-1, eu-central-1 or eu-west-1."
  }
}

variable "grafana_allowed_cidrs" {
  description = "Networks allowed to open Grafana."
  type        = list(string)
}

# ---- Optional settings: put overrides in terraform/terraform.tfvars ----

variable "app_allowed_cidrs" {
  description = "Networks allowed to open the app. Anyone who can reach it can call /suicide."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "kubernetes_version" {
  type    = string
  default = "1.36"
}

variable "node_instance_type" {
  description = "Must be x86_64, because lab.sh builds the image for linux/amd64."
  type        = string
  default     = "t3.medium"
}

variable "db_instance_class" {
  type    = string
  default = "db.t4g.micro"
}

variable "db_multi_az" {
  description = "Standby database in a second zone. Set to false for faster stops and a lower price."
  type        = bool
  default     = false
}

variable "log_retention_days" {
  type    = number
  default = 7
}
