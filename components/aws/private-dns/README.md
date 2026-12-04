# private-dns

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region; configures the Route 53 hosted zone provider (route53-tags.tf) | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| vpc\_id | The VPC this account owns. In create mode the private zones are associated with it; in adopt mode the shared Profile is associated with it. Either way, a private zone or Profile association is inert unless this VPC has DNS resolution enabled — the preflight asserts it. | `string` | n/a | yes |
| dns\_mode | create — this account owns private DNS: it builds private hosted zone(s) associated with its<br/>own VPC (the default). This is the single-account path — a startup climbing the maturity ladder<br/>that wants an internal service domain, with no cross-account sharing.<br/><br/>adopt — this account participates in private DNS it does not own: it associates a Route53<br/>Profile shared to it over RAM by a shared-dns owner, so every zone the Profile carries resolves<br/>in this VPC. This is the multi-account path — a workload account under an org-level shared-dns.<br/><br/>Both modes take vpc\_id and re-export dns\_mode so a consumer can tell which shape it got. | `string` | `"create"` | no |
| private\_zones | Private hosted zone names to create and associate with this account's own VPC (create mode),<br/>e.g. ["internal.mystartup"]. external-dns writes service records into these; they resolve<br/>inside the VPC. At least one is required in create mode. | `list(string)` | `[]` | no |
| profile\_id | The Route53 Profile ID shared to this account over RAM by the shared-dns owner (adopt mode). Resolved from shared-dns's profile\_id output or its SSM parameter. Empty in create mode. | `string` | `""` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| association\_id | The Route53 Profile-to-VPC association ID (adopt mode). null in create mode, which makes no association. |
| dns\_mode | The mode this component ran in (create \| adopt). create owns private zones in this VPC; adopt associates a shared Profile. Tells a consumer which of the mode-specific outputs below to read. |
| private\_zone\_ids | Map of private zone name to hosted zone ID (create mode). Empty in adopt mode, where the zones live in the shared-dns owner behind the Profile. |
| profile\_id | The associated Route53 Profile ID (adopt mode; re-exported). null in create mode. |
| vpc\_id | The VPC the private zones or Profile were associated with. |
<!-- END_TF_DOCS -->
