#!/usr/bin/env bash
# Replace the admin role of an InfraForge deployment host with a least-privilege role.
# Run it from a shell with admin credentials for the customer account (for example on the
# deployment host while it still has the admin role). CDK must already be bootstrapped in
# the target region.
#
#   ./make-deployer-role.sh plan   [options]   read only: discover, render, validate, simulate
#   ./make-deployer-role.sh create [options]   create or update the role and instance profile
#   ./make-deployer-role.sh attach --instance-id i-xxxx [options]
#                                              switch the instance to the new instance profile,
#                                              write the rollback command to rollback-<instance>.sh
#
# Options:
#   --region <region>        target region (default: AWS_REGION / AWS_DEFAULT_REGION)
#   --stack-name <name>      InfraForge global.stackName (default: aws-infra-forge)
#   --role-name <name>       new role and instance profile name (default: infraforge-deployer)
#   --toolkit-stack <name>   CDK toolkit stack (default: CDKToolkit)
#   --ssm                    attach AmazonSSMManagedInstanceCore (Session Manager access)
#   --src-s3 s3://b/prefix   read-only access to an S3 source cache (hpc_build HPC_SRC_S3)
#   --existing-vpc           InfraForge reuses an existing VPC (vpcId): allow the CDK lookup role
#   --out <dir>              where rendered files go (default: ./out-<account>-<region>)
#   --allow-admin-exec-role  accept a CDK cfn-exec role with AdministratorAccess (the default
#                            bootstrap). Without it the checks fail on such a role, because the
#                            host could still deploy anything; see iam/README.md
#
# What the role allows (derived from InfraForge main@2bac14c48e80):
#   - sts:AssumeRole on the CDK deploy and file-publishing roles (cdk deploy / destroy / diff)
#   - the AWS API calls InfraForge makes itself during synthesis, with the host credentials:
#     ec2 Describe{AvailabilityZones,Images,KeyPairs,PlacementGroups} in the target region,
#     iam:GetInstanceProfile, secretsmanager Describe/GetSecretValue on <stack-name>-* secrets
# Everything else (VPC, FSx, AD, RDS, IAM roles, the cluster) is created by the CDK
# CloudFormation execution role, never with the host credentials.
# Through cdk deploy the host can still do whatever that execution role can do: with the
# default bootstrap (AdministratorAccess) that is everything in the account. The checks fail
# on such a role unless --allow-admin-exec-role is given; scope it with
# cdk bootstrap --cloudformation-execution-policies (iam/README.md).
set -Eeuo pipefail

CMD=${1:-}
[[ "${CMD}" =~ ^(plan|create|attach)$ ]] || { sed -n '2,36p' "$0"; exit 2; }
shift
REGION=${AWS_REGION:-${AWS_DEFAULT_REGION:-}}
STACK_NAME=aws-infra-forge
ROLE_NAME=infraforge-deployer
TOOLKIT_STACK=CDKToolkit
WITH_SSM=0
SRC_S3=
EXISTING_VPC=0
INSTANCE_ID=
OUT=
ALLOW_ADMIN_EXEC=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --region) REGION=$2; shift 2 ;;
        --stack-name) STACK_NAME=$2; shift 2 ;;
        --role-name) ROLE_NAME=$2; shift 2 ;;
        --toolkit-stack) TOOLKIT_STACK=$2; shift 2 ;;
        --ssm) WITH_SSM=1; shift ;;
        --src-s3) SRC_S3=$2; shift 2 ;;
        --existing-vpc) EXISTING_VPC=1; shift ;;
        --instance-id) INSTANCE_ID=$2; shift 2 ;;
        --out) OUT=$2; shift 2 ;;
        --allow-admin-exec-role) ALLOW_ADMIN_EXEC=1; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[[ -n "${REGION}" ]] || { echo "ERROR: set --region or AWS_REGION" >&2; exit 2; }
