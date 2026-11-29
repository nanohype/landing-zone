# network

The per-environment network foundation every workload cluster lands on. One component, two
modes: it either **owns** a VPC (`create`) or **participates** in one it does not own
(`adopt`). Both modes expose the identical output interface, so a consuming `cluster` wires
against one contract regardless of who owns the VPC.

## Where it sits

```
org-networking (mgmt acct)      network / shared-network        cluster / workloads
  TGW + IPAM top pool    ──RAM──▶  network (create)      ──────▶  cluster
  + env sub-pools                  or shared-network              (stamp_subnet_tags
                                   (adopt's owner side)            derived from mode)
                                        │
                        centralized_egress │ 0.0.0.0/0 -> TGW
                                        ▼
                                   egress-network (central egress hub)
```

- **create** — this component builds the VPC: subnets, endpoints, egress, and the ELB role
  tags. The single-account default.
- **adopt** — this component builds nothing. It resolves an existing VPC (same-account, or
  shared cross-account via AWS RAM by `shared-network`) and re-exports its facts through the
  same outputs. The owner (`shared-network`) runs the VPC, endpoints, and subnet tagging.

The mode is set per leaf via `network_mode`; every `live/.../network/terragrunt.hcl` picks
one. The paired `cluster` leaf derives `stamp_subnet_tags` from the network leaf's
`network_mode` output — a participant cannot tag a subnet it does not own.

## create mode

The default. Builds a VPC (via `terraform-aws-modules/vpc`) with:

- **CIDR** from either a literal `vpc_cidr` (default `10.0.0.0/16`) or an IPAM pool
  (`ipam_pool_id` + `ipam_netmask_length`). The two are mutually exclusive — variable
  validation rejects setting both. Cross-account, the pool is the org IPAM env sub-pool
  shared in over RAM by `org-networking`.
- **Subnets** — public + private tiers, one per AZ across `max_azs` (default 3), carved 8
  bits smaller than the VPC block (`cidrsubnet(base, 8, …)`).
- **Egress** — local NAT (`nat_gateways` = 1 shared, or `max_azs` for per-AZ HA; an
  in-between count is rejected because the upstream module ties NAT count to subnet count),
  or **centralized egress** through the transit gateway (`centralized_egress = true`, zero
  NAT, the private default route points at the TGW — see `egress-network` for the far side).
- **VPC endpoints** — via the shared `modules/aws/eks-vpc-endpoints` module (the same set
  `shared-network` runs, so an owned VPC and an adopted VPC are identical), split into two
  independently-toggled halves:
  - `enable_s3_gateway_endpoint` (default on) — the **S3 gateway** endpoint. Free (no hourly
    or data charge) and keeps S3 + ECR-image-layer traffic in-VPC, so it stays on even for a
    minimal-footprint VPC.
  - `enable_interface_endpoints` (default on) — the **interface** set (ecr.api, ecr.dkr,
    secretsmanager, ssm, sts, eks-auth, aps-workspaces, and eks). Paid per endpoint per AZ, so
    the minimal-footprint baseline leaves them **off** and the cluster reaches those services
    over NAT. `enable_eks_interface_endpoint` further gates the EKS API endpoint within the
    set: turn it **off** for an eks-fleet provisioning hub, whose EKS endpoint private DNS
    would otherwise shadow the IRSA OIDC issuer subdomain (`oidc.eks.<region>.amazonaws.com`)
    and break `data.tls_certificate` when the in-VPC runner provisions a spoke's OIDC provider.

  The shared envcommon (`_envcommon/aws/network.hcl`) sets `enable_interface_endpoints = false`
  as the minimal-footprint baseline, keeping the free S3 gateway on. A leaf turns the interface
  set on when private connectivity (or avoiding NAT data cost) is worth it — staging and
  production do.
- **Flow logs** — `enable_flow_logs` (default `false`; the leaves set it explicitly —
  staging/production on, development off).
