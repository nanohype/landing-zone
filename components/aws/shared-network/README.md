# shared-network

The owner side of the cross-account **adopt** topology. A central network-owner account runs
this component to build one shared VPC per environment and RAM-share its subnets to the
workload accounts that adopt them.

## Where it sits

Three account roles, two RAM hops:

```
management account            network-owner account          workload account
  org-networking      ──RAM──▶  shared-network       ──RAM──▶  network (adopt mode)
  (TGW + IPAM top       IPAM     (this component)      subnets   cluster
   pool + env sub-pools) pool                                    (stamp_subnet_tags=false)
```

- **Hop 1** — `org-networking` (management account) shares the IPAM env sub-pool (and, when
  centralized egress is used, the transit gateway) to the network-owner account.
- **Hop 2** — `shared-network` (this component) shares its subnets to one or more workload
  accounts. Each workload account runs the `network` component in `adopt` mode against those
  subnet IDs, and a `cluster` with `stamp_subnet_tags = false`.

One network-owner account holds per-environment VPCs
(`live/aws/network/us-east-1/{development,staging,production}/shared-network`), each sharing
to its matching `workload-<env>` account. Account-per-environment is a live-tree layout
choice at activation time, not a component change.

## The contract

This is the operational hand-off between owner and consumer. The workload account's `network`
adopt preflight asserts the participant-observable half at `plan`; this component and this
document own the half a participant cannot see.

### Endpoints (owner-run, participant cannot verify)

`shared-network` runs the full private endpoint set an EKS cluster and its addons need over
the data path, via the shared `modules/aws/eks-vpc-endpoints` module — the same set the
create-mode `network` component builds, so an owned VPC and an adopted VPC are identical:

| Endpoint | Type | Purpose |
|----------|------|---------|
| `s3` | Gateway | image layer / artifact pulls, associated with every shared route table |
| `ecr_api`, `ecr_dkr` | Interface | container image pulls |
| `secretsmanager` | Interface | external-secrets, app secrets |
| `ssm` | Interface | SSM parameter reads, session manager |
| `sts` | Interface | regional STS for IRSA web-identity tenants |
| `eks_auth` | Interface | EKS Pod Identity (`eks-auth.<region>.amazonaws.com`) |
| `aps_workspaces` | Interface | Amazon Managed Prometheus remote_write + queries |
| `eks` | Interface | EKS API — **conditional** (`enable_eks_interface_endpoint`) |

A participant account **cannot** `DescribeVpcEndpoints` on these (they live in the owner's
account), so interface-endpoint completeness is not assertable from the consumer side. It
rides this component's `checks.tf` `endpoint_set_complete` assertion plus real DNS resolution
at cluster bootstrap. The `eks` endpoint is excluded from the required set because a
provisioning hub deliberately turns it off (its private DNS would otherwise shadow the OIDC
issuer subdomain).

### Route tables (participant-observable)

Every **private** route table carries:

- a route to the region's AWS-managed **S3 gateway prefix list**
  (`com.amazonaws.<region>.s3`) — the S3 gateway endpoint installs this into each associated
  route table. A DynamoDB or other gateway route does **not** satisfy the contract. This one
  is **owner-asserted only**: the provider's `aws_route_table` and `aws_route` data sources
  omit every VPC endpoint route, so the consumer's preflight cannot see it whether or not it
  exists. This component associates the S3 gateway endpoint with every private route table
  and `checks.tf` requires the endpoint.
- a **default egress route** (`0.0.0.0/0`) with a **live target** — a NAT gateway (local
  egress) or the transit gateway (centralized egress). A blackholed default route (e.g. left
  behind by a deleted NAT) does **not** satisfy the contract. The consumer's adopt preflight
  asserts this one.

**Explicit route-table associations are mandatory.** The consumer preflight's
`data.aws_route_table` lookup keys on `subnet_id` and only matches a subnet with an
**explicit** route-table association — a subnet riding the VPC's implicit *main* route table
returns a generic provider error instead of a clear contract-violation message. This
component, built on `terraform-aws-modules/vpc`, already associates every subnet explicitly
and so complies. This requirement is guidance for anyone hand-rolling a different owner
network against the same contract: associate every shared subnet with an explicit route
table.

