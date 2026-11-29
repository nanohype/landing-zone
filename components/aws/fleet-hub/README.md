# fleet-hub

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| oidc\_issuer | OIDC issuer host of the hub cluster, no scheme (`oidc.eks.<region>.amazonaws.com/id/<id>`) | `string` | n/a | yes |
| oidc\_provider\_arn | OIDC provider ARN of the management (hub) EKS cluster — from the cluster component | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| environment | Environment name for the management hub (tags + SSM path) | `string` | `"management"` | no |
| state\_bucket\_name | S3 bucket holding the vended clusters' OpenTofu state (provider-opentofu<br/>backend). Unlike the repo's per-cluster/per-tenant buckets, this name carries<br/>NO account-id element by deliberate exception: it is a cross-repo bootstrap<br/>contract — the eks-fleet<br/>provider-opentofu backend and rackctl's preflight resolve state against this<br/>name before any in-cluster SSM lookup is possible, so an account-qualified name<br/>would break discovery-free bootstrap. Global S3 uniqueness comes from the<br/>`nanohype-` org prefix; a fork rebrands that prefix rather than appending an<br/>account id. | `string` | `"nanohype-eks-fleet-tfstate"` | no |
| tags | Common resource tags | `map(string)` | `{}` | no |
| team | Owning team tag | `string` | `"platform"` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| hub\_permissions\_boundary\_arn | ARN of the permissions boundary capping the hub role |
| hub\_role\_arn | ARN of the eks-fleet-crossplane IRSA role the hub's provider-opentofu pod assumes |
| hub\_role\_name | Name of the eks-fleet-crossplane hub role |
| state\_bucket\_arn | ARN of the fleet OpenTofu state bucket |
| state\_bucket\_name | Name of the fleet OpenTofu state bucket |
<!-- END_TF_DOCS -->
