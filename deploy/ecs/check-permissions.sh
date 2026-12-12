#!/usr/bin/env bash
# Checks that this AWS account allows everything setup-aws.sh does, without leaving anything behind.
# EC2 actions use --dry-run (nothing is created). Other services create a test item named
# "edis-permission-check" and delete it straight away.
#
# Run in AWS CloudShell:  bash check-permissions.sh
set -u
export AWS_PAGER=""
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
[ -n "$REGION" ] || { echo "Set AWS_REGION first, e.g. export AWS_REGION=us-east-1"; exit 1; }
export AWS_REGION="$REGION"
TEST=edis-permission-check
BLOCKED=0

ok()  { printf '  OK       %s\n' "$1"; }
bad() { printf '  BLOCKED  %s\n           %s\n' "$1" "$(printf '%s' "$2" | tr '\n' ' ' | cut -c1-300)"; BLOCKED=$((BLOCKED + 1)); }
try() { local name=$1; shift; local out; if out=$("$@" 2>&1); then ok "$name"; else bad "$name" "$out"; fi; }
dry() { local name=$1; shift; local out; out=$("$@" --dry-run 2>&1)
        if grep -q DryRunOperation <<<"$out"; then ok "$name"; else bad "$name" "$out"; fi; }

cleanup() {
  aws iam remove-role-from-instance-profile --instance-profile-name "$TEST" --role-name "$TEST" >/dev/null 2>&1
  aws iam delete-instance-profile --instance-profile-name "$TEST" >/dev/null 2>&1
  aws iam detach-role-policy --role-name "$TEST" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy >/dev/null 2>&1
  aws iam delete-role-policy --role-name "$TEST" --policy-name "$TEST" >/dev/null 2>&1
  aws iam delete-role --role-name "$TEST" >/dev/null 2>&1
  aws ecr delete-repository --repository-name "$TEST" --force >/dev/null 2>&1
  aws logs delete-log-group --log-group-name "/$TEST" >/dev/null 2>&1
  aws ssm delete-parameter --name "/$TEST/plain" >/dev/null 2>&1
  aws ssm delete-parameter --name "/$TEST/secure" >/dev/null 2>&1
  aws ecs delete-cluster --cluster "$TEST" >/dev/null 2>&1
}
trap cleanup EXIT

echo "Account $(aws sts get-caller-identity --query Account --output text 2>&1), region $REGION"

echo; echo "EC2 (dry run, nothing is created)"
VPC_ID=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text 2>&1)
if [[ "$VPC_ID" == vpc-* ]]; then ok "default VPC found ($VPC_ID)"; else bad "default VPC" "$VPC_ID"; fi
[[ "$VPC_ID" == vpc-* ]] && dry "create security group" aws ec2 create-security-group \
  --group-name "$TEST" --description "$TEST" --vpc-id "$VPC_ID"
dry "allocate Elastic IP" aws ec2 allocate-address --domain vpc
AMI_ID=$(aws ssm get-parameter --name /aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id \
  --query Parameter.Value --output text 2>&1)
if [[ "$AMI_ID" == ami-* ]]; then
  ok "ECS-optimized image found ($AMI_ID)"
  dry "launch t3.small instance" aws ec2 run-instances --image-id "$AMI_ID" --instance-type t3.small \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=30,VolumeType=gp3}'
else
  bad "read ECS-optimized image ID" "$AMI_ID"
fi

echo; echo "IAM (test role created, then deleted)"
try "create role" aws iam create-role --role-name "$TEST" --assume-role-policy-document '{
  "Version": "2012-10-17",
  "Statement": [{"Effect": "Allow", "Principal": {"Service": "ecs-tasks.amazonaws.com"}, "Action": "sts:AssumeRole"}]}'
try "attach AWS managed policy" aws iam attach-role-policy --role-name "$TEST" \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
try "add inline policy" aws iam put-role-policy --role-name "$TEST" --policy-name "$TEST" --policy-document '{
  "Version": "2012-10-17",
  "Statement": [{"Effect": "Allow", "Action": "ssm:GetParameters", "Resource": "*"}]}'
try "create instance profile" aws iam create-instance-profile --instance-profile-name "$TEST"
try "add role to instance profile" aws iam add-role-to-instance-profile \
  --instance-profile-name "$TEST" --role-name "$TEST"
OIDC_ARN="arn:aws:iam::$(aws sts get-caller-identity --query Account --output text):oidc-provider/token.actions.githubusercontent.com"
if aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN" >/dev/null 2>&1; then
  ok "GitHub OIDC provider already exists"
else
  try "create GitHub OIDC provider" aws iam create-open-id-connect-provider \
    --url https://token.actions.githubusercontent.com --client-id-list sts.amazonaws.com \
    --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1
  aws iam delete-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN" >/dev/null 2>&1
fi

echo; echo "ECR, CloudWatch Logs, Parameter Store, ECS (test items created, then deleted)"
try "create ECR repository" aws ecr create-repository --repository-name "$TEST"
try "create log group" aws logs create-log-group --log-group-name "/$TEST"
try "create parameter" aws ssm put-parameter --name "/$TEST/plain" --type String --value test
try "create encrypted parameter" aws ssm put-parameter --name "/$TEST/secure" --type SecureString --value test
try "create ECS cluster" aws ecs create-cluster --cluster-name "$TEST"

echo
if [ "$BLOCKED" -eq 0 ]; then
  echo "All checks passed. setup-aws.sh should work in this account and region."
else
  echo "$BLOCKED check(s) blocked. Copy this output and share it before running setup-aws.sh."
fi
