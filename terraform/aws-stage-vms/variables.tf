variable "stage" {
  description = "Kargo stage whose VMs this state manages."
  type        = string

  validation {
    condition     = contains(["dev", "qa", "prod-east", "prod-west"], var.stage)
    error_message = "stage must be one of: dev, qa, prod-east, prod-west."
  }
}

variable "ami_id" {
  description = "Base image to launch. Changing it replaces the instances."
  type        = string

  validation {
    condition     = can(regex("^ami-[0-9a-f]{8,17}$", var.ami_id))
    error_message = "ami_id must look like ami-0123456789abcdef0."
  }
}

variable "instance_type" {
  description = "EC2 instance type (arm64)."
  type        = string
  default     = "t4g.micro"
}
