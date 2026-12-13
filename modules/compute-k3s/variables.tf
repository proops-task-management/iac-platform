# ---------------------------------------------------------------------------
# compute-k3s — inputs (IRD-016 module contract).
# 2 EC2 nodes (server t3.large + agent t3.medium, ADR-021), amd64 (x86_64) AL2023, SSM-managed (no SSH).
# amd64 is REQUIRED: CI builds linux/amd64-only images (ADR-011), so the k3s
# runtime arch must match or every pod CrashLoops (exec format error). See ADR-015.
# k3s itself is installed by Ansible (D10) — user_data stays MINIMAL (IRD-014/IRD-016).
# Also owns the nightly EC2 auto-stop scheduler (needs the instance IDs).
# ---------------------------------------------------------------------------

variable "name_prefix" {
  type        = string
  description = "Resource-name prefix, e.g. proops-taskmgmt-dev (IRD-013 naming)."
}

variable "region_code" {
  type        = string
  description = "Short region code for the 6-part name {project}-{env}-{type}-{region}-{purpose}."
  default     = "apse1"
}

variable "subnet_id" {
  type        = string
  description = "Subnet for both nodes (same AZ so flannel VXLAN stays simple)."
}

variable "security_group_id" {
  type        = string
  description = "Node Security Group id (from the network module)."
}

# Two sizes, not one (ADR-021, MIN-87). The server runs the whole control plane in one
# process (~1.9 GB RSS with 105 CRDs), so on 4 GiB it thrashed under the monitoring stack
# (TSG-041) while the agent sat idle. Both MUST be amd64 to match CI's linux/amd64-only
# images (ADR-011/ADR-015) — an arm64 (Graviton) type makes every pod CrashLoop.
# The validation rejects Graviton types: they carry a `g` in the attribute letters after the
# generation digit (t4g, m7gd, c6gn, is4gen). x86 attributes (a, i, d, n, e, z, b, -flex)
# never do, and GPU families that START with g (g4dn, g5) are unaffected.
variable "server_instance_type" {
  type        = string
  description = "k3s SERVER node type, amd64 (x86_64). Default t3.large = 2 vCPU / 8 GiB: the control plane alone holds ~2 GiB (ADR-021)."
  default     = "t3.large"

  validation {
    condition     = !can(regex("^[a-z]+[0-9]+[a-z-]*g[a-z-]*\\.", var.server_instance_type))
    error_message = "server_instance_type must be amd64 (x86_64), not Graviton (ADR-011/ADR-015)."
  }
}

variable "agent_instance_type" {
  type        = string
  description = "k3s AGENT node type, amd64 (x86_64). Default t3.medium = 2 vCPU / 4 GiB (ADR-021: the agent was idle in TSG-041; revisit with D16 data)."
  default     = "t3.medium"

  validation {
    condition     = !can(regex("^[a-z]+[0-9]+[a-z-]*g[a-z-]*\\.", var.agent_instance_type))
    error_message = "agent_instance_type must be amd64 (x86_64), not Graviton (ADR-011/ADR-015)."
  }
}

variable "ami_id" {
  type        = string
  description = "Override AMI id. null => latest AL2023 x86_64 (al2023-ami-2023.*, NOT minimal — Day 31 lesson)."
  default     = null
}

variable "root_volume_gb" {
  type        = number
  description = "Root gp3 volume size (GiB)."
  default     = 20
}

variable "ssm_param_arn_prefix" {
  type        = string
  description = "SSM parameter ARN glob the node role may read (ESO node-IAM auth, IRD-019). null => /proops/* in this account/region."
  default     = null
}

variable "imds_hop_limit" {
  type        = number
  description = "IMDSv2 PUT response hop limit. 1 (the AWS default) keeps the IMDS token reply out of every pod network namespace from a pod's first packet; host processes and host-network pods (the ESO controller, ADR-018 amendment) are 0 hops away and unaffected. Do NOT raise to 2: that lets every pod reach the node role, and the NetworkPolicy deny that was meant to narrow it loses a start-up race (TSG-040, MIN-86)."
  default     = 1

  validation {
    condition     = var.imds_hop_limit >= 1 && var.imds_hop_limit <= 64
    error_message = "imds_hop_limit must be between 1 and 64 (the EC2 API range)."
  }
}

variable "ssm_transfer_bucket_arn" {
  type        = string
  description = "ARN of the S3 bucket the community.aws.aws_ssm connection stages its ephemeral Ansible module in (the plan-artifacts bucket, IRD-016 §Ansible). The node pulls/pushes the transfer object with its OWN role, so it needs s3 access here — without it the SSM connection authenticates but the first file transfer fails AccessDenied and no task runs (P0-5)."
}

variable "enable_auto_stop" {
  type        = bool
  description = "Create the nightly EC2 auto-stop scheduler (cost guardrail)."
  default     = true
}

variable "stop_cron_expression" {
  type        = string
  description = "EventBridge Scheduler expression. Default 16:00 UTC = 23:00 ICT (IRD-016)."
  default     = "cron(0 16 * * ? *)"
}

variable "stop_timezone" {
  type        = string
  description = "Timezone for stop_cron_expression."
  default     = "UTC"
}