[[ "${CMD}" != attach || -n "${INSTANCE_ID}" ]] || { echo "ERROR: attach needs --instance-id" >&2; exit 2; }
if [[ -n "${SRC_S3}" && ! "${SRC_S3}" =~ ^s3://[a-z0-9.-]+(/.*)?$ ]]; then
    echo "ERROR: --src-s3 must look like s3://bucket/prefix" >&2; exit 2
fi
export AWS_REGION=${REGION}
command -v aws >/dev/null && command -v python3 >/dev/null || { echo "ERROR: needs aws CLI and python3" >&2; exit 2; }

log() { printf '%s\n' "$*"; }
ok() { printf 'OK    %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; FAILED=1; }
FAILED=0

# ---- discovery -------------------------------------------------------------------------
CALLER_ARN=$(aws sts get-caller-identity --query Arn --output text)
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
PARTITION=$(cut -d: -f2 <<< "${CALLER_ARN}")
case "${PARTITION}" in
    aws-cn) EC2_PRINCIPAL=ec2.amazonaws.com.cn ;;
    *) EC2_PRINCIPAL=ec2.amazonaws.com ;;
esac
OUT=${OUT:-./out-${ACCOUNT}-${REGION}}
mkdir -p "${OUT}"
log "account=${ACCOUNT} partition=${PARTITION} region=${REGION} caller=${CALLER_ARN}"

QUALIFIER=$(aws cloudformation describe-stacks --stack-name "${TOOLKIT_STACK}" \
    --query "Stacks[0].Parameters[?ParameterKey=='Qualifier'].ParameterValue | [0]" --output text 2>/dev/null) ||
    { echo "ERROR: CDK toolkit stack ${TOOLKIT_STACK} not found in ${REGION}; bootstrap first" >&2; exit 1; }
[[ -z "${QUALIFIER}" || "${QUALIFIER}" == None ]] && QUALIFIER=hnb659fds
BOOT_VERSION=$(aws ssm get-parameter --name "/cdk-bootstrap/${QUALIFIER}/version" --query Parameter.Value --output text 2>/dev/null || echo unknown)
log "cdk bootstrap qualifier=${QUALIFIER} version=${BOOT_VERSION}"

cdk_role() { echo "arn:${PARTITION}:iam::${ACCOUNT}:role/cdk-${QUALIFIER}-$1-role-${ACCOUNT}-${REGION}"; }
CDK_ROLES=("$(cdk_role deploy)" "$(cdk_role file-publishing)")
[[ ${EXISTING_VPC} == 1 ]] && CDK_ROLES+=("$(cdk_role lookup)")
for arn in "${CDK_ROLES[@]}"; do
    name=${arn##*/}
    trust=$(aws iam get-role --role-name "${name}" --query Role.AssumeRolePolicyDocument --output json 2>/dev/null) ||
        { bad "${name} does not exist"; continue; }
    if grep -q "arn:${PARTITION}:iam::${ACCOUNT}:root" <<< "${trust}"; then
        ok "${name} exists and trusts this account"
    else
        bad "${name} does not trust arn:${PARTITION}:iam::${ACCOUNT}:root; add the new role to its trust policy"
    fi
done
EXEC_POLICIES=$(aws iam list-attached-role-policies --role-name "cdk-${QUALIFIER}-cfn-exec-role-${ACCOUNT}-${REGION}" \
    --query 'AttachedPolicies[].PolicyName' --output text 2>/dev/null || echo unknown)
log "CDK CloudFormation execution role policies: ${EXEC_POLICIES} (resources are created with this role)"
if grep -qw AdministratorAccess <<< "${EXEC_POLICIES}" || [[ "${EXEC_POLICIES}" == unknown ]]; then
    what="has AdministratorAccess"
    [[ "${EXEC_POLICIES}" == unknown ]] && what="has policies that could not be read"
    echo "WARNING: cdk-${QUALIFIER}-cfn-exec-role ${what}. Through the deploy role, any template this host deploys" >&2
    echo "         runs with that role, so the host may still change anything in the account (for example create" >&2
    echo "         an admin IAM role). The policy below limits what the host does directly, not what it can deploy." >&2
    echo "         To limit that as well, re-bootstrap with a scoped execution policy, see iam/README.md." >&2
    if (( ALLOW_ADMIN_EXEC )); then
        log "accepted with --allow-admin-exec-role: treat the deployment host as an administrator-level host"
    else
        bad "cdk-${QUALIFIER}-cfn-exec-role ${what}; scope it (iam/README.md) or pass --allow-admin-exec-role to accept"
    fi
fi

# ---- render ----------------------------------------------------------------------------
export PARTITION ACCOUNT REGION STACK_NAME SRC_S3 EC2_PRINCIPAL
export CDK_ROLES_JSON=$(printf '%s\n' "${CDK_ROLES[@]}" | python3 -c 'import json,sys; print(json.dumps([l.strip() for l in sys.stdin if l.strip()]))')
python3 - "${OUT}" <<'PY'
import json, os, sys
out = sys.argv[1]
p, a, r, stack = os.environ["PARTITION"], os.environ["ACCOUNT"], os.environ["REGION"], os.environ["STACK_NAME"]
st = [
    {"Sid": "AssumeCdkBootstrapRoles", "Effect": "Allow", "Action": "sts:AssumeRole",
     "Resource": json.loads(os.environ["CDK_ROLES_JSON"])},
    {"Sid": "SynthTimeEc2Lookups", "Effect": "Allow",
     "Action": ["ec2:DescribeAvailabilityZones", "ec2:DescribeImages", "ec2:DescribeKeyPairs", "ec2:DescribePlacementGroups"],
     "Resource": "*", "Condition": {"StringEquals": {"aws:RequestedRegion": r}}},
    {"Sid": "SynthTimeInstanceProfileCheck", "Effect": "Allow", "Action": "iam:GetInstanceProfile",
     "Resource": f"arn:{p}:iam::{a}:instance-profile/*"},
    {"Sid": "SynthTimeReadStackPasswords", "Effect": "Allow",
     "Action": ["secretsmanager:DescribeSecret", "secretsmanager:GetSecretValue"],
     "Resource": f"arn:{p}:secretsmanager:{r}:{a}:secret:{stack}-*"},
]
src = os.environ.get("SRC_S3", "")
if src:
    bucket, _, prefix = src[len("s3://"):].partition("/")
    prefix = prefix.strip("/")
    st.append({"Sid": "ReadSourceCacheObjects", "Effect": "Allow", "Action": "s3:GetObject",
               "Resource": f"arn:{p}:s3:::{bucket}/{prefix + '/' if prefix else ''}*"})
    lst = {"Sid": "ListSourceCache", "Effect": "Allow", "Action": "s3:ListBucket", "Resource": f"arn:{p}:s3:::{bucket}"}
    if prefix:
        lst["Condition"] = {"StringLike": {"s3:prefix": [prefix, prefix + "/*"]}}
    st.append(lst)
json.dump({"Version": "2012-10-17", "Statement": st}, open(f"{out}/deployer-policy.json", "w"), indent=2)
json.dump({"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Principal": {"Service": os.environ["EC2_PRINCIPAL"]},
           "Action": "sts:AssumeRole"}]}, open(f"{out}/trust-policy.json", "w"), indent=2)
