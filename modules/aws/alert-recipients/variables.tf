variable "paging_endpoint_parameter" {
  description = "Name of the SSM String parameter in this account holding the paging service's HTTPS integration URL. Empty pages no one. The calling component validates the name where it enters the root."
  type        = string
  default     = ""
}

variable "alert_email_parameter" {
  description = "Name of the SSM String parameter in this account holding the alert email address. Empty emails no one. The calling component validates the name where it enters the root."
  type        = string
  default     = ""
}

variable "paged_topic_arns" {
  description = "Topics the paging endpoint subscribes to, keyed by a name the caller fixes (critical, warning, break_glass). Keys must be known at plan; the ARNs need not be."
  type        = map(string)
  default     = {}
}

variable "emailed_topic_arns" {
  description = "Topics the alert email subscribes to, keyed the same way as paged_topic_arns."
  type        = map(string)
  default     = {}
}
