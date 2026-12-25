variable "region" {
  description = "Commercial AWS region offering the requested NVMe instance type."
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Environment name and tag used to restrict controller permissions."
  type        = string
  default     = "blood-boiler"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,34}[a-z0-9]$", var.name))
    error_message = "Choose 3 to 36 lowercase alphanumeric or hyphen characters, starting with a letter and ending in a letter or number."
  }
}

variable "instance_type" {
  type    = string
  default = "c8id.4xlarge"
  validation {
    condition     = contains(keys(local.worker_profiles), var.instance_type)
    error_message = "Choose a supported single-NVMe x86 C8id builder size."
  }
}

variable "availability_zone" {
  description = "Pin launches to one AZ. By default try all available standard AZs offering the instance type."
  type        = string
  default     = null
}

variable "ami_id" {
  description = "Optional Canonical Ubuntu 24.04 amd64 AMI pin for this region. Otherwise select the most recent matching image."
  type        = string
  default     = null
  validation {
    condition     = var.ami_id == null || can(regex("^ami-[0-9a-f]{17}$", var.ami_id))
    error_message = "Use a valid regional AMI ID."
  }
}

variable "controller_image_digest" {
  description = "Digest of the controller image in this stack's ECR repository. Required after repository bootstrap."
  type        = string
  default     = ""
  validation {
    condition     = var.controller_image_digest == "" || can(regex("^sha256:[a-f0-9]{64}$", var.controller_image_digest))
    error_message = "Use the complete sha256: digest from ECR."
  }
}

variable "idle_seconds" {
  type    = number
  default = 600
  validation {
    condition     = floor(var.idle_seconds) == var.idle_seconds && var.idle_seconds >= 120
    error_message = "Use at least 120 seconds to allow for heartbeat intervals."
  }
}

variable "max_seconds" {
  type    = number
  default = 21600
  validation {
    condition     = floor(var.max_seconds) == var.max_seconds && var.max_seconds >= 900
    error_message = "The lifetime must allow at least 15 minutes for provisioning."
  }
}

variable "dist" {
  description = "Directory containing worker, cache and toolchain.tar.zst, relative to the Terraform root."
  type        = string
  default     = "../dist"
}

variable "hosted" {
  description = "Dedicated tenant stack managed by the hosted gateway. Use separate state for each tenant."
  type        = bool
  default     = false
}

variable "enrollment_function" {
  description = "Base name of the same-region enrollment Lambda. Its alias must match the hosted project name."
  type        = string
  default     = ""
  validation {
    condition     = var.hosted ? can(regex("^[a-zA-Z0-9_-]{1,64}$", var.enrollment_function)) && var.enrollment_function != var.name : var.enrollment_function == ""
    error_message = "Hosted projects require a separate unqualified enrollment function name. Leave it empty when self-hosting."
  }
}
