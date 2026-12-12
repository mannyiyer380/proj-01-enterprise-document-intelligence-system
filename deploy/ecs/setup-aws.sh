#!/usr/bin/env bash
# One-time AWS setup for EDIS on ECS (EC2 launch type). Run it in AWS CloudShell:
#
#   git clone https://github.com/mannyiyer380/proj-01-enterprise-document-intelligence-system.git edis
#   cd edis/deploy/ecs
#   bash setup-aws.sh mannyiyer380/proj-01-enterprise-document-intelligence-system
#
# It is safe to run again: anything that already exists is reused.
# Guide: docs/DEPLOY_AWS.md
set -euo pipefail

GITHUB_REPO="${1:?Usage: bash setup-aws.sh <github-owner>/<repo-name>}"
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
[ -n "$REGION" ] || { echo "Set AWS_REGION first, e.g. export AWS_REGION=us-east-1"; exit 1; }
export AWS_REGION="$REGION" AWS_PAGER=""
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
HERE=$(cd "$(dirname "$0")" && pwd)

NAME=edis
EXEC_ROLE=edis-task-execution-role
INSTANCE_ROLE=edis-ecs-instance-role
DEPLOY_ROLE=edis-github-deploy
LOG_GROUP=/ecs/edis

step() { printf '\n==> %s\n' "$1"; }
role_exists() { aws iam get-role --role-name "$1" >/dev/null 2>&1; }

echo "Account $ACCOUNT_ID, region $REGION, GitHub repo $GITHUB_REPO"

# ---------------------------------------------------------------------------
step "1. ECR repository '$NAME' (stores the Docker images)"
if ! aws ecr describe-repositories --repository-names "$NAME" >/dev/null 2>&1; then
  aws ecr create-repository --repository-name "$NAME" \
    --image-scanning-configuration scanOnPush=true >/dev/null
fi
# Keep only the 3 newest images so storage stays almost free.
aws ecr put-lifecycle-policy --repository-name "$NAME" --lifecycle-policy-text '{
  "rules": [{"rulePriority": 1, "description": "Keep the 3 newest images",
    "selection": {"tagStatus": "any", "countType": "imageCountMoreThan", "countNumber": 3},
    "action": {"type": "expire"}}]}' >/dev/null

# ---------------------------------------------------------------------------
step "2. CloudWatch log group $LOG_GROUP (container logs, kept 14 days)"
if ! aws logs describe-log-groups --log-group-name-prefix "$LOG_GROUP" \
     --query "logGroups[?logGroupName=='$LOG_GROUP'] | length(@)" --output text | grep -q '^1$'; then
  aws logs create-log-group --log-group-name "$LOG_GROUP"
fi
aws logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days 14

# ---------------------------------------------------------------------------
step "3a. IAM role $EXEC_ROLE (lets ECS pull the image, write logs and read the keys)"
if ! role_exists "$EXEC_ROLE"; then
  aws iam create-role --role-name "$EXEC_ROLE" --assume-role-policy-document '{
    "Version": "2012-10-17",
    "Statement": [{"Effect": "Allow", "Principal": {"Service": "ecs-tasks.amazonaws.com"}, "Action": "sts:AssumeRole"}]}' >/dev/null
fi
aws iam attach-role-policy --role-name "$EXEC_ROLE" \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
aws iam put-role-policy --role-name "$EXEC_ROLE" --policy-name read-edis-parameters --policy-document "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [{\"Effect\": \"Allow\", \"Action\": \"ssm:GetParameters\",
    \"Resource\": \"arn:aws:ssm:$REGION:$ACCOUNT_ID:parameter/edis/*\"}]}"

step "3b. IAM role $INSTANCE_ROLE (lets the EC2 instance join ECS; allows Session Manager shell)"
if ! role_exists "$INSTANCE_ROLE"; then
  aws iam create-role --role-name "$INSTANCE_ROLE" --assume-role-policy-document '{
    "Version": "2012-10-17",
    "Statement": [{"Effect": "Allow", "Principal": {"Service": "ec2.amazonaws.com"}, "Action": "sts:AssumeRole"}]}' >/dev/null
fi
aws iam attach-role-policy --role-name "$INSTANCE_ROLE" \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role
aws iam attach-role-policy --role-name "$INSTANCE_ROLE" \
  --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
if ! aws iam get-instance-profile --instance-profile-name "$INSTANCE_ROLE" >/dev/null 2>&1; then
  aws iam create-instance-profile --instance-profile-name "$INSTANCE_ROLE" >/dev/null
  aws iam add-role-to-instance-profile --instance-profile-name "$INSTANCE_ROLE" --role-name "$INSTANCE_ROLE"
  echo "Waiting for the new instance profile to be usable..."
  sleep 15