### Subnet role tags (cluster-agnostic)

Shared subnets carry only the ELB scheduling tags:

- public subnets: `kubernetes.io/role/elb = 1`
- private subnets: `kubernetes.io/role/internal-elb = 1`

There is deliberately **no** `kubernetes.io/cluster/<cluster>` ownership tag. A shared VPC is
bound to no single cluster, and AWS RAM does not surface owner-written tags to participants
anyway — so cross-account consumers select subnets by **explicit ID** (the `network`
component's `adopt_private_subnet_ids` / `adopt_public_subnet_ids` inputs), never by
discovery tag. The role tags exist for same-account participants and as the owner's own
authoritative convention.

### RAM share scope

- **Private** subnets are always shared. **Public** subnets are shared only when
  `share_public_subnets = true` (needed for internet-facing load balancers in the adopting
  cluster).
- The share is `allow_external_principals = false` — it resolves only for principals inside
  the owner's AWS Organization.
- Principals are the account IDs in `consumer_account_ids`.

## Consuming this VPC (workload account)

Read the shared VPC's facts (this component publishes them to the owner account's SSM under
`/platform/<env>/shared-network/*`, or take them from `terraform output`) and wire the
`network` component in `adopt` mode:

```hcl
# workload account, network leaf
inputs = {
  network_mode             = "adopt"
  adopt_vpc_id             = "vpc-0123..."            # shared-network vpc_id
  adopt_private_subnet_ids = ["subnet-a", "subnet-b", "subnet-c"]
  adopt_public_subnet_ids  = ["subnet-x", "subnet-y", "subnet-z"]
}
```

The paired `cluster` leaf then derives `stamp_subnet_tags = false` from the network leaf's
`network_mode` automatically — a participant cannot tag a subnet it does not own.

## Activation and teardown prerequisites

There is no automated activation or unshare path; both are manual, per-engagement steps.

**Before the share resolves:**

- **Enable resource sharing with AWS Organizations.** `allow_external_principals = false`
  shares only reach principals outside the owner's own account tree once org-wide sharing is
  enabled in RAM (`aws ram enable-sharing-with-aws-organizations`, run once per org). Without
  it, a principal association to another org account silently never resolves.
- The IPAM env sub-pool must already be RAM-shared to this network-owner account by
  `org-networking` (set its `ram_principals` to include this account). This component
  discovers the pool by its `org-ipam-<environment>` tag, or takes an explicit `ipam_pool_id`
  override.

**Before tearing a share down.** AWS enforces nothing at the unshare step. Per AWS's
[Working with shared subnets](https://docs.aws.amazon.com/vpc/latest/userguide/vpc-sharing-share-subnet-working-with.html)
("Unshare a shared subnet"), the owner can unshare a shared subnet **at any time**, including
while consumer resources are still live in it. After the unshare:

- existing participant resources keep running, but the participant **can no longer create new
  resources** in the subnet — Karpenter node launches and Load Balancer Controller ENI
  provisioning start failing on the consumer's side, silently, with **nothing surfaced on the
  owner's side**. AWS managed services with automated workflows (ELB node replacement, auto
  scaling) that need continuous subnet access degrade the same way over time.

So the drain-first ordering below is **operator discipline, not an AWS-enforced backstop** —
verify no consumer workload still references the subnet before you revoke, because nothing
will stop you if one does:

1. Drain the consumer side first — cordon/drain and delete the adopting cluster's nodes and
   any load balancers so no ENIs remain in the shared subnets.
2. Remove the consumer from `consumer_account_ids` (revokes the principal association). This
   is just an `aws_ram_principal_association` destroy: it applies cleanly and immediately
   regardless of what is still live on the consumer side — no error is raised if you skip
   step 1.
3. Only then destroy or re-CIDR the shared VPC. This step is the one AWS *does* guard: while
   any participant resource still occupies a shared subnet, AWS refuses to let the owner
   delete the subnet or the VPC, and only permits it after the participants delete their
   resources. That guard protects the owner's `destroy` — it is not a guard on the unshare in
   step 2.

