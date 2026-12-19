variable "region" {
  description = "Region of the existing control-plane VPC."
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Tunnel and security-group name."
  type        = string
  default     = "clay-control"
}

variable "aws_profile" {
  description = "Local profile for a future authorized deployment in clay-prod."
  type        = string
}

variable "aws_account_id" {
  description = "Existing clay-prod account ID."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "Supply a 12-digit AWS account ID."
  }
}

variable "vpc_id" {
  description = "Existing control-plane VPC."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-f]+$", var.vpc_id))
    error_message = "Supply a VPC ID."
  }
}

variable "cloudflare_account_id" {
  description = "Existing Cloudflare account ID."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.cloudflare_account_id))
    error_message = "Supply a 32-character lowercase hexadecimal Cloudflare account ID."
  }
}

variable "cloudflare_zone_id" {
  description = "Existing Cloudflare zone containing both public hostnames."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.cloudflare_zone_id))
    error_message = "Supply a 32-character lowercase hexadecimal Cloudflare zone ID."
  }
}

variable "hostnames" {
  description = "Distinct app and download FQDNs in the supplied Cloudflare zone."
  type = object({
    app      = string
    download = string
  })

  validation {
    condition = length(distinct(values(var.hostnames))) == 2 && alltrue([
      for host in values(var.hostnames) : length(host) <= 253 &&
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", host))
    ])
    error_message = "Supply two distinct lowercase FQDNs without wildcards, schemes, ports or trailing dots."
  }
}

variable "origin_ports" {
  description = "App and download HTTP ports on the control box's loopback interface."
  type = object({
    app      = number
    download = number
  })
  default = {
    app      = 4747
    download = 4748
  }

  validation {
    condition = length(distinct(values(var.origin_ports))) == 2 && alltrue([
      for port in values(var.origin_ports) : port == floor(port) && port >= 1024 && port <= 65535 && port != 20241
    ])
    error_message = "Supply distinct integer ports from 1024 through 65535, excluding the tunnel metrics port 20241."
  }
}