fi

step "3c. GitHub sign-in to AWS (OIDC) and IAM role $DEPLOY_ROLE for GitHub Actions"
OIDC_ARN="arn:aws:iam::$ACCOUNT_ID:oidc-provider/token.actions.githubusercontent.com"
if ! aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_ARN" >/dev/null 2>&1; then
  aws iam create-open-id-connect-provider --url https://token.actions.githubusercontent.com \
    --client-id-list sts.amazonaws.com \
    --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 >/dev/null
fi
# Only workflows running on the main branch of this repo can use the role.
# GitHub identifies a workflow by its "sub" claim. Newer repos use an immutable format that
# includes numeric IDs (repo:owner@123/name@456:...), so ask GitHub which prefix this repo uses
# and accept both that and the classic format (repo:owner/name:...).
SUBS="\"repo:${GITHUB_REPO}:ref:refs/heads/main\""
SUB_PREFIX=$(curl -fsS "https://api.github.com/repos/$GITHUB_REPO/actions/oidc/customization/sub" 2>/dev/null \
  | python3 -c "import json, sys; print(json.load(sys.stdin).get('sub_claim_prefix') or '')" 2>/dev/null || true)
if [ -n "$SUB_PREFIX" ] && [ "$SUB_PREFIX" != "repo:${GITHUB_REPO}" ]; then
  SUBS="$SUBS, \"${SUB_PREFIX}:ref:refs/heads/main\""
fi
echo "GitHub identities allowed: $SUBS"
TRUST="{
  \"Version\": \"2012-10-17\",
  \"Statement\": [{\"Effect\": \"Allow\", \"Principal\": {\"Federated\": \"$OIDC_ARN\"},
    \"Action\": \"sts:AssumeRoleWithWebIdentity\",
    \"Condition\": {\"StringEquals\": {
      \"token.actions.githubusercontent.com:aud\": \"sts.amazonaws.com\",
      \"token.actions.githubusercontent.com:sub\": [$SUBS]}}}]}"
if role_exists "$DEPLOY_ROLE"; then
  aws iam update-assume-role-policy --role-name "$DEPLOY_ROLE" --policy-document "$TRUST"
else
  aws iam create-role --role-name "$DEPLOY_ROLE" --assume-role-policy-document "$TRUST" >/dev/null
