# bedrock-guardrail

The account's one Bedrock guardrail for the agent platform: content filters on prompts and responses, a prompt-attack filter on prompts, and a personal-information filter that handles each PII type `pii_entity_actions` names on prompts and on responses separately. A model call names it with `guardrailIdentifier` and `guardrailVersion` (InvokeModel's headers, or Converse's `guardrailConfig`), read from SSM at `/eks-agent-platform/<environment>/bedrock-guardrail/guardrail_arn` and `guardrail_version`.

agent-iam takes the guardrail's ARN, id and version, and publishes the id and version for the agent-platform operator under its cluster's prefix, at `/eks-agent-platform/<cluster_name>/agent-iam/guardrail_id` and `guardrail_version`. With `enforce_bedrock_guardrail` on in an agent-iam leaf, the tenant baseline grants Bedrock invocation only to a call naming one of the guardrail's numbered versions, and the tenant permissions boundary denies invocation without one. It is off in every leaf: turn it on in an environment once every Bedrock caller there sends the guardrail, and after a call through an inference profile has passed with it on in that account.

A change to what the guardrail filters, or to what it answers with, publishes a new numbered version and updates `guardrail_version`. The version before it stays, so a caller still naming it keeps working until it reads the new one. agent-iam's policies admit every numbered version, so they need no apply when one is published. The version agent-iam publishes for the operator moves at agent-iam's next apply, and until then the operator keeps naming the previous one.

The personal-information filter treats a prompt and a response apart. By default an email address or a phone number reaches the model, so an agent can act on one (send an email through SES, schedule a call), and is masked in a response; a card number is masked both ways; and an AWS access key, an AWS secret key or a US social security number is blocked both ways. NONE in one direction lets the type through there and records the detection in the guardrail's trace.

After the guardrail's first apply in development, plan it again: the second plan must be empty. The provider compares the PII entities in order, and this component sends them sorted by type, which Bedrock keeps; a second plan that is not empty would update the guardrail and publish a new version at every apply, so stop and report it.

## Inputs and outputs

<!-- BEGIN_TF_DOCS -->
### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| environment | Environment name (development, staging, production). A segment of the guardrail's name and of its SSM discovery prefix, so two environments sharing one account do not collide. | `string` | n/a | yes |
| region | AWS region. A guardrail is regional, and a model call can name only a guardrail in the region it calls. | `string` | n/a | yes |
| blocked\_input\_messaging | The text a caller receives in place of a model response when the guardrail blocks the prompt. | `string` | `"This request was blocked by the platform's content policy."` | no |
| blocked\_outputs\_messaging | The text a caller receives in place of a model response when the guardrail blocks the response. | `string` | `"The response was blocked by the platform's content policy."` | no |
| content\_filter\_strength | Strength of the guardrail's content filters (HATE, INSULTS, MISCONDUCT, SEXUAL, VIOLENCE), applied to prompts and to responses alike. HIGH blocks the most content; LOW the least. | `string` | `"HIGH"` | no |
| pii\_entity\_actions | What the guardrail does with each type of personal information it finds, keyed by Bedrock's PII entity type, in a prompt (input) and in a response (output): ANONYMIZE replaces it with the type's tag, BLOCK refuses the call with the blocked messaging, and NONE lets it through and records it in the trace. The default lets email addresses and phone numbers reach the model, so an agent can act on one, and masks them in responses; masks card numbers both ways; and blocks AWS access keys, AWS secret keys and US social security numbers both ways. | <pre>map(object({<br/>    input  = string<br/>    output = string<br/>  }))</pre> | <pre>{<br/>  "AWS_ACCESS_KEY": {<br/>    "input": "BLOCK",<br/>    "output": "BLOCK"<br/>  },<br/>  "AWS_SECRET_KEY": {<br/>    "input": "BLOCK",<br/>    "output": "BLOCK"<br/>  },<br/>  "CREDIT_DEBIT_CARD_NUMBER": {<br/>    "input": "ANONYMIZE",<br/>    "output": "ANONYMIZE"<br/>  },<br/>  "EMAIL": {<br/>    "input": "NONE",<br/>    "output": "ANONYMIZE"<br/>  },<br/>  "PHONE": {<br/>    "input": "NONE",<br/>    "output": "ANONYMIZE"<br/>  },<br/>  "US_SOCIAL_SECURITY_NUMBER": {<br/>    "input": "BLOCK",<br/>    "output": "BLOCK"<br/>  }<br/>}</pre> | no |
| prompt\_attack\_strength | Strength of the guardrail's prompt-attack filter (jailbreaks and prompt injection). Bedrock applies it to prompts only, so it has no response strength. | `string` | `"HIGH"` | no |
| tags | Common resource tags | `map(string)` | `{}` | no |
| team | Owning team tag | `string` | `"platform"` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| guardrail\_arn | ARN of the agent-platform guardrail, without a version. agent-iam's bedrock\_guardrail\_arn reads it, and with enforce\_bedrock\_guardrail on holds every tenant model call to one of its numbered versions. |
| guardrail\_id | ID of the agent-platform guardrail. A model call may name it as guardrailIdentifier in place of the ARN. |
| guardrail\_version | The guardrail's latest numbered version, which a model call names as guardrailVersion. |
| ssm\_prefix | SSM prefix under which the guardrail's ARN (guardrail\_arn) and latest version (guardrail\_version) are published for Bedrock callers to read. |
<!-- END_TF_DOCS -->
