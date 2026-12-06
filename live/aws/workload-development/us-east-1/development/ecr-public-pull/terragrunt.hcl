include "root" {
  path = find_in_parent_folders("root.hcl")
}

include "envcommon" {
  path           = "${dirname(find_in_parent_folders("cloud.hcl"))}/../_envcommon/aws/github-oidc.hcl"
  merge_strategy = "deep"
}

# The pull role carries the boundary the github-oidc leaf beside it creates, as
# that leaf's deploy and plan roles do. This leaf cannot create its own: the
# boundary's name is account-global, so it takes that one by ARN. The mock ARN
# carries this leaf's own placeholder account: the boundary is in this account
# (scripts/check-foreign-placeholders.py).
dependency "github_oidc" {
  config_path = "../github-oidc"
  mock_outputs = {
    permissions_boundary_arn = "arn:aws:iam::111111111111:policy/github-actions-boundary"
  }
  mock_outputs_allowed_terraform_commands = get_env("MOCK_OUTPUTS_IN_PLAN", "true") == "true" ? ["init", "validate", "plan", "destroy"] : ["init", "validate", "destroy"]
  mock_outputs_merge_strategy_with_state  = "shallow"
}

# The ECR Public pull role, on its own state. It is the github-oidc component
# with the deploy and plan roles switched off, so this leaf's plan creates the
# pull role and its inline policy and nothing else, and an apply here can never
# create, change or destroy the roles the github-oidc leaf beside it manages.
# The two leaves also trust different repos: github-oidc trusts the repos that
# deploy this substrate, and this one trusts the repos whose CI pulls images and
# charts from public.ecr.aws.
#
# Apply once per account, with admin/SSO creds, like github-oidc: IAM is
# account-global. The ecr_public_pull_role_arn output goes in the
# ECR_PUBLIC_PULL_ROLE_ARN SECRET of each trusted repo, never a variable: the
# trusted repos are public, and a variable is printed unmasked, with this
# account's id inside it, in the env block and the action inputs of every step
# that reads it. A repository secret (not an environment one) keeps the token
# subjects below; the first step that receives it masks its account id and
# ARN before anything prints, as this repo's scripts/mask-aws-ids.sh does, and
# configure-aws-credentials runs with mask-aws-account-id: true. A workflow
# reads it to decide whether to log in, and pulls anonymously while it is unset
# (as on a fork's pull request, which receives no secrets).
#
# The subjects are the component default, repo:nanohype/eks-gitops:pull_request
# and repo:nanohype/eks-gitops:ref:refs/heads/main: the contexts eks-gitops'
# ci.yml runs in, on pull_request and on push to main. A workflow that adds
# another trigger whose token presents a different sub, such as a merge queue,
# adds that claim here.
inputs = {
  create_oidc_provider        = false
  create_deploy_role          = false
  create_plan_role            = false
  create_ecr_public_pull_role = true
  ecr_public_pull_repos       = ["eks-gitops"]
  permissions_boundary_arn    = dependency.github_oidc.outputs.permissions_boundary_arn
}
