#!/usr/bin/env bash
# Run a local script on an instance through SSM (document AWS-RunShellScript) as a given user,
# wait for it and print its status, stdout and stderr. Run it where the AWS CLI is configured.
#
#   ssm-run.sh -i <instance-id> [-u <user>] [-t <seconds>] <local-script> [args...]
#
#   -i  instance ID (i-... or mi-...), required
#   -u  user that runs the script on the instance (default ec2-user), through sudo -i
#   -t  execution timeout in seconds (default 3600); the wait ends after it as well
#   AWS_REGION (or AWS_DEFAULT_REGION) and AWS_PROFILE are used as usual.
#
# Notes:
# - The script travels base64-encoded inside the command parameters, whose total size SSM
#   limits (about 97 KB): larger scripts are refused here; copy them via S3 or FSx instead.
# - SSM keeps the parameters in the command history (aws ssm list-commands): never put
#   credentials into the script or its arguments. Scripts that look like they carry AWS keys
#   are refused. Nothing here prints the environment or the parameters.
# - get-command-invocation returns at most 24,000 characters of stdout and 8,000 of stderr.
#   For long output let the script write a file on the instance and read it in pieces with a
#   second run, e.g. ssm-run.sh -i <id> <(echo 'tail -n 200 /fsx/log/wrf-stack-build.log').
set -Eeuo pipefail

INSTANCE=
RUN_USER=ec2-user
TIMEOUT=3600
while getopts 'i:u:t:h' o; do
    case "${o}" in
        i) INSTANCE=${OPTARG} ;;
        u) RUN_USER=${OPTARG} ;;
        t) TIMEOUT=${OPTARG} ;;
        h) sed -n '2,21p' "$0"; exit 0 ;;
        *) sed -n '2,21p' "$0" >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
SCRIPT=${1:-}
[[ $# -gt 0 ]] && shift

die() { echo "ERROR: $*" >&2; exit 2; }
[[ "${INSTANCE}" =~ ^m?i-[0-9a-f]{8,17}$ ]] || die "-i: expected an instance ID (i-... or mi-...), got '${INSTANCE}'"
[[ "${RUN_USER}" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "-u: not a valid user name: '${RUN_USER}'"
[[ "${TIMEOUT}" =~ ^[0-9]+$ ]] && (( TIMEOUT >= 30 && TIMEOUT <= 172800 )) || die "-t: seconds between 30 and 172800"
[[ -n "${SCRIPT}" && -r "${SCRIPT}" ]] || die "give a readable local script (see -h)"
command -v aws >/dev/null || die "aws CLI not found"
command -v python3 >/dev/null || die "python3 not found"
REGION=${AWS_REGION:-${AWS_DEFAULT_REGION:-}}
[[ -n "${REGION}" ]] || die "set AWS_REGION"

params=$(mktemp)
trap 'rm -f "${params}"' EXIT
# The parameters are built by python3 (json.dumps, shlex.quote): neither the script nor the
# arguments are ever spliced into a shell command line unquoted.
python3 - "${SCRIPT}" "${RUN_USER}" "${TIMEOUT}" "$@" > "${params}" <<'PY'
import base64, json, re, shlex, sys
path, user, timeout, args = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
body = open(path, "rb").read()
secret = re.compile(rb"(AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN|aws_secret_access_key|aws_session_token)\s*[=:]|(?<![A-Z0-9])(AKIA|ASIA)[A-Z0-9]{16}(?![A-Z0-9])")
if secret.search(body) or any(secret.search(a.encode()) for a in args):
    sys.exit("ERROR: the script or its arguments look like they contain AWS credentials; SSM stores command "
             "parameters in its history. Use the instance role instead")
b64 = base64.b64encode(body).decode()
run = "bash -s --" + "".join(" " + shlex.quote(a) for a in args)
if user != "root":
    run = "sudo -u %s -i %s" % (shlex.quote(user), run)
command = "printf '%%s' %s | base64 -d | %s" % (shlex.quote(b64), run)
doc = {"commands": [command], "executionTimeout": [timeout]}
out = json.dumps(doc)
limit = 97 * 1000
if len(out.encode()) > limit:
    sys.exit("ERROR: %s is %d bytes; with base64 the SSM parameters would be %d bytes, more than the limit of "
             "about %d. Copy the script to the instance via S3 or FSx and run it from there"
             % (path, len(body), len(out.encode()), limit))
print(out)
PY

cmd_id=$(aws --region "${REGION}" ssm send-command --instance-ids "${INSTANCE}" \
    --document-name AWS-RunShellScript --comment "ssm-run.sh $(basename "${SCRIPT}")" \
    --parameters "file://${params}" --query Command.CommandId --output text)
[[ "${cmd_id}" =~ ^[0-9a-f-]{36}$ ]] || die "send-command returned no command ID"
echo "command ${cmd_id} on ${INSTANCE} as ${RUN_USER}: $(basename "${SCRIPT}")" >&2

deadline=$((SECONDS + TIMEOUT + 120))
status=Pending
while :; do
    sleep 5
    status=$(aws --region "${REGION}" ssm get-command-invocation --command-id "${cmd_id}" --instance-id "${INSTANCE}" \
        --query Status --output text 2>/dev/null || echo Pending)   # InvocationDoesNotExist right after sending
    case "${status}" in
        Pending|InProgress|Delayed) ;;
        *) break ;;
    esac
    if (( SECONDS > deadline )); then
        echo "still ${status} after ${TIMEOUT}s; check later: aws ssm get-command-invocation --command-id ${cmd_id} --instance-id ${INSTANCE}" >&2
        exit 124
    fi
done

inv=$(aws --region "${REGION}" ssm get-command-invocation --command-id "${cmd_id}" --instance-id "${INSTANCE}" --output json)
python3 -c '
import json, sys
d = json.loads(sys.stdin.read())
out, err = d.get("StandardOutputContent", ""), d.get("StandardErrorContent", "")
print("status=%s response_code=%s" % (d.get("Status"), d.get("ResponseCode")), file=sys.stderr)
sys.stdout.write(out)
if err:
    sys.stderr.write("--- stderr\n" + err + ("" if err.endswith("\n") else "\n"))
if len(out) >= 24000 or len(err) >= 8000:
    print("NOTE: output truncated by SSM (24,000/8,000 characters); write it to a file on the instance and read it with tail -n in a second run", file=sys.stderr)
' <<< "${inv}"
rc=$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("ResponseCode", 1))' <<< "${inv}")
[[ "${status}" == Success ]] || { (( rc > 0 )) || rc=1; }
exit "${rc}"
