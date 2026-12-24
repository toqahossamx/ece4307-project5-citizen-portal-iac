#!/usr/bin/env bash
# Run once in AWS CloudShell, signed in as p5-admin.
set -euo pipefail; cd "$(dirname "$0")"; . ./subject.sh
export AWS_REGION=eu-west-1 AWS_DEFAULT_REGION=eu-west-1 AWS_PAGER=""
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
# An account holds one GitHub provider. The first build already created it; make it only if it is missing.
aws iam get-open-id-connect-provider --open-id-connect-provider-arn "arn:aws:iam::$ACCOUNT:oidc-provider/token.actions.githubusercontent.com" >/dev/null 2>&1 || \
  aws iam create-open-id-connect-provider --url https://token.actions.githubusercontent.com --client-id-list sts.amazonaws.com >/dev/null
aws cloudformation deploy --stack-name p5iac-bootstrap --template-file aws.yaml --capabilities CAPABILITY_NAMED_IAM --parameter-overrides "Subject=$SUBJECT" --no-fail-on-empty-changeset
echo; echo "Add these in GitHub > Settings > Secrets and variables > Actions > Variables:"
echo "  AWS_ROLE_ARN    = arn:aws:iam::$ACCOUNT:role/p5iac-github-deploy"
echo "  TF_STATE_BUCKET = p5iac-tfstate-$ACCOUNT"
