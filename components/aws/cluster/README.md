# cluster

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| private\_subnet\_ids | Private subnet IDs for EKS nodes | `list(string)` | n/a | yes |
| public\_subnet\_ids | Public subnet IDs for load balancers | `list(string)` | n/a | yes |
| region | AWS region. Scopes the OTel collector's log-group grant, and counts in cluster\_name's bound on the account- and region-qualified bucket names other components build from the cluster's name. | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| vpc\_id | VPC ID | `string` | n/a | yes |
| access\_entries | Extra EKS access entries for IAM principals, keyed by name. The principal<br/>that applies this component is already granted cluster-admin via<br/>enable\_cluster\_creator\_admin\_permissions, so this defaults to empty;<br/>populate it per-environment with real principal ARNs (CI roles, SSO admin<br/>roles, etc.). Do NOT put placeholder ARNs here — an invalid principal\_arn<br/>fails the apply. | `any` | `{}` | no |
| cluster\_endpoint\_public\_access | Enable public API endpoint — explicit opt-in; private by default (requires VPC endpoints for eks and eks-auth when false) | `bool` | `false` | no |
| cluster\_endpoint\_public\_access\_cidrs | CIDR blocks allowed to reach the public EKS API endpoint. Required (non-empty) whenever cluster\_endpoint\_public\_access is true — there is no 0.0.0.0/0 fallback. Set to your operator IP(s). | `list(string)` | `[]` | no |
| cluster\_iam\_role\_path | IAM path for every IAM role + managed policy the cluster mints (cluster role, system node-group role, Karpenter controller/node roles, IRSA roles, encryption policy). Set to "/eks-fleet/" for cross-account fleet-vend gating; "/" (default) = root path = unchanged same-account behavior. | `string` | `"/"` | no |
| cluster\_name | EKS cluster base name (prefixed with environment) | `string` | `"platform"` | no |
| cluster\_permissions\_boundary\_arn | Permissions-boundary ARN attached to every IAM role the cluster mints. Fleet vends MUST set it to the vend/hub boundary ARN — the fleet roles' CreateRole gate rejects any role that doesn't carry their ceiling. Empty (default) = no boundary (running outside the fleet gate). | `string` | `""` | no |
| cluster\_version | Kubernetes version | `string` | `"1.36"` | no |
| eks\_addon\_versions | Pinned EKS managed add-on versions, keyed by addon name (vpc-cni, coredns,<br/>kube-proxy, aws-ebs-csi-driver, snapshot-controller, eks-pod-identity-agent,<br/>amazon-cloudwatch-observability). Pinning makes the<br/>addon set reproducible instead of rolling to most\_recent on every apply. The<br/>defaults are the EKS-default versions for the default cluster\_version (1.36);<br/>RE-PIN THEM WHEN cluster\_version CHANGES. Source current values with<br/>`aws eks describe-addon-versions --kubernetes-version <ver> --query 'addons[].{n:addonName,v:addonVersions[?compatibilities[?clusterVersion==`"<ver>"` && defaultVersion]].addonVersion|[0]}'`.<br/>A map set here replaces the default whole: an addon it omits falls back to<br/>most\_recent for that addon only. | `map(string)` | <pre>{<br/>  "amazon-cloudwatch-observability": "v6.4.0-eksbuild.1",<br/>  "aws-ebs-csi-driver": "v1.63.1-eksbuild.1",<br/>  "coredns": "v1.14.3-eksbuild.3",<br/>  "eks-pod-identity-agent": "v1.3.10-eksbuild.3",<br/>  "kube-proxy": "v1.36.0-eksbuild.13",<br/>  "vpc-cni": "v1.22.3-eksbuild.1"<br/>}</pre> | no |
| stamp\_subnet\_tags | Stamp this cluster's `kubernetes.io/cluster/<cluster>=shared` ownership tag onto the<br/>shared subnets (aws\_ec2\_tag). true (default) when the cluster owns or shares an<br/>in-account VPC. Set false when the cluster adopts a VPC it does not own (a<br/>cross-account VPC shared over RAM): a participant cannot tag a foreign-owned<br/>subnet, so the network owner (shared-network) owns subnet tagging in that topology. | `bool` | `true` | no |
| system\_node\_desired\_size | Desired number of system nodes | `number` | `2` | no |
| system\_node\_disk\_size | Size in GB of the Bottlerocket DATA volume (/dev/xvdb) on system nodes — where<br/>container images and ephemeral storage live. NOT the OS volume (/dev/xvda), which<br/>is read-only and stays at the AMI's 2 GiB.<br/><br/>The default must comfortably hold the whole addon catalog's image set. The AMI's<br/>own default is 20 GiB, which does not: a fresh install pulled itself into<br/>DiskPressure and the kubelet evicted 30 pods mid-convergence. | `number` | `100` | no |
| system\_node\_instance\_types | Instance types for system node group (Graviton/arm64 — pair with the ARM\_64 AMI) | `list(string)` | <pre>[<br/>  "m7g.xlarge",<br/>  "m6g.xlarge"<br/>]</pre> | no |
| system\_node\_max\_size | Maximum number of system nodes | `number` | `6` | no |
| system\_node\_min\_size | Minimum number of system nodes | `number` | `2` | no |
| tags | Additional tags | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| cluster\_certificate\_authority\_data | EKS cluster CA certificate |
| cluster\_endpoint | EKS cluster API endpoint |
| cluster\_name | EKS cluster name |
| cluster\_security\_group\_id | EKS cluster security group ID — attached to the CONTROL PLANE's ENIs. Not the source of pod traffic: see node\_security\_group\_id. |
| karpenter\_iam\_role\_arn | Karpenter controller IAM role ARN |
| karpenter\_instance\_profile\_name | Karpenter instance profile name |
| karpenter\_node\_role\_name | Karpenter node IAM role name |
| karpenter\_queue\_name | Karpenter SQS interruption queue name |
| node\_security\_group\_id | EKS node security group ID — attached to the worker nodes' ENIs, and therefore the source of every packet a pod sends out of the cluster. This is what a datastore's ingress rule has to allow. |
| oidc\_issuer | OIDC issuer URL (without https://) |
| oidc\_provider\_arn | OIDC provider ARN |
<!-- END_TF_DOCS -->
