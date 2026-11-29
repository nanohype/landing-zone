# portal-hub

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| oidc\_issuer | The hub EKS cluster's OIDC issuer URL (with or without https://; the scheme is stripped) | `string` | n/a | yes |
| oidc\_provider\_arn | ARN of the hub EKS cluster's IAM OIDC provider | `string` | n/a | yes |
| state\_bucket\_name | S3 bucket holding portal's OpenTofu state (the chart's objectStore.bucket) | `string` | n/a | yes |
| namespace | Kubernetes namespace the portal worker ServiceAccount lives in | `string` | `"portal"` | no |
| role\_name | Name of the portal hub worker IRSA role | `string` | `"portal-worker"` | no |
| service\_account\_name | The portal worker ServiceAccount name (the chart names it `<release>-worker`) | `string` | `"portal-worker"` | no |
| tags | Common resource tags | `map(string)` | `{}` | no |
| team | Owning team tag | `string` | `"platform"` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| hub\_permissions\_boundary\_arn | ARN of the permissions boundary capping the portal worker role |
| hub\_role\_arn | ARN of the portal worker IRSA role (set as serviceAccount.roleArn in the portal chart) |
| hub\_role\_name | Name of the portal worker IRSA role |
| state\_bucket\_name | Portal OpenTofu state bucket (the chart's objectStore.bucket) |
<!-- END_TF_DOCS -->
