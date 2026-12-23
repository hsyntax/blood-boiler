variable "region" {
  description = "Commercial AWS region offering the requested NVMe instance type."
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Environment name and tag used to restrict controller permissions."
  type        = string
  default     = "blood-builder"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,34}[a-z0-9]$", var.name))
    error_message = "Choose 3 to 36 lowercase alphanumeric or hyphen characters, starting with a letter and ending in a letter or number."
  }
}

variable "instance_type" {
  type    = string
  default = "c8id.8xlarge"
  validation {
    condition     = contains(["c8id.8xlarge", "c8id.16xlarge"], var.instance_type)
    error_message = "Choose a supported single-NVMe x86 C8id builder size."
  }
}

variable "availability_zone" {
  description = "Optional AZ override. Defaults to the first available AZ offering the instance type."
  type        = string
  default     = null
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
  default = 900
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
