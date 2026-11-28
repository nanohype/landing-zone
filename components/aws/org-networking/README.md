# org-networking

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| egress\_tgw\_attachment\_id | The TGW VPC attachment of the central-egress hub (the egress-network component in the<br/>network-owner account). When set, a static 0.0.0.0/0 route to this attachment is added to<br/>the transit gateway's default route table, steering every spoke that runs centralized<br/>egress at the hub. Empty (default) = no central-egress route (the additive lever stays<br/>off). A TGW participant cannot write the owner's route tables, so this route can only be<br/>created here, on the owner side — the egress hub publishes the attachment ID for it. | `string` | `""` | no |
| enable\_ipam | Enable VPC IPAM | `bool` | `true` | no |
| enable\_resolver | Enable Route53 Resolver endpoints | `bool` | `false` | no |
| enable\_transit\_gateway | Enable Transit Gateway | `bool` | `true` | no |
| ipam\_operating\_regions | IPAM operating regions (defaults to var.region) | `list(string)` | `[]` | no |
| ipam\_pools | Map of environment sub-pools | <pre>map(object({<br/>    cidr        = string<br/>    description = string<br/>    locale      = optional(string)<br/>    tags        = optional(map(string), {})<br/>  }))</pre> | `{}` | no |
| ipam\_top\_level\_cidr | Top-level CIDR for IPAM | `string` | `"10.0.0.0/8"` | no |
| ram\_principals | List of account IDs or OU ARNs to share resources with | `list(string)` | `[]` | no |
| resolver\_rules | Map of Route53 Resolver forwarding rules | <pre>map(object({<br/>    domain_name = string<br/>    target_ips  = list(string)<br/>    rule_type   = optional(string, "FORWARD")<br/>  }))</pre> | `{}` | no |
| resolver\_subnet\_ids | Subnet IDs for resolver endpoint ENIs | `list(string)` | `[]` | no |
| resolver\_vpc\_id | VPC ID for resolver endpoints (required when enable\_resolver = true) | `string` | `""` | no |
| tags | Additional tags | `map(string)` | `{}` | no |
| tgw\_asn | ASN for the Transit Gateway | `number` | `64512` | no |
| tgw\_default\_route\_table\_association | Enable default route table association | `bool` | `true` | no |
| tgw\_default\_route\_table\_propagation | Enable default route table propagation | `bool` | `true` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| ipam\_env\_pool\_ids | Map of environment sub-pool name to pool ID |
| ipam\_id | VPC IPAM ID |
| ipam\_top\_level\_pool\_id | IPAM top-level pool ID |
| ram\_share\_arn | RAM resource share ARN for Transit Gateway |
| resolver\_inbound\_endpoint\_id | Route53 Resolver inbound endpoint ID |
| resolver\_outbound\_endpoint\_id | Route53 Resolver outbound endpoint ID |
| resolver\_rule\_ids | Map of resolver rule name to rule ID |
| transit\_gateway\_arn | Transit Gateway ARN |
| transit\_gateway\_id | Transit Gateway ID |
<!-- END_TF_DOCS -->