## Inputs (selected)

| Input | Default | Notes |
|-------|---------|-------|
| `ipam_pool_id` | `""` | empty = discover the env sub-pool by tag; set to pin explicitly |
| `ipam_netmask_length` | `16` | 16–20; subnets carve 8 bits smaller (min /28) |
| `availability_zone_ids` | `[]` | opt-in zone-ID allowlist; set, the first `max_azs` IDs are the shared subnets' zones; empty, the first `max_azs` by name |
| `nat_gateways` | `1` | 1/2/3 by environment; ignored under `centralized_egress` |
| `transit_gateway_id` | `""` | required when `centralized_egress = true` |
| `centralized_egress` | `false` | route default egress via TGW instead of local NAT |
| `enable_vpc_endpoints` | `true` | build the private endpoint set |
| `consumer_account_ids` | `[]` | workload accounts to RAM-share to |
| `share_public_subnets` | `false` | also share public subnets |

## Testing

`tofu test` (`tests/shared-network.tftest.hcl`) covers, against a mocked provider: the
local-NAT owner VPC (endpoints + role tags + RAM share), the centralized-egress owner VPC (0
NAT gateways + TGW default route), both contract-check violations (dropped endpoints, empty
consumers), the IPAM carving-base pin holding across a day-2 preview shift, and the netmask
range guard.

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| availability\_zone\_ids | Optional allowlist of availability zone IDs (use1-az1, not us-east-1a), in preference<br/>order. Empty (the default) keeps the first max\_azs zones the region returns, by name. Set,<br/>the subnets are built in its first max\_azs IDs, in order, and subnet i sits in the i-th.<br/>An ID names the same physical zone in every account while a zone name is remapped per<br/>account, so pinning the same IDs on the network-owner and workload VPCs lands them in the<br/>same zones, and a zone AWS adds to the region later never joins the set on its own. For<br/>an EKS VPC in us-east-1, leave use1-az3 out: EKS does not accept it for control-plane<br/>subnets. Setting this on an already-applied VPC can move its subnets — review the plan. | `list(string)` | `[]` | no |
| centralized\_egress | Route private egress through the transit gateway to a central egress VPC instead of a<br/>local NAT gateway. false (default) = local NAT. true = zero NAT gateways; the private<br/>default route (0.0.0.0/0) points at the TGW, where an egress-network hub carries the<br/>traffic to the internet. Requires transit\_gateway\_id. | `bool` | `false` | no |
| consumer\_account\_ids | Workload account IDs the shared subnets are RAM-shared to. Each adopting account runs<br/>the network component in adopt mode against these subnets and a cluster with<br/>stamp\_subnet\_tags = false. Empty by default; a real share is a per-engagement<br/>activation. The owner-side contract check fails plan-time validation when this is empty. | `list(string)` | `[]` | no |
| enable\_eks\_interface\_endpoint | Create the EKS API interface endpoint (private DNS for `eks.<region>.amazonaws.com`).<br/>Keep enabled for a normal cluster VPC. Set FALSE only when the shared VPC also hosts a<br/>provisioning hub that must resolve the IRSA OIDC issuer `oidc.eks.<region>.amazonaws.com`<br/>from inside the VPC (the EKS-API endpoint's private DNS would otherwise shadow it). | `bool` | `true` | no |
| enable\_flow\_logs | Enable VPC flow logs to CloudWatch for the shared VPC (the owner logs the shared VPC on behalf of every adopting account). | `bool` | `false` | no |
| enable\_vpc\_endpoints | Build the private endpoint set an adopting EKS cluster needs (S3 gateway + the interface endpoints). Owner-run: the adopting workload account cannot build endpoints in a VPC it does not own. | `bool` | `true` | no |
| ipam\_netmask\_length | Netmask length of the VPC CIDR to allocate from the IPAM pool (e.g. 16 for a /16). | `number` | `16` | no |
| ipam\_pool\_id | IPAM pool the shared VPC CIDR is drawn from. Empty (default) = discover the org env<br/>sub-pool automatically by its tag (`org-ipam-<environment>`, the tag org-networking<br/>stamps on each env sub-pool) via data.aws\_vpc\_ipam\_pools. Set it explicitly to pin a<br/>specific pool — the escape hatch for when the RAM-shared pool is not tag-discoverable<br/>from this account. Cross-account, the discovered/pinned pool is the org IPAM env<br/>sub-pool shared in over RAM from the management account. | `string` | `""` | no |
| max\_azs | Maximum number of availability zones to spread subnets across | `number` | `3` | no |
| nat\_gateways | Number of NAT gateways for local egress. Must be either 1 (a single shared NAT gateway —<br/>lowest cost, no per-AZ redundancy) or max\_azs (one NAT gateway per zone — full HA). An<br/>in-between count is not supported: the VPC module ties NAT-gateway count to subnet count,<br/>so it builds one shared NAT or one per AZ, never an arbitrary number. Ignored under<br/>centralized\_egress (0 NAT gateways). The value equals the number of NAT gateways actually<br/>deployed. | `number` | `1` | no |
| share\_public\_subnets | RAM-share the public subnets too (for internet-facing load balancers in adopting clusters). Private subnets are always shared; public is opt-in. | `bool` | `false` | no |
| tags | Additional tags | `map(string)` | `{}` | no |
| transit\_gateway\_id | Transit gateway the shared VPC attaches to. Empty (default) = no attachment, local NAT<br/>egress only. When set, a TGW VPC attachment is placed on the private subnets and a<br/>10.0.0.0/8 route to the TGW is added to every private route table so the shared VPC<br/>reaches the rest of the org's address space. Required when centralized\_egress = true. | `string` | `""` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| consumer\_account\_ids | The workload account IDs the shared subnets are RAM-shared to. |
| ipam\_pool\_id | The IPAM pool the shared VPC CIDR was drawn from (the explicit override, or the tag-discovered org env sub-pool). |
| nat\_gateway\_ids | NAT Gateway IDs (empty under centralized\_egress). |
| private\_route\_table\_ids | Private route table IDs — not 1:1 with subnets (they collapse to a shared table when nat\_gateways = 1). Consumers must de-duplicate before assuming a per-subnet relationship. |
| private\_subnet\_az\_ids | AWS AZ IDs (e.g. use1-az1) of the private subnets, in the same order as private\_subnet\_ids. Cross-account-stable — this is the field a consumer keys on, not private\_subnet\_azs (names). |
| private\_subnet\_azs | Availability zone NAMES of the private subnets, in the same order as private\_subnet\_ids. Same-account readability only — names map to different physical zones per account, so cross-account consumers must use private\_subnet\_az\_ids. |
| private\_subnet\_ids | Private subnet IDs — the always-shared tier. A consuming account feeds these into the network component's adopt\_private\_subnet\_ids. |
| public\_subnet\_az\_ids | AWS AZ IDs (e.g. use1-az1) of the public subnets, in the same order as public\_subnet\_ids. Cross-account-stable, unlike the AZ names. |
| public\_subnet\_ids | Public subnet IDs — shared only when share\_public\_subnets is set. A consuming account feeds these into adopt\_public\_subnet\_ids for internet-facing load balancers. |
| ram\_share\_arn | ARN of the RAM resource share carrying the shared subnets (null when consumer\_account\_ids is empty). |
| subnet\_role\_tags | The ELB role tags stamped on the shared subnets. Deliberately carries no `kubernetes.io/cluster/<cluster>` ownership tag — a shared VPC is bound to no single cluster, and cross-account consumers select subnets by explicit ID. |
| vpc\_cidr\_block | The IPAM-allocated CIDR block of the shared VPC |
| vpc\_endpoints\_sg\_id | Security group ID for the shared-VPC interface endpoints (null when enable\_vpc\_endpoints is false). |
| vpc\_id | The ID of the shared VPC. A consuming workload account feeds this into the network component's adopt\_vpc\_id. |
<!-- END_TF_DOCS -->