PY
ok "rendered ${OUT}/deployer-policy.json and ${OUT}/trust-policy.json"

# ---- validate --------------------------------------------------------------------------
findings=$(aws accessanalyzer validate-policy --policy-type IDENTITY_POLICY \
    --policy-document "file://${OUT}/deployer-policy.json" --query 'findings[].[findingType,issueCode]' --output text)
[[ -z "${findings}" ]] && ok "Access Analyzer: identity policy has no findings" || bad "Access Analyzer identity policy findings: ${findings}"
findings=$(aws accessanalyzer validate-policy --policy-type RESOURCE_POLICY \
    --validate-policy-resource-type AWS::IAM::AssumeRolePolicyDocument \
    --policy-document "file://${OUT}/trust-policy.json" --query 'findings[].[findingType,issueCode]' --output text)
[[ -z "${findings}" ]] && ok "Access Analyzer: trust policy has no findings" || bad "Access Analyzer trust policy findings: ${findings}"

POLICY_TEXT=$(cat "${OUT}/deployer-policy.json")
sim() {   # action resource expected [requested-region]
    local extra=() got
    [[ -n "${4:-}" ]] && extra=(--context-entries "ContextKeyName=aws:RequestedRegion,ContextKeyValues=$4,ContextKeyType=string")
    got=$(aws iam simulate-custom-policy --policy-input-list "${POLICY_TEXT}" --action-names "$1" --resource-arns "$2" \
        ${extra[@]+"${extra[@]}"} --query 'EvaluationResults[0].EvalDecision' --output text)
    [[ "${got}" == "$3" ]] && ok "simulate $1 $(basename "$2") -> ${got}" || bad "simulate $1 $2 -> ${got}, expected $3"
}
log "simulations cover the host credentials only; CloudFormation deployments act with the execution role (see the warning above)"
sim sts:AssumeRole "$(cdk_role deploy)" allowed
sim sts:AssumeRole "$(cdk_role file-publishing)" allowed
sim sts:AssumeRole "$(cdk_role cfn-exec)" implicitDeny
sim ec2:DescribeImages '*' allowed "${REGION}"
sim ec2:DescribeImages '*' implicitDeny us-west-2
sim secretsmanager:GetSecretValue "arn:${PARTITION}:secretsmanager:${REGION}:${ACCOUNT}:secret:${STACK_NAME}-x-DirectoryPassword-AbCdEf" allowed
sim secretsmanager:GetSecretValue "arn:${PARTITION}:secretsmanager:${REGION}:${ACCOUNT}:secret:other-AbCdEf" implicitDeny
sim cloudformation:CreateStack "arn:${PARTITION}:cloudformation:${REGION}:${ACCOUNT}:stack/${STACK_NAME}/x" implicitDeny
sim iam:CreateRole "arn:${PARTITION}:iam::${ACCOUNT}:role/x" implicitDeny
sim iam:PassRole "arn:${PARTITION}:iam::${ACCOUNT}:role/x" implicitDeny
sim ec2:RunInstances "arn:${PARTITION}:ec2:${REGION}:${ACCOUNT}:instance/*" implicitDeny "${REGION}"
(( FAILED == 0 )) || { echo "checks failed; nothing was changed" >&2; exit 1; }
[[ "${CMD}" == plan ]] && { log "plan done; nothing was changed"; exit 0; }

