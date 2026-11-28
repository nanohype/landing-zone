# dns

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| domain\_name | Primary domain name this component owns (create) or references (adopt), e.g. example.com. In adopt mode the resolved zone's name must equal this value — the adopt preflight asserts it. | `string` | n/a | yes |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region; configures the Route 53 hosted zone provider (route53-tags.tf) | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| acm\_certificates | Map of ACM certificates to create with DNS validation against the primary zone. Create mode only — DNS validation writes records into the zone, which only the owner can do. | <pre>map(object({<br/>    domain_name               = string<br/>    subject_alternative_names = optional(list(string), [])<br/>    wait_for_validation       = optional(bool, true)<br/>  }))</pre> | `{}` | no |
| adopt\_zone\_id | Route53 hosted zone ID to resolve and re-export (adopt mode). Empty in create mode. | `string` | `""` | no |
| dns\_mode | create — this component owns a public hosted zone: it builds the zone, its subdomain<br/>zones, DNS-validated ACM certificates, and optional DNSSEC signing (the default).<br/><br/>adopt — this component references a public hosted zone it does not own (one created in<br/>another account or out of band). It builds nothing: it resolves the zone from<br/>adopt\_zone\_id via a read-only data source and re-exports its id / name servers through<br/>the same outputs, so a consumer wires against one interface either way. Certificate<br/>issuance and DNSSEC belong to whoever owns the zone, so those levers are create-only. | `string` | `"create"` | no |
| enable\_dnssec | Enable DNSSEC signing on the primary hosted zone. Create mode only — signing belongs to the zone owner. | `bool` | `false` | no |
| subdomain\_prefixes | Additional same-account subdomains to create zones for and delegate from the primary (e.g. ["api", "app"]). Create mode only. | `list(string)` | `[]` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| acm\_certificate\_arns | Map of certificate key to ACM certificate ARN (create mode only; adopt mode issues no certificates). |
| dns\_mode | The mode this component ran in (create \| adopt). create owns the zone; adopt references a zone owned elsewhere and re-exports it. |
| domain\_name | The primary domain name |
| hosted\_zone\_id | The ID of the primary hosted zone — built in create mode, resolved from adopt\_zone\_id in adopt mode. Always a real zone id; never empty. |
| hosted\_zone\_name\_servers | Name servers for the primary hosted zone (use for domain delegation). Resolves in both modes. |
| subdomain\_name\_servers | Map of subdomain prefix to name servers (create mode only). |
| subdomain\_zone\_ids | Map of subdomain prefix to hosted zone ID (create mode only; empty in adopt mode, which owns no subdomains). |
<!-- END_TF_DOCS -->
