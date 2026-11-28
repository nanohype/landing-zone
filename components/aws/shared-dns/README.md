# shared-dns

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| private\_zones | Private hosted zone names this component owns and attaches to the Profile, e.g.<br/>["internal.nanohype"]. external-dns in an adopting cluster writes service records into<br/>these; the Profile makes them resolve in every associated cluster VPC. At least one is<br/>required — a Profile with no zones shares nothing. | `list(string)` | n/a | yes |
| region | AWS region; configures the Route 53 hosted zone provider (route53-tags.tf) | `string` | n/a | yes |
| seed\_vpc\_id | A VPC in THIS (owner) account used to seed the private hosted zones at creation. Route53<br/>requires every private hosted zone to be associated with a VPC in the same account that<br/>creates it — the zone cannot be created VPC-less. This is that VPC (the network-owner<br/>account's shared VPC, from shared-network). The zones are then attached to the Route53<br/>Profile, which propagates them to every consumer VPC that associates the shared Profile —<br/>so the seed VPC is a creation requirement, not the resolution path. | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| consumer\_account\_ids | Workload account IDs that receive the Profile over AWS RAM. Each associates the shared<br/>Profile with its cluster VPC (via the private-dns component) to resolve the private zones.<br/>allow\_external\_principals stays false, so every id must be an org member. | `list(string)` | `[]` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| private\_zone\_ids | Map of private zone name to hosted zone ID. |
| private\_zone\_names | The private zone names this Profile carries. |
| profile\_arn | The Route53 Profile ARN. |
| profile\_id | The Route53 Profile ID. A consuming workload account feeds this into the private-dns component's profile\_id to associate the Profile with its cluster VPC. |
| ram\_share\_arn | ARN of the RAM resource share carrying the Profile (empty when no consumers are declared). |
<!-- END_TF_DOCS -->
