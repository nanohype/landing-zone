# Uniform envcommon interface variable — every component declares it for live/_envcommon wiring; not consumed here.
# tflint-ignore: terraform_unused_declarations
variable "environment" {
  description = "Environment name (development, staging, production)"
  type        = string

  # Format contract, not a closed enum: the platform legitimately uses development, staging,
  # production, prod, hub, org, management, and per-workload derivations, so pinning a
  # fixed set would reject valid environments. This still catches empty/uppercase/typo'd
  # values before they flow into resource names, tags, and SSM paths.
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.environment))
    error_message = "environment must be lowercase, start with a letter, and contain only letters, digits, and hyphens."
  }
}

variable "region" {
  description = "AWS region"
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster name (for CloudWatch metrics)"
  type        = string
}

variable "observability_tier" {
  description = "The cluster's observability tier, the value cluster-bootstrap publishes: floor (the gateway writes metrics, logs and traces to CloudWatch and X-Ray) or full (to Amazon Managed Prometheus, Loki and Tempo instead, with Grafana). On floor, where no Grafana rule is evaluated, this component pages on a Falco detection at Critical or above while enable_cluster_alarms is on; on full a Grafana rule pages on it, and a second alarm would page twice. Envcommon passes the environment's value from env.hcl, the one cluster-bootstrap reads."
  type        = string
  default     = "floor"

  validation {
    condition     = contains(["floor", "full"], var.observability_tier)
    error_message = "observability_tier must be floor or full."
  }
}

variable "otel_log_retention_days" {
  description = "On a floor-tier cluster, how many days this component keeps /aws/otel/<cluster_name>/logs, the log group the cluster's OpenTelemetry gateway writes every pod's logs to and Falco's page reads. The component creates the group before the gateway first writes. The gateway's own log_retention, 30 in eks-gitops, applies only to a group the exporter creates itself, so keep the two equal. A full-tier cluster's gateway sends its logs to Loki, so there the component creates no group and this is not read."
  type        = number
  default     = 30

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.otel_log_retention_days)
    error_message = "otel_log_retention_days must be a retention CloudWatch Logs accepts: 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288 or 3653."
  }
}

variable "observability_mode" {
  description = <<-EOT
    create — this component owns its alert delivery: it builds its own severity SNS topics,
    their CMK, and their policies, and points its alarms at them (the default).

    adopt — this component participates in fleet-wide alert delivery it does not own. It builds
    no topics: it points the same alarms at the central topics shared-observability owns
    (adopt_topic_arns) and re-exports them through the same sns_topic_arns output, so a consumer
    wires against one interface either way. Alarm definitions stay local in both modes.
  EOT
  type        = string
  default     = "create"

  validation {
    condition     = can(regex("^(create|adopt)$", var.observability_mode))
    error_message = "observability_mode must be exactly \"create\" or \"adopt\"."
  }
}

variable "adopt_topic_arns" {
  description = "Central alert topic ARNs by severity (critical/warning/info), from shared-observability's sns_topic_arns output. Required in adopt mode; the alarms publish here instead of to local topics."
  type        = map(string)
  default     = {}

  validation {
    condition     = var.observability_mode != "adopt" || alltrue([for sev in ["critical", "warning", "info"] : can(var.adopt_topic_arns[sev])])
    error_message = "adopt_topic_arns must carry critical, warning, and info ARNs when observability_mode = adopt."
  }

  # create builds its own topics, so an adopt reference to foreign topics is meaningless there.
  validation {
    condition     = var.observability_mode != "create" || length(var.adopt_topic_arns) == 0
    error_message = "adopt_topic_arns is an adopt-mode input and does not apply when observability_mode = create — leave it empty."
  }
}

variable "alert_email_endpoints" {
  description = "Email addresses for SNS alerts (create mode only — in adopt mode, subscriptions belong to the central topics shared-observability owns)."
  type        = list(string)
  default     = []

  # adopt mode publishes to central topics it does not own; subscribing pagers to them is the
  # owner's job. Reject the combination rather than silently ignoring it.
  validation {
    condition     = var.observability_mode != "adopt" || length(var.alert_email_endpoints) == 0
    error_message = "alert_email_endpoints is a create-mode lever — in adopt mode the central topics' subscriptions are owned by shared-observability, so leave it empty."
  }
}

