variable "name" {
  description = "Name for the host and everything belonging to it. Also the value of the Service tag the deploy role is limited to."
  type        = string
  default     = "pr-hygiene"
}

variable "hostname" {
  description = "Public host name. The service's URL is https://<hostname>, with no trailing slash."
  type        = string
}

variable "zone_id" {
  description = "Route 53 zone that holds the host name."
  type        = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_id" {
  description = "A public subnet. The data volume is created in its availability zone."
  type        = string
}

variable "ipam_pool_id" {
  description = "IPAM pool of owned public addresses the Elastic IP is taken from."
  type        = string
}

variable "instance_type" {
  description = "An ARM64 type: the image is built for linux/arm64."
  type        = string
  default     = "t4g.small"
}

variable "data_volume_size" {
  description = "Size of the volume that holds the database, in GiB. The service expects well under 1."
  type        = number
  default     = 10
}

variable "backup_retention_days" {
  description = "Days a daily backup is kept. A backup still holds what an opt-out or account deletion removed, so never longer than 13 months (the service's README, Backup)."
  type        = number
  default     = 90

  validation {
    condition     = var.backup_retention_days >= 7 && var.backup_retention_days <= 395
    error_message = "Between 7 and 395 days."
  }
}

variable "decisions" {
  description = <<-EOT
    The decisions service (dashpay/pr-status-viewer), run on this host beside
    the PR Hygiene service. Null leaves it off.

    hostname: its public host name, in the same zone.
    image_repository: where its image is pulled from, by digest. Must be
      readable without a login.
    signin_client_id: the client id of the sign-in GitHub App (not its
      numeric App id). Null leaves browser sign-in off; the service is then
      used with device tokens only. The App's client secret is not given
      here: it is put on the host with `sudo decisions-secret`, before or
      after, and until it is there the service runs without sign-in.
    backup_retention_days: days a daily copy of the register is kept.
    wake_hook_url: the address of this service's wake hook on the status
      console (https://<console>/api/hooks/<name>), which tells the host
      when a release's image is published. Null leaves it to the timer.
    github_repository, github_environment: a job in this environment of this
      repository may run the deploy document. Null leaves that off, and
      deploys are run by an operator. Set it only once the environment
      exists and is restricted (decisions.tf says why).
  EOT
  type = object({
    hostname              = string
    image_repository      = optional(string, "ghcr.io/dashpay/decisions-service")
    signin_client_id      = optional(string)
    backup_retention_days = optional(number, 90)
    wake_hook_url         = optional(string)
    github_repository     = optional(string)
    github_environment    = optional(string, "production")
  })
  default = null

  validation {
    condition     = var.decisions == null ? true : can(regex("^[a-z0-9][a-z0-9./_-]*$", var.decisions.image_repository))
    error_message = "image_repository is a registry path in lower case with no tag and no digest, such as ghcr.io/dashpay/decisions-service."
  }

  validation {
    condition     = var.decisions == null ? true : var.decisions.signin_client_id == null ? true : can(regex("^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$", var.decisions.signin_client_id))
    error_message = "signin_client_id is a GitHub App client id."
  }

  validation {
    condition     = var.decisions == null ? true : var.decisions.wake_hook_url == null ? true : can(regex("^https://[A-Za-z0-9.-]+/api/hooks/[a-z][a-z0-9-]{0,39}$", var.decisions.wake_hook_url))
    error_message = "wake_hook_url is https://<console>/api/hooks/<name>, with no /wait at the end."
  }

  validation {
    condition     = var.decisions == null ? true : var.decisions.backup_retention_days >= 7 && var.decisions.backup_retention_days <= 395
    error_message = "backup_retention_days: between 7 and 395 days."
  }
}

variable "github_oidc_provider_arn" {
  type = string
}

variable "github_repository" {
  description = "owner/name of the repository whose workflow builds and deploys the image."
  type        = string
}

variable "github_environment" {
  description = "The GitHub environment the deploy job runs in. Restrict it to the protected branch in the repository's settings: that restriction is what keeps other branches from deploying."
  type        = string
}