- **ELB role tags** — `kubernetes.io/role/elb` (public) and `.../internal-elb` (private).
  The per-cluster `kubernetes.io/cluster/<cluster>` ownership + Karpenter-discovery tags are
  **not** here — the VPC is shared per environment and cluster-agnostic, so each co-located
  cluster stamps its own via the `cluster` component.

### The IPAM carving pin

When drawing from an IPAM pool, the "next CIDR" preview re-evaluates on every plan, so
carving subnets straight off it would shift every subnet to a destructive replacement on the
next plan (and the new blocks would not even fit the VPC's already-allocated CIDR). A
`terraform_data` resource pins the previewed base in state with `ignore_changes = [input]`,
so the carving base stays fixed at its first-applied value regardless of later previews. A
single-writer IaC flow is the assumed model, matching the org's per-account, per-environment
VPC ownership.

### Transit gateway

Setting `transit_gateway_id` places a TGW attachment on the private subnets and adds a
`10.0.0.0/8 -> TGW` route to every private route table so the VPC reaches the rest of the
org's address space. It requires an IPAM-allocated CIDR — a raw literal `/16` can overlap
another attached VPC and break TGW routing, so the combination is rejected at variable
validation. `centralized_egress` layers a `0.0.0.0/0 -> TGW` route on top and drops local
NAT.

## adopt mode

`adopt` participates in a VPC this account does not own. It builds nothing — `adopt_vpc_id`,
`adopt_private_subnet_ids`, and `adopt_public_subnet_ids` (public may be empty for a
private-only cluster) are resolved through read-only data sources and re-exported through the
same outputs `create` produces.

Those data sources carry the **consumer-side adopt preflight**: assertions that run at plan
and fail there, not silently at cluster-Ready. This is the participant-observable half of the
contract `shared-network` (or any owner network) must satisfy:

| Preflight assertion | Guards against |
|---------------------|----------------|
| every adopted subnet resides in `adopt_vpc_id` | a stray subnet ID from the wrong VPC |
| every private route table has a `0.0.0.0/0` route with a **live target** (NAT or TGW) | a blackholed default route left by a deleted NAT — the destination shows but reaches nothing |
| the private subnets span at least `max_azs` zones | a node group that cannot spread across the AZs the environment expects |

What the preflight **cannot** assert: a participant cannot `DescribeVpcEndpoints` on the
owner's foreign interface endpoints, so interface-endpoint completeness rides the owner's
contract (`shared-network`'s own `check` blocks + README) plus real DNS resolution at cluster
bootstrap. The S3 gateway route is likewise out of reach: the provider's `aws_route_table`
and `aws_route` data sources omit every VPC endpoint route, so a condition on it would fail
for every route table, correctly wired or not. The owner asserts it. See `components/aws/shared-network/README.md` for the owner side of this contract.

## Consuming this component

`cluster` (and the workload components) read `network`'s outputs through a terragrunt
`dependency` block (`live/_envcommon/aws/cluster.hcl`), not SSM — `network` publishes no SSM
parameters (the owner-side `shared-network` publishes its own facts to `/platform/<env>/shared-network/*`
for that account's automation). The two outputs a cross-account consumer must handle
carefully:

- **`network_mode`** — the `cluster` leaf derives `stamp_subnet_tags` from it (create ⇒ tag,
  adopt ⇒ defer to the owner).
- **`private_subnet_az_ids` / `public_subnet_az_ids`** — AZ **IDs** (`use1-az1`), not names.
  AZ names map to different physical zones per account, so a cross-account consumer must key
  on the IDs.

## Inputs (selected)

| Input | Default | Notes |
|-------|---------|-------|
| `network_mode` | `create` | `create` (own a VPC) or `adopt` (participate in one) |
| `vpc_cidr` | `10.0.0.0/16` | create, literal allocation; mutually exclusive with `ipam_pool_id` |
| `ipam_pool_id` | `""` | create, draw the CIDR from an IPAM pool instead |
| `ipam_netmask_length` | `0` | required (16–20) with a pool; subnets carve 8 bits smaller (min /28) |
| `transit_gateway_id` | `""` | create, attach to the org TGW (requires an IPAM CIDR) |
| `centralized_egress` | `false` | create, route egress via TGW to the egress hub (requires a TGW) |
| `max_azs` | `3` | zones spanned |
| `availability_zone_ids` | `[]` | create; opt-in zone-ID allowlist (first `max_azs` used, in order). Empty = first `max_azs` zones by name |
| `nat_gateways` | `1` | `1` (shared) or `max_azs` (per-AZ HA); 0 under centralized egress |
| `enable_flow_logs` | `false` | create; the owner logs an adopted VPC |
| `enable_s3_gateway_endpoint` | `true` | create; free S3 gateway endpoint, worth keeping on |
| `enable_interface_endpoints` | `true` | create; paid interface set (envcommon baseline sets `false`) |
| `enable_eks_interface_endpoint` | `true` | create; set `false` for an eks-fleet provisioning hub |
| `adopt_vpc_id` | `""` | adopt, required — the VPC to participate in |
| `adopt_private_subnet_ids` | `[]` | adopt, required non-empty |
| `adopt_public_subnet_ids` | `[]` | adopt, optional (empty = private-only) |

Create-mode levers reject `adopt` mode and vice-versa — a field from the wrong side is a
contradiction, rejected at variable validation, not silently ignored. That holds for
`vpc_cidr`, `ipam_pool_id`, `ipam_netmask_length` (transitively, via `ipam_pool_id`),
`nat_gateways`, `enable_flow_logs`, `transit_gateway_id` and `centralized_egress`, and for
every `adopt_*` input under `create`.

Three inputs are the stated exception, because a guard that cannot exist is worse promised
than admitted: `enable_s3_gateway_endpoint`, `enable_interface_endpoints` and
`enable_eks_interface_endpoint` default to `true` — the create-mode "on" value — so there is
no unset state to distinguish "left alone" from "deliberately set", and rejecting a truthy
value would reject every adopt leaf's defaults. Under `adopt` they are **inert**: the endpoint
resources are gated on create mode and the network owner runs endpoints for a shared VPC.

`max_azs` is not an exception and not a create-mode lever — `adopt` uses it to assert the
adopted private subnets span at least that many zones, so it applies in both modes.

## Outputs (selected)

| Output | Notes |
|--------|-------|
| `network_mode` | the mode this leaf ran in; the cluster derives subnet-tag ownership from it |
| `vpc_id`, `vpc_cidr_block` | resolved identically in both modes |
| `private_subnet_ids`, `public_subnet_ids` | the subnets a cluster schedules across |
| `private_subnet_az_ids`, `public_subnet_az_ids` | cross-account-stable AZ IDs (pair with the name outputs) |
| `private_route_table_ids` | **not** 1:1 with subnets — de-duplicate before assuming a per-subnet relationship |
| `nat_gateway_ids` | empty under centralized egress or in adopt mode |
| `vpc_endpoints_sg_id` | `null` in adopt mode (the owner runs endpoints) |

## Testing

`tofu test` (`tests/network.tftest.hcl`) covers, against a mocked provider: create default,
create + IPAM (with the carving-base pin holding across a day-2 preview shift), create + TGW +
centralized egress (zero NAT, default route to the TGW), the adopt happy path against a route
table shaped the way `aws_route_table` returns one, adopt with transit-gateway egress, and each
preflight failure (subnet in the wrong VPC, a blackholed default route), plus the mode-conflict rejections, the IPAM netmask range
guard, and the in-between `nat_gateways` rejection.

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production) | `string` | n/a | yes |
| region | AWS region the component deploys into; scopes the availability-zone lookup. | `string` | n/a | yes |
| team | Owning team for this component | `string` | n/a | yes |
| adopt\_private\_subnet\_ids | Private subnet IDs in the adopted VPC (adopt mode). Required, non-empty, when network\_mode = adopt. | `list(string)` | `[]` | no |
| adopt\_public\_subnet\_ids | Public subnet IDs in the adopted VPC (adopt mode). Empty is valid for a private-only cluster. | `list(string)` | `[]` | no |
| adopt\_vpc\_id | VPC ID to adopt (adopt mode). Required when network\_mode = adopt. | `string` | `""` | no |
| availability\_zone\_ids | Optional allowlist of availability zone IDs (use1-az1, not us-east-1a), in preference<br/>order. Empty (the default) keeps the first max\_azs zones the region returns, by name. Set,<br/>the subnets are built in its first max\_azs IDs, in order, and subnet i sits in the i-th.<br/>An ID names the same physical zone in every account while a zone name is remapped per<br/>account, so pinning the same IDs on the network-owner and workload VPCs lands them in the<br/>same zones, and a zone AWS adds to the region later never joins the set on its own. For<br/>an EKS VPC in us-east-1, leave use1-az3 out: EKS does not accept it for control-plane<br/>subnets. Setting this on an already-applied VPC can move its subnets — review the plan. | `list(string)` | `[]` | no |
| centralized\_egress | Route private egress through the transit gateway to a central egress VPC instead of<br/>a local NAT gateway (create mode). false (default) = local NAT. true = zero NAT<br/>gateways; the private default route (0.0.0.0/0) points at the TGW. Requires<br/>transit\_gateway\_id. | `bool` | `false` | no |
| enable\_eks\_interface\_endpoint | Create the EKS API interface endpoint (private DNS for `eks.<region>.amazonaws.com`).<br/>Keep enabled for normal clusters. Set FALSE for a provisioning hub (an eks-fleet<br/>management cluster that vends other clusters from inside this VPC): the endpoint's<br/>private DNS creates a private hosted zone for `eks.<region>.amazonaws.com` that owns<br/>the whole subtree, so it shadows the IRSA OIDC issuer `oidc.eks.<region>.amazonaws.com`<br/>(NXDOMAIN) — which breaks data.tls\_certificate when the in-VPC runner provisions a<br/>cluster's OIDC provider. With it off, the EKS API resolves publicly via NAT. | `bool` | `true` | no |
| enable\_flow\_logs | Enable VPC flow logs to CloudWatch (create mode; the owner logs an adopted VPC) | `bool` | `false` | no |
| enable\_interface\_endpoints | Create the interface endpoint set — ecr.api, ecr.dkr, secretsmanager, ssm, sts, eks-auth, aps-workspaces, and eks (create mode). Paid per endpoint per AZ plus data processing, so a minimal-footprint VPC leaves them off and reaches those services over NAT; turn on for private connectivity. Default on. Inert in adopt mode (the owner runs endpoints). | `bool` | `true` | no |
| enable\_s3\_gateway\_endpoint | Create the S3 gateway endpoint (create mode). Free — no hourly or data-processing charge — and keeps S3/ECR-layer traffic in-VPC, so it is worth keeping on even for a minimal-footprint VPC. Default on. Inert in adopt mode (the owner runs endpoints). | `bool` | `true` | no |
| ipam\_netmask\_length | Netmask length of the VPC CIDR to allocate from ipam\_pool\_id (e.g. 16 for a /16). 0 (default) = unused (literal allocation). | `number` | `0` | no |
| ipam\_pool\_id | IPAM pool the VPC CIDR is drawn from (create mode). Empty (default) = literal<br/>allocation from vpc\_cidr. When set, the VPC CIDR is allocated from this pool at<br/>ipam\_netmask\_length and subnet blocks are carved from the pool's previewed CIDR.<br/>Cross-account, this is the org IPAM env sub-pool shared in over RAM. | `string` | `""` | no |
| max\_azs | Maximum number of availability zones to use | `number` | `3` | no |
| nat\_gateways | Number of NAT gateways for local egress. Must be either 1 (a single shared NAT gateway —<br/>lowest cost, no per-AZ redundancy) or max\_azs (one NAT gateway per zone — full HA). An<br/>in-between count is not supported: the VPC module ties NAT-gateway count to subnet count,<br/>so it builds one shared NAT or one per AZ, never an arbitrary number. Ignored under<br/>centralized\_egress (0 NAT gateways). The value equals the number of NAT gateways actually<br/>deployed. | `number` | `1` | no |
| network\_mode | create — this component owns a VPC: it builds the VPC, subnets, endpoints, egress,<br/>and the ELB role tags (the default).<br/><br/>adopt — this component participates in a VPC it does not own (a shared VPC in the<br/>same account, or one shared cross-account via AWS RAM). It builds nothing: it<br/>resolves vpc\_id / subnets / CIDR / AZs from the adopt\_* inputs and re-exports them<br/>through the same outputs, so a consuming cluster wires against one interface either<br/>way. The owner (a shared-network account) runs the VPC, the endpoints, and the<br/>subnet tagging. | `string` | `"create"` | no |
| tags | Additional tags | `map(string)` | `{}` | no |
| transit\_gateway\_id | Transit gateway the VPC attaches to (create mode). Empty (default) = no attachment,<br/>local NAT egress only. When set, a TGW VPC attachment is placed on the private<br/>subnets and a 10.0.0.0/8 route to the TGW is added to every private route table so<br/>the VPC reaches the rest of the org's address space. Requires an IPAM-allocated CIDR<br/>(a TGW route domain needs non-overlapping, IPAM-governed prefixes). | `string` | `""` | no |
| vpc\_cidr | CIDR block for the VPC (create mode, literal allocation). Mutually exclusive with ipam\_pool\_id. | `string` | `"10.0.0.0/16"` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| nat\_gateway\_ids | List of NAT Gateway IDs (empty under centralized\_egress or in adopt mode) |
| network | The VPC placement facts as one coherent object, for consumers that place resources<br/>into this VPC (workload components such as druid and pipeline). Bundling ids,<br/>ownership, and AZ coverage together makes the relationship checkable at the source:<br/>the subnets are either built by this module (create) or asserted to reside in vpc\_id<br/>(adopt — see adopt.tf's per-subnet postconditions), so a consumer that takes this<br/>object whole cannot receive a vpc\_id / subnet triple that disagrees. ownership\_mode is<br/>create when this account owns the VPC, adopt when it participates in a VPC owned by<br/>another account (the participant mints its own security groups; the owner runs the VPC,<br/>endpoints, and egress). AZ names (private\_subnet\_azs) are account-local — cross-account<br/>consumers must key on private\_subnet\_az\_ids, which are stable across accounts. Adding a<br/>future network fact (an IPv6 CIDR, a per-AZ subnet map) is an additive field here, not a<br/>new scalar every consumer must re-wire. |
| network\_mode | The mode this component ran in (create \| adopt). Consumers derive subnet-tagging ownership from it: create stamps its own subnet tags; adopt defers tagging to the VPC owner. |
| private\_route\_table\_ids | List of private route table IDs — not 1:1 with subnets. Create mode collapses to a single shared table when nat\_gateways = 1; adopt mode resolves one table per adopted subnet, which repeats when subnets share a table. Consumers must de-duplicate before assuming a per-subnet relationship. |
| private\_subnet\_az\_ids | AWS AZ IDs (e.g. use1-az1) of the private subnets, in the same order as private\_subnet\_ids. AZ IDs are cross-account-stable — AZ names map to different physical zones per account — so cross-account consumers must key on these, not private\_subnet\_azs. |
| private\_subnet\_azs | Availability zones of the private subnets, in the same order as private\_subnet\_ids |
| private\_subnet\_ids | List of private subnet IDs |
| public\_route\_table\_ids | List of public route table IDs (empty in adopt mode) |
| public\_subnet\_az\_ids | AWS AZ IDs (e.g. use1-az1) of the public subnets, in the same order as public\_subnet\_ids. Cross-account-stable, unlike public\_subnet\_azs (names). |
| public\_subnet\_azs | Availability zones of the public subnets, in the same order as public\_subnet\_ids |
| public\_subnet\_ids | List of public subnet IDs |
| vpc\_cidr\_block | The CIDR block of the VPC |
| vpc\_endpoints\_sg\_id | Security group ID for the interface VPC endpoints (null in adopt mode, or when enable\_interface\_endpoints is false — a gateway-only VPC runs no interface endpoints and needs no SG) |
| vpc\_id | The ID of the VPC |
<!-- END_TF_DOCS -->