variable "enable_cluster_alarms" {
  description = "Enable EKS CloudWatch alarms"
  type        = bool
  default     = true
}

variable "enable_dashboard" {
  description = "Enable CloudWatch dashboard"
  type        = bool
  default     = true
}

variable "alarm_config" {
  description = "Alarm thresholds configuration"
  type = object({
    cpu_utilization_threshold    = number
    memory_utilization_threshold = number
    node_not_ready_period        = number
    api_server_error_threshold   = number
  })
  default = {
    cpu_utilization_threshold    = 80
    memory_utilization_threshold = 80
    node_not_ready_period        = 300
    api_server_error_threshold   = 5
  }
}

variable "team" {
  description = "Owning team for this component"
  type        = string
}

variable "tags" {
  description = "Additional tags"
  type        = map(string)
  default     = {}
}

variable "enable_slo_alarms" {
  description = <<-EOT
    Declare the cluster availability SLO: the burn-rate window alarms, their pair
    composites, and the SLO row on the dashboard.

    Requires the enhanced Container Insights control-plane metric set, which the
    cluster component enables — the SLI reads apiserver_request_total and
    apiserver_request_total_5xx, the same series the API-server alarm already
    depends on. Rides enable_cluster_alarms: without the per-severity composites
    there is nothing for a burn-rate pair to roll up into.
  EOT
  type        = bool
  default     = true
}

variable "slo_availability_objective" {
  description = <<-EOT
    Target fraction of API-server requests that are not 5xx, measured over a
    rolling 30 days. The error budget is 1 - this, and a burn rate of 1.0 spends
    that budget exactly over the window.

    Three nines is the default because it is the standard's default objective for
    an availability SLI, not because it is the right number for any particular
    cluster: the budget it implies is about 43 minutes of full outage per 30 days.
    Raising it narrows the budget and makes every burn-rate alarm fire sooner.
  EOT
  type        = number
  default     = 0.999

  validation {
    condition     = var.slo_availability_objective > 0 && var.slo_availability_objective < 1
    error_message = "slo_availability_objective is a fraction strictly between 0 and 1 (0.999 = three nines). At 1 the error budget is zero and every burn-rate alarm divides by zero."
  }

  # An objective looser than two nines makes the alarms nearly unfireable and the
  # SLO decorative; if that is genuinely the target, the SLO is the wrong control.
  validation {
    condition     = var.slo_availability_objective >= 0.99
    error_message = "slo_availability_objective below 0.99 leaves a budget so wide the burn-rate alarms cannot practically fire — an SLO that never alerts is a dashboard, not an objective."
  }
}

variable "paging_endpoint_parameter" {
  description = "Name of an SSM String parameter in this account holding the paging service's HTTPS integration URL. Set, the critical and warning topics subscribe it over HTTPS, so their alerts reach the on-call; info reaches no one. The URL stays out of this public repository: the owner writes it once per account (docs/operations.md, Alert recipients), and a plan fails while it is missing. A String rather than a SecureString, so the read-only plan and drift roles can read it without kms:Decrypt; the subscription holds the URL in state and in SNS either way. Empty subscribes nothing. Create mode only: in adopt mode the topics are shared-observability's, and the parameter is named there."
  type        = string
  default     = ""

  validation {
    condition     = var.paging_endpoint_parameter == "" || can(regex("^(/[A-Za-z0-9_.-]+)+$", var.paging_endpoint_parameter))
    error_message = "paging_endpoint_parameter must be an SSM parameter name: a path starting with /."
  }

  validation {
    condition     = var.observability_mode == "create" || var.paging_endpoint_parameter == ""
    error_message = "paging_endpoint_parameter subscribes the topics only create mode builds. In adopt mode name it on shared-observability, which owns the central topics."
  }
}
