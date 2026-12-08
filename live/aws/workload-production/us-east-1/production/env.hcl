locals {
  environment         = "production"
  cost_center         = "platform-engineering"
  business_unit       = "engineering"
  data_classification = "confidential"
  compliance          = "soc2"
  repository          = "nanohype/landing-zone"
  owner               = "platform-engineering"

  # The cluster's observability tier, which cluster-bootstrap and observability
  # both read. Pinned explicitly rather than inheriting the floor default: this
  # cluster already runs the full LGTM stack, and letting it fall to floor would
  # delete Loki, Tempo and the Grafana operator out from under live telemetry.
  observability_tier = "full"
}