# ---- create ----------------------------------------------------------------------------
if aws iam get-role --role-name "${ROLE_NAME}" >/dev/null 2>&1; then
    log "role ${ROLE_NAME} exists; updating its trust and inline policy"
    aws iam update-assume-role-policy --role-name "${ROLE_NAME}" --policy-document "file://${OUT}/trust-policy.json"
else
    aws iam create-role --role-name "${ROLE_NAME}" --assume-role-policy-document "file://${OUT}/trust-policy.json" \
        --description "InfraForge deployment host, least privilege (cdk deploy via bootstrap roles)" \
        --tags Key=purpose,Value=infraforge-deployer >/dev/null
    ok "created role ${ROLE_NAME}"
fi
aws iam put-role-policy --role-name "${ROLE_NAME}" --policy-name infraforge-deploy --policy-document "file://${OUT}/deployer-policy.json"
ok "put inline policy infraforge-deploy"
if [[ ${WITH_SSM} == 1 ]]; then
    aws iam attach-role-policy --role-name "${ROLE_NAME}" --policy-arn "arn:${PARTITION}:iam::aws:policy/AmazonSSMManagedInstanceCore"
    ok "attached AmazonSSMManagedInstanceCore"
fi
if ! aws iam get-instance-profile --instance-profile-name "${ROLE_NAME}" >/dev/null 2>&1; then
    aws iam create-instance-profile --instance-profile-name "${ROLE_NAME}" >/dev/null
    ok "created instance profile ${ROLE_NAME}"
fi
if ! aws iam get-instance-profile --instance-profile-name "${ROLE_NAME}" --query 'InstanceProfile.Roles[].RoleName' --output text | grep -qx "${ROLE_NAME}"; then
    aws iam add-role-to-instance-profile --instance-profile-name "${ROLE_NAME}" --role-name "${ROLE_NAME}"
    ok "added role to instance profile"
fi
[[ "${CMD}" == create ]] && { log "create done; the instance is unchanged. Next: $0 attach --instance-id <id> --region ${REGION} ..."; exit 0; }

# ---- attach ----------------------------------------------------------------------------
PROFILE_ARN=$(aws iam get-instance-profile --instance-profile-name "${ROLE_NAME}" --query InstanceProfile.Arn --output text)
sleep 10   # new instance profiles take a few seconds to become usable by EC2
read -r ASSOC_ID OLD_PROFILE < <(aws ec2 describe-iam-instance-profile-associations \
    --filters "Name=instance-id,Values=${INSTANCE_ID}" "Name=state,Values=associated" \
    --query 'IamInstanceProfileAssociations[0].[AssociationId,IamInstanceProfile.Arn]' --output text)
ROLLBACK=${OUT}/rollback-${INSTANCE_ID}.sh
if [[ -n "${ASSOC_ID}" && "${ASSOC_ID}" != None ]]; then
    {
        echo "#!/bin/bash"
        echo "# restore the instance profile ${INSTANCE_ID} had before $(date -u +%FT%TZ)"
        echo "set -e"
        echo "A=\$(aws ec2 describe-iam-instance-profile-associations --region ${REGION} --filters Name=instance-id,Values=${INSTANCE_ID} Name=state,Values=associated --query 'IamInstanceProfileAssociations[0].AssociationId' --output text)"
        echo "aws ec2 replace-iam-instance-profile-association --region ${REGION} --association-id \"\$A\" --iam-instance-profile Arn=${OLD_PROFILE}"
    } > "${ROLLBACK}"
    chmod 700 "${ROLLBACK}"
    aws ec2 replace-iam-instance-profile-association --association-id "${ASSOC_ID}" --iam-instance-profile "Arn=${PROFILE_ARN}" >/dev/null
    ok "${INSTANCE_ID}: ${OLD_PROFILE} -> ${PROFILE_ARN}"
    log "rollback: ${ROLLBACK}"
else
    aws ec2 associate-iam-instance-profile --instance-id "${INSTANCE_ID}" --iam-instance-profile "Arn=${PROFILE_ARN}" >/dev/null
    ok "${INSTANCE_ID}: associated ${PROFILE_ARN} (it had no instance profile)"
fi
cat <<EOF
Next, on the deployment host (as the user that runs InfraForge):
  aws sts get-caller-identity                  # Arn must show assumed-role/${ROLE_NAME}/...
  export AWS_REGION=${REGION}
  cd <InfraForge>/cmd/infraforge && cdk synth --app ./infraforge > /dev/null && cdk diff --app ./infraforge
  aws iam list-roles --max-items 1             # must fail with AccessDenied
The instance metadata service hands out the new role's credentials within a few minutes. Processes
that already cached admin credentials keep them until those expire; restart long-running shells.
EOF
