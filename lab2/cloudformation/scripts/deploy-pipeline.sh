#!/usr/bin/env bash
###############################################################################
# Triển khai stack CI/CD (CodeCommit + CodeBuild + CodePipeline) – chạy 1 lần.
#   ./scripts/deploy-pipeline.sh
# Biến tuỳ chọn:
#   AWS_REGION (us-east-1) | PIPELINE_STACK (nt548-lab02-pipeline)
#   SOURCE_PROVIDER (CodeCommit | S3) | RUN_TASKCAT (true) | APPROVAL (false)
#   ALLOWED_SSH_CIDR (mặc định: IP public hiện tại /32)
#   KEY_NAME (nt548-key) – tự tạo key pair nếu chưa có, lưu ~/.ssh/<KEY_NAME>.pem
#   ACADEMY=true – chạy trên AWS Academy: dùng LabRole, vockey, LabInstanceProfile
#                  (lưu ý: Learner Lab chặn codebuild:CreateProject)
# Tài khoản cá nhân: nên dùng IAM user/SSO (không dùng root), ví dụ
#   AWS_PROFILE=nt548 ./scripts/deploy-pipeline.sh
###############################################################################
set -euo pipefail
cd "$(dirname "$0")/.."

AWS_REGION="${AWS_REGION:-us-east-1}"
export AWS_DEFAULT_REGION="$AWS_REGION"
PIPELINE_STACK="${PIPELINE_STACK:-nt548-lab02-pipeline}"
SOURCE_PROVIDER="${SOURCE_PROVIDER:-CodeCommit}"
RUN_TASKCAT="${RUN_TASKCAT:-true}"
APPROVAL="${APPROVAL:-false}"
REPO_NAME="${REPO_NAME:-nt548-lab02-cfn}"

if [[ "${ACADEMY:-false}" == "true" ]]; then
  CREATE_ROLES=false; KEY_NAME="${KEY_NAME:-vockey}"; INSTANCE_PROFILE="${INSTANCE_PROFILE:-LabInstanceProfile}"
else
  CREATE_ROLES=true;  KEY_NAME="${KEY_NAME:-nt548-key}"; INSTANCE_PROFILE="${INSTANCE_PROFILE:-}"
fi

# Key pair cho EC2 (tài khoản cá nhân không có sẵn vockey)
if ! aws ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null 2>&1; then
  PEM="$HOME/.ssh/${KEY_NAME}.pem"
  echo ">> Tạo key pair $KEY_NAME -> $PEM"
  mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
  aws ec2 create-key-pair --key-name "$KEY_NAME" --key-type ed25519 \
    --query KeyMaterial --output text > "$PEM"
  chmod 400 "$PEM"
fi

if [[ -z "${ALLOWED_SSH_CIDR:-}" ]]; then
  ALLOWED_SSH_CIDR="$(curl -s https://checkip.amazonaws.com | tr -d '[:space:]')/32"
fi

# Nếu repo CodeCommit đã có sẵn (chạy lại script) thì không tạo mới
CREATE_REPO=true
if [[ "$SOURCE_PROVIDER" == "CodeCommit" ]] && \
   aws codecommit get-repository --repository-name "$REPO_NAME" >/dev/null 2>&1; then
  if ! aws cloudformation describe-stack-resource --stack-name "$PIPELINE_STACK" \
        --logical-resource-id Repository >/dev/null 2>&1; then
    CREATE_REPO=false
  fi
fi

echo ">> Region: $AWS_REGION | Stack: $PIPELINE_STACK | Source: $SOURCE_PROVIDER"
echo ">> SSH cho phép từ: $ALLOWED_SSH_CIDR | Taskcat: $RUN_TASKCAT"
echo ">> Key pair: $KEY_NAME | Tự tạo IAM role: $CREATE_ROLES"

cfn-lint pipeline/pipeline.yaml 2>/dev/null || true

aws cloudformation deploy \
  --template-file pipeline/pipeline.yaml \
  --stack-name "$PIPELINE_STACK" \
  --parameter-overrides \
      SourceProvider="$SOURCE_PROVIDER" \
      RepositoryName="$REPO_NAME" \
      CreateRepository="$CREATE_REPO" \
      AllowedSshCidr="$ALLOWED_SSH_CIDR" \
      RunTaskcat="$RUN_TASKCAT" \
      RequireManualApproval="$APPROVAL" \
      CreateServiceRoles="$CREATE_ROLES" \
      KeyName="$KEY_NAME" \
      InstanceProfileName="$INSTANCE_PROFILE" \
  --capabilities CAPABILITY_IAM \
  --tags Course=NT548 Lab=lab02 \
  --no-fail-on-empty-changeset

aws cloudformation describe-stacks --stack-name "$PIPELINE_STACK" \
  --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output table