fi
aws iam put-role-policy --role-name "$DEPLOY_ROLE" --policy-name deploy-edis --policy-document "{
  \"Version\": \"2012-10-17\",
  \"Statement\": [
    {\"Effect\": \"Allow\", \"Action\": \"ecr:GetAuthorizationToken\", \"Resource\": \"*\"},
    {\"Effect\": \"Allow\", \"Action\": [\"ecr:BatchCheckLayerAvailability\", \"ecr:InitiateLayerUpload\",
      \"ecr:UploadLayerPart\", \"ecr:CompleteLayerUpload\", \"ecr:PutImage\", \"ecr:BatchGetImage\"],
      \"Resource\": \"arn:aws:ecr:$REGION:$ACCOUNT_ID:repository/$NAME\"},
    {\"Effect\": \"Allow\", \"Action\": [\"ecs:RegisterTaskDefinition\", \"ecs:DescribeTaskDefinition\"], \"Resource\": \"*\"},
    {\"Effect\": \"Allow\", \"Action\": [\"ecs:UpdateService\", \"ecs:DescribeServices\"],
      \"Resource\": \"arn:aws:ecs:$REGION:$ACCOUNT_ID:service/$NAME/$NAME\"},
    {\"Effect\": \"Allow\", \"Action\": \"iam:PassRole\", \"Resource\": \"arn:aws:iam::$ACCOUNT_ID:role/$EXEC_ROLE\"}]}"

# ---------------------------------------------------------------------------
step "4. Security group 'edis-web' (allows HTTP and HTTPS in; no SSH)"
VPC_ID=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
[ "$VPC_ID" != "None" ] || { echo "No default VPC in $REGION. Pick a region that has one."; exit 1; }
SG_ID=$(aws ec2 describe-security-groups --filters Name=group-name,Values=edis-web Name=vpc-id,Values="$VPC_ID" \
  --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG_ID" = "None" ]; then
  SG_ID=$(aws ec2 create-security-group --group-name edis-web --description "EDIS HTTP and HTTPS" \
    --vpc-id "$VPC_ID" --query GroupId --output text)
  for port in 80 443; do
    aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --protocol tcp --port "$port" --cidr 0.0.0.0/0 >/dev/null
  done
fi

# ---------------------------------------------------------------------------
step "5. Elastic IP (a fixed public address)"
ALLOC_ID=$(aws ec2 describe-addresses --filters Name=tag:Name,Values=edis --query 'Addresses[0].AllocationId' --output text)
if [ "$ALLOC_ID" = "None" ]; then
  ALLOC_ID=$(aws ec2 allocate-address --domain vpc \
    --tag-specifications 'ResourceType=elastic-ip,Tags=[{Key=Name,Value=edis}]' --query AllocationId --output text)
fi
PUBLIC_IP=$(aws ec2 describe-addresses --allocation-ids "$ALLOC_ID" --query 'Addresses[0].PublicIp' --output text)
SITE="${PUBLIC_IP//./-}.sslip.io"
echo "Site address: https://$SITE"

# ---------------------------------------------------------------------------
step "6. Settings and API keys in SSM Parameter Store (/edis/...)"
aws ssm put-parameter --name /edis/EDIS_SITE --type String --value "$SITE" --overwrite >/dev/null
aws ssm put-parameter --name /edis/CORS_ORIGINS --type String --value "https://$SITE" --overwrite >/dev/null
for key in OPENAI_API_KEY HF_TOKEN; do
  if aws ssm get-parameter --name "/edis/$key" >/dev/null 2>&1; then
    echo "/edis/$key already set (to change it: aws ssm put-parameter --name /edis/$key --type SecureString --overwrite --value ...)"
  else
    read -rsp "Paste your $key (input is hidden) and press Enter: " value; echo
    [ -n "$value" ] || { echo "$key is required."; exit 1; }
    aws ssm put-parameter --name "/edis/$key" --type SecureString --value "$value" >/dev/null
    unset value
  fi
done

# ---------------------------------------------------------------------------
step "7. ECS cluster '$NAME'"
if [ "$(aws ecs describe-clusters --clusters "$NAME" --query 'clusters[0].status' --output text)" != "ACTIVE" ]; then
  aws ecs create-cluster --cluster-name "$NAME" >/dev/null
fi

# ---------------------------------------------------------------------------
step "8. EC2 instance (t3.small, ECS-optimized Amazon Linux 2023)"
INSTANCE_ID=$(aws ec2 describe-instances \
  --filters Name=tag:Name,Values=edis Name=instance-state-name,Values=pending,running,stopping,stopped \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
if [ "$INSTANCE_ID" = "None" ]; then
  AMI_ID=$(aws ssm get-parameter --name /aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id \
    --query Parameter.Value --output text)
  INSTANCE_ID=$(aws ec2 run-instances --image-id "$AMI_ID" --instance-type t3.small \
    --iam-instance-profile Name="$INSTANCE_ROLE" --security-group-ids "$SG_ID" \
    --user-data "file://$HERE/instance-user-data.sh" \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=30,VolumeType=gp3}' \
    --metadata-options HttpTokens=required \
    --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=edis}]' \
    --query 'Instances[0].InstanceId' --output text)
  echo "Launched $INSTANCE_ID, waiting for it to start..."
fi
aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"
aws ec2 associate-address --allocation-id "$ALLOC_ID" --instance-id "$INSTANCE_ID" >/dev/null

# ---------------------------------------------------------------------------
step "9. Task definition and ECS service '$NAME' (0 copies until the first image is pushed)"
IMAGE="$ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com/$NAME:latest"
sed -e "s|__ACCOUNT_ID__|$ACCOUNT_ID|g" -e "s|__REGION__|$REGION|g" -e "s|__IMAGE__|$IMAGE|g" \
  "$HERE/task-definition.json" > /tmp/edis-task-definition.json
aws ecs register-task-definition --cli-input-json file:///tmp/edis-task-definition.json >/dev/null
if [ "$(aws ecs describe-services --cluster "$NAME" --services "$NAME" --query 'services[0].status' --output text)" != "ACTIVE" ]; then
  # minimumHealthyPercent=0 / maximumPercent=100: stop the old copy before starting the new one,
  # so there is never more than one EDIS running and ports 80/443 are free.
  aws ecs create-service --cluster "$NAME" --service-name "$NAME" --task-definition "$NAME" \
    --desired-count 0 --launch-type EC2 \
    --deployment-configuration 'minimumHealthyPercent=0,maximumPercent=100,deploymentCircuitBreaker={enable=true,rollback=true}' >/dev/null
fi

# ---------------------------------------------------------------------------
cat <<EOF

Setup complete.

Next, in GitHub: your repo -> Settings -> Secrets and variables -> Actions -> Variables tab,
add these two repository variables:

  AWS_REGION     $REGION
  AWS_ROLE_ARN   arn:aws:iam::$ACCOUNT_ID:role/$DEPLOY_ROLE

Then run the "Deploy to AWS" workflow (Actions tab) or push to main.
Your site will be at:  https://$SITE
EOF
