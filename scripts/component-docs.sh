#!/usr/bin/env bash
#
# Every component's README.md carries its inputs and outputs between the
# BEGIN_TF_DOCS and END_TF_DOCS markers, rendered by terraform-docs from its
# variables.tf and outputs.tf with the repository's .terraform-docs.yml.
#
#   scripts/component-docs.sh           regenerate every block (task docs)
#   scripts/component-docs.sh --check   fail on any block that differs from what
#                                       terraform-docs renders (task docs:check, CI)
#
# Generated rather than written, so the reference a reader opens cannot drift
# from what the component accepts: a description changed in variables.tf and
# not in the README is the failure this refuses.
#
# Regenerating gives a component with no README one holding its title, the
# heading and the markers, and adds the heading and markers to a README that
# lacks them. Checking does neither: a missing README or block fails it.
#
# A component is a directory directly under components/aws/ with a versions.tf.
# A tenant submodule under components/aws/<name>/modules/ is not one.
#
# terraform-docs renders some blocks differently between releases, so this
# refuses any version other than the one ci.yml installs, which is the pin
# Renovate watches.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

mode=generate
case "${1:-}" in
  "") ;;
  --check) mode=check ;;
  *)
    echo "usage: $0 [--check]" >&2
    exit 2
    ;;
esac

pinned=$(sed -n 's|.*go install github\.com/terraform-docs/terraform-docs@\(v[0-9][0-9.]*\).*|\1|p' .github/workflows/ci.yml | head -n 1)
if [ -z "$pinned" ]; then
  echo "FAIL: .github/workflows/ci.yml installs no terraform-docs version, so there is no version to render with." >&2
  exit 1
fi

if ! command -v terraform-docs >/dev/null 2>&1; then
  echo "FAIL: terraform-docs is not on PATH. Install the version ci.yml pins:" >&2
  echo "  go install github.com/terraform-docs/terraform-docs@$pinned" >&2
  exit 1
fi

installed=$(terraform-docs --version | sed -n 's/^terraform-docs version \(v[0-9][0-9.]*\).*/\1/p')
if [ "$installed" != "$pinned" ]; then
  echo "FAIL: terraform-docs ${installed:-of an unknown version} is installed, and ci.yml pins $pinned." >&2
  echo "The two can render a block differently. Install the pinned one:" >&2
  echo "  go install github.com/terraform-docs/terraform-docs@$pinned" >&2
  exit 1
fi

components=$(git ls-files 'components/aws/*/versions.tf' | grep -E '^components/aws/[^/]+/versions\.tf$' | sed 's|/versions\.tf$||' | sort -u)

block='<!-- BEGIN_TF_DOCS -->
<!-- END_TF_DOCS -->'

count=0
stale=0
for dir in $components; do
  count=$((count + 1))
  readme="$dir/README.md"

  if [ "$mode" = check ]; then
    if ! terraform-docs -c .terraform-docs.yml --output-check "$dir" >/dev/null; then
      stale=$((stale + 1))
    fi
    continue
  fi

  if [ ! -f "$readme" ]; then
    printf '# %s\n\n## Inputs and outputs\n\n%s\n' "${dir##*/}" "$block" >"$readme"
  elif ! grep -q '^<!-- BEGIN_TF_DOCS -->$' "$readme"; then
    printf '\n## Inputs and outputs\n\n%s\n' "$block" >>"$readme"
  fi
  terraform-docs -c .terraform-docs.yml "$dir" >/dev/null
done

if [ "$count" -eq 0 ]; then
  echo "FAIL: no component found under components/aws/, so there is nothing to render. Refusing to report a pass." >&2
  exit 1
fi

if [ "$mode" = check ]; then
  if [ "$stale" -gt 0 ]; then
    echo "$stale of $count component README(s) differ from what terraform-docs renders. Regenerate them with: task docs" >&2
    exit 1
  fi
  echo "✓ every one of $count component READMEs carries the inputs and outputs terraform-docs $pinned renders"
else
  echo "Rendered the inputs and outputs of $count components with terraform-docs $pinned."
fi
