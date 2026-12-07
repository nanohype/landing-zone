terraform {
  source = "${dirname(find_in_parent_folders("cloud.hcl"))}/../..//components/aws/bedrock-guardrail"
}

# bedrock-guardrail is environment+account+region-scoped and cluster-independent:
# one guardrail serves every cluster in the environment, so it depends on nothing.
# agent-iam takes its ARN through a dependency, which orders this ahead of it.
# Region + environment come from the root config; only the owning team is set here.
inputs = {
  team = "platform"
}
