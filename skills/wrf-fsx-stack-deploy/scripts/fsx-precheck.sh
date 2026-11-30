#!/usr/bin/env bash
# Read-only pre-flight check for an FSx for Lustre file system that will hold the WRF stack.
# Only calls aws fsx/ec2 describe-* APIs and, when /fsx is mounted, read-only local commands.
#
# Inputs (environment):
#   FSX_ID       FSx file system ID (required)
#   SUBNET_ID    subnet of the compute/build node (required)
#   AWS_REGION   region (required)
#   AWS_PROFILE  CLI profile (optional; the aws CLI reads it from the environment)
#   WRF_VERSION  default 4.6.0
#   MIN_FREE_GB  minimum free space on a mounted /fsx, default 100. The Arm compiler takes
#                about 5 GB and the WRF stack about 1.2 GB; with source archives and build intermediates
#                about 30 GB. The default leaves headroom for sources, logs and test cases.
#   ALLOW_SCRATCH  set to 1 to downgrade SCRATCH_1/SCRATCH_2 from FAIL to WARN
#   FSX_CLIENT_SG  security group the clients (build node, cluster nodes) carry to reach FSx
#                  (make-cluster-config.py --fsx-client-sg); checked against the FSx security
#                  groups when set. Required before generating a cluster configuration.
set -uo pipefail

WRF_VERSION=${WRF_VERSION:-4.6.0}
MIN_FREE_GB=${MIN_FREE_GB:-100}
ALLOW_SCRATCH=${ALLOW_SCRATCH:-0}
FSX_ID=${FSX_ID:-}
FSX_CLIENT_SG=${FSX_CLIENT_SG:-}
SUBNET_ID=${SUBNET_ID:-}
AWS_REGION=${AWS_REGION:-}
[[ -n "${AWS_PROFILE:-}" ]] && export AWS_PROFILE

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n '2,15p' "$0"; exit 0
fi

failures=0; passes=0; warnings=0
pass() { echo "PASS: $*"; passes=$((passes + 1)); }
fail() { echo "FAIL: $*"; failures=$((failures + 1)); }
warn() { echo "WARN: $*"; warnings=$((warnings + 1)); }
info() { echo "INFO: $*"; }

[[ -n "${FSX_ID}" && -n "${SUBNET_ID}" && -n "${AWS_REGION}" ]] || { echo "ERROR: set FSX_ID, SUBNET_ID and AWS_REGION (AWS_PROFILE optional)" >&2; exit 2; }
command -v aws >/dev/null 2>&1 || { echo "ERROR: aws CLI not found" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 not found" >&2; exit 2; }

awsq() { aws --region "${AWS_REGION}" "$@"; }
fsx_q() { awsq fsx describe-file-systems --file-system-ids "${FSX_ID}" --query "FileSystems[0].$1" --output text; }

echo "=== FSx file system ==="
# If the FSx API is not reachable (for example an instance role without fsx:Describe*),
# the AWS-side checks fail once and the local checks on a mounted /fsx still run.
aws_ok=1
lifecycle=$(fsx_q Lifecycle 2>&1) || { fail "describe-file-systems failed for FSX_ID (AWS-side checks skipped): $(head -n2 <<< "${lifecycle}" | cut -c1-300)"; aws_ok=0; }
mount_name=
if (( aws_ok )); then
fs_type=$(fsx_q FileSystemType)
fs_version=$(fsx_q FileSystemTypeVersion)
deployment=$(fsx_q LustreConfiguration.DeploymentType)
fsx_vpc=$(fsx_q VpcId)
fsx_subnets=$(fsx_q SubnetIds)
fsx_enis=$(fsx_q NetworkInterfaceIds)
capacity=$(fsx_q StorageCapacity)
mount_name=$(fsx_q LustreConfiguration.MountName)

[[ "${fs_type}" == "LUSTRE" ]] && pass "FileSystemType=LUSTRE" || fail "FileSystemType=${fs_type}, expected LUSTRE"
[[ "${lifecycle}" == "AVAILABLE" ]] && pass "Lifecycle=AVAILABLE" || fail "Lifecycle=${lifecycle}, expected AVAILABLE"
[[ "${fs_version}" == "2.15" ]] && pass "FileSystemTypeVersion=2.15" || fail "FileSystemTypeVersion=${fs_version}, expected 2.15"
case "${deployment}" in
    PERSISTENT_2) pass "DeploymentType=PERSISTENT_2" ;;
    PERSISTENT_1)
        pass "DeploymentType=PERSISTENT_1"
        warn "PERSISTENT_1 throughput tiers are only 50/100/200 MB/s/TiB; PERSISTENT_2 is recommended" ;;
    SCRATCH_1|SCRATCH_2)
        if [[ "${ALLOW_SCRATCH}" == 1 ]]; then
            warn "DeploymentType=${deployment}: data is not persistent, not suitable for a shared software stack (allowed by ALLOW_SCRATCH=1)"
        else
            fail "DeploymentType=${deployment}: data is not persistent, not suitable for a shared software stack (set ALLOW_SCRATCH=1 to accept)"
        fi ;;
    *) fail "DeploymentType=${deployment} is not a supported value (expected PERSISTENT_2 or PERSISTENT_1)" ;;
esac
info "StorageCapacity=${capacity} GiB"

echo "=== Network ==="
subnet_info=$(awsq ec2 describe-subnets --subnet-ids "${SUBNET_ID}" --query 'Subnets[0].[VpcId,AvailabilityZone,CidrBlock]' --output text 2>&1) || { fail "describe-subnets failed for SUBNET_ID: ${subnet_info}"; subnet_info=""; }
read -r node_vpc node_az node_cidr <<< "${subnet_info}"
if [[ -n "${node_vpc:-}" ]]; then
    [[ "${node_vpc}" == "${fsx_vpc}" ]] && pass "FSx and SUBNET_ID are in the same VPC" || fail "VPC mismatch: FSx in ${fsx_vpc}, SUBNET_ID in ${node_vpc}"
    # shellcheck disable=SC2086
    fsx_azs=$(awsq ec2 describe-subnets --subnet-ids ${fsx_subnets} --query 'Subnets[].AvailabilityZone' --output text 2>&1)
    if grep -qw -- "${node_az}" <<< "${fsx_azs}"; then
        pass "FSx and SUBNET_ID are in the same AZ (${node_az})"
    else
        fail "AZ mismatch: FSx in ${fsx_azs}, SUBNET_ID in ${node_az}"
    fi
fi

# The FSx and its clients use dedicated security groups (AWS: "File system access control with
# Amazon VPC"): never the VPC default group, whose other rules every member would inherit.
CLIENT_EVAL=$(cat <<'PY'
import sys, json
fsx = json.loads(sys.argv[1])["SecurityGroups"]
client_id = sys.argv[2]
client = json.loads(sys.argv[3])["SecurityGroups"] if client_id else []
ports = [988] + list(range(1018, 1024))
fsx_ids = {g["GroupId"] for g in fsx}
def covers(perm, port):
    proto = perm.get("IpProtocol")
    if proto == "-1":
        return True
    return proto in ("tcp", "6") and perm.get("FromPort", 0) <= port <= perm.get("ToPort", 65535)
def from_groups(perm):
    return {pair.get("GroupId") for pair in perm.get("UserIdGroupPairs", [])}
def allowed(perms, port, sources, any_cidr=False):
    for perm in perms:
        if not covers(perm, port):
            continue
        if from_groups(perm) & sources:
            return True
        if any_cidr and any(r.get("CidrIp") == "0.0.0.0/0" for r in perm.get("IpRanges", [])):
            return True
    return False
out = []
defaults = sorted(g["GroupId"] for g in fsx if g.get("GroupName") == "default")
out.append("fsx_default=" + (",".join(defaults) or "none"))
if client_id:
    if not client:
        out.append("client=missing")
    else:
        c = client[0]
        out.append("client_default=%d" % (c.get("GroupName") == "default"))
        out.append("client_vpc=" + c.get("VpcId", ""))
        miss = []
        for port in (988, 1018):
            rng = [port] if port == 988 else list(range(1018, 1024))
            if not all(any(allowed(g.get("IpPermissions", []), p, {client_id}) for g in fsx) for p in rng):
                miss.append("fsx-in-from-client:%s" % ("988" if port == 988 else "1018-1023"))
            if not all(allowed(c.get("IpPermissions", []), p, {client_id}) for p in rng):
                miss.append("client-in-from-self:%s" % ("988" if port == 988 else "1018-1023"))
            if not all(allowed(c.get("IpPermissions", []), p, fsx_ids) for p in rng):
                miss.append("client-in-from-fsx:%s" % ("988" if port == 988 else "1018-1023"))
            if not all(allowed(c.get("IpPermissionsEgress", []), p, fsx_ids, any_cidr=True) for p in rng):
                miss.append("client-out-to-fsx:%s" % ("988" if port == 988 else "1018-1023"))
            if not all(any(allowed(g.get("IpPermissionsEgress", []), p, {client_id}, any_cidr=True) for g in fsx) for p in rng):
                miss.append("fsx-out-to-client:%s" % ("988" if port == 988 else "1018-1023"))
        out.append("client_missing=" + (",".join(miss) or "none"))
        extra = [r.get("CidrIp") for perm in c.get("IpPermissions", []) for r in perm.get("IpRanges", [])]
        extra += [r.get("CidrIpv6") for perm in c.get("IpPermissions", []) for r in perm.get("Ipv6Ranges", [])]
        extra += [pl.get("PrefixListId") for perm in c.get("IpPermissions", []) for pl in perm.get("PrefixListIds", [])]
        out.append("client_cidr_sources=" + (",".join(sorted(set(extra))) or "none"))
print(" ".join(out))
PY
)

SG_EVAL=$(cat <<'PY'
import sys, json, ipaddress, os
cidr = sys.argv[1]
data = json.load(sys.stdin)
# entries of the managed prefix lists the rules use: {"pl-...": ["cidr", ...]}, or null when
# they could not be read
pl = json.loads(os.environ.get("PL_JSON") or "{}")
node = ipaddress.ip_network(cidr) if cidr else None
covered, via_sg, wide, cidr_src = set(), False, set(), set()
lustre = set([988] + list(range(1018, 1024)))
for sg in data["SecurityGroups"]:
    for perm in sg.get("IpPermissions", []):
        proto = perm.get("IpProtocol")
        lo, hi = (0, 65535) if proto in ("-1", None) else (perm.get("FromPort", 0), perm.get("ToPort", 65535))
        hits_lustre = proto in ("tcp", "6", "-1") and any(lo <= p <= hi for p in lustre)
        # the sources of FSx rules are security group IDs only (references/fsx.md): an address
        # range or a prefix list on the Lustre ports, or on every port, admits hosts outside the
        # client group, even when the range is private
        if hits_lustre or proto == "-1":
            for r in perm.get("IpRanges", []):
                cidr_src.add("%s:%s" % (sg.get("GroupId"), r.get("CidrIp")))
            for r in perm.get("Ipv6Ranges", []):
                cidr_src.add("%s:%s" % (sg.get("GroupId"), r.get("CidrIpv6")))
            for r in perm.get("PrefixListIds", []):
                cidr_src.add("%s:%s" % (sg.get("GroupId"), r.get("PrefixListId")))
        # sources broader than a private network (0.0.0.0/0, ::/0, public ranges) on the Lustre
        # ports, or on every port, expose the file system beyond the VPC
        for r in perm.get("IpRanges", []) + perm.get("Ipv6Ranges", []):
            net = ipaddress.ip_network(r.get("CidrIp") or r.get("CidrIpv6"))
            if (hits_lustre or proto == "-1") and (net.prefixlen == 0 or not net.is_private):
                wide.add("%s:%s" % (sg.get("GroupId"), net))
        # a prefix list source counts by its entries; one that cannot be read is not accepted
        for r in perm.get("PrefixListIds", []):
            if not (hits_lustre or proto == "-1"):
                continue
            plid = r.get("PrefixListId")
            entries = pl.get(plid) if isinstance(pl, dict) else None
            if entries is None:
                wide.add("%s:%s(entries not readable)" % (sg.get("GroupId"), plid))
                continue
            for c in entries:
                net = ipaddress.ip_network(c)
                if net.prefixlen == 0 or not net.is_private:
                    wide.add("%s:%s:%s" % (sg.get("GroupId"), plid, net))
        if proto not in ("tcp", "6", "-1"):
            continue
        src_ok = False
        for r in perm.get("IpRanges", []):
            net = ipaddress.ip_network(r["CidrIp"])
            if node is None or net.version != node.version or node.subnet_of(net):
                src_ok = True
        if perm.get("UserIdGroupPairs"):
            src_ok = True
            via_sg = True
        if not src_ok:
            continue
        covered.update(range(lo, hi + 1))
need = {"988": [988], "1018-1023": list(range(1018, 1024))}
out = []
for name, ports in need.items():
    miss = [p for p in ports if p not in covered]
    out.append("%s=%s" % (name, "OK" if not miss else "MISSING:" + ",".join(map(str, miss))))
out.append("via_sg=%d" % via_sg)
out.append("cidr_src=" + (",".join(sorted(cidr_src)) or "none"))
out.append("wide=" + (",".join(sorted(wide)) or "none"))
print(" ".join(out))
PY
)

# shellcheck disable=SC2086
sg_raw=$(awsq ec2 describe-network-interfaces --network-interface-ids ${fsx_enis} --query 'NetworkInterfaces[].Groups[].GroupId' --output text 2>&1); sg_rc=$?
sg_ids=$(tr '\t' '\n' <<< "${sg_raw}" | sort -u | tr '\n' ' ')
if [[ ${sg_rc} -ne 0 || -z "${sg_ids// /}" ]]; then
    fail "could not determine the FSx security groups from its network interfaces: ${sg_raw}"
else
    # shellcheck disable=SC2086
    sg_json=$(awsq ec2 describe-security-groups --group-ids ${sg_ids} --output json 2>&1); sg_rc=$?
    if [[ ${sg_rc} -eq 0 ]]; then
        # resolve the managed prefix lists used as sources (read only)
        pl_json="{"
        for plid in $(python3 -c 'import json,sys; print(" ".join(sorted({p["PrefixListId"] for g in json.load(sys.stdin)["SecurityGroups"] for r in g.get("IpPermissions", []) for p in r.get("PrefixListIds", [])})))' <<< "${sg_json}"); do
            [[ "${plid}" =~ ^pl-[0-9a-f]+$ ]] || continue
            if entries=$(awsq ec2 get-managed-prefix-list-entries --prefix-list-id "${plid}" --query 'Entries[].Cidr' --output json 2>/dev/null); then
                pl_json+="\"${plid}\": ${entries},"
            fi
        done
        pl_json="${pl_json%,}}"
        sg_result=$(PL_JSON="${pl_json}" python3 -c "${SG_EVAL}" "${node_cidr:-}" <<< "${sg_json}" 2>&1)
    else
        sg_result="describe-security-groups failed: ${sg_json}"
    fi
    if [[ "${sg_result}" != *"988="* ]]; then
        fail "security group evaluation failed: ${sg_result}"
    else
        [[ "${sg_result}" == *"988=OK"* ]] && pass "FSx security groups allow TCP 988 from the node subnet" || fail "FSx security groups do not allow TCP 988 (${sg_result})"
        [[ "${sg_result}" == *"1018-1023=OK"* ]] && pass "FSx security groups allow TCP 1018-1023 from the node subnet" || fail "FSx security groups do not allow TCP 1018-1023 (${sg_result})"
        [[ "${sg_result}" == *"via_sg=1"* ]] && info "some rules use a source security group; membership of the node was not resolved"
        cidr_src=$(sed -E 's/.*cidr_src=([^ ]*).*/\1/' <<< "${sg_result}")
        if [[ "${cidr_src}" == none ]]; then
            pass "FSx security group rules for the Lustre ports (and all-traffic rules) only use security group IDs as sources"
        else
            fail "FSx security group rules for the Lustre ports or all traffic use address ranges or prefix lists as sources: ${cidr_src}; use the client security group ID instead (references/fsx.md)"
        fi
        if [[ "${sg_result}" == *"wide=none"* ]]; then
            pass "no FSx security group rule opens the Lustre ports (or all traffic) beyond private networks"
        else
            fail "FSx security group rules open the Lustre ports or all traffic to public or any source: ${sg_result##*wide=}; use a security group ID as the source (references/fsx.md)"
        fi
    fi
    if [[ ${sg_rc} -eq 0 ]]; then
        client_json='{"SecurityGroups": []}'
        if [[ -n "${FSX_CLIENT_SG}" ]]; then
            client_json=$(awsq ec2 describe-security-groups --group-ids "${FSX_CLIENT_SG}" --output json 2>/dev/null) || client_json='{"SecurityGroups": []}'
        fi
        cl=$(python3 -c "${CLIENT_EVAL}" "${sg_json}" "${FSX_CLIENT_SG}" "${client_json}" 2>&1)
        if [[ "${cl}" == *"fsx_default=none"* ]]; then
            pass "the FSx uses dedicated security groups, not the VPC default group"
        else
            fail "the FSx uses the VPC default security group ($(sed -E 's/.*fsx_default=([^ ]*).*/\1/' <<< "${cl}")); give it a dedicated group (references/fsx.md, \"现有 FSx 用的是默认安全组\")"
        fi
        if [[ -z "${FSX_CLIENT_SG}" ]]; then
            info "FSX_CLIENT_SG not set: the client security group was not checked (required before make-cluster-config.py)"
        elif [[ "${cl}" == *"client=missing"* ]]; then
            fail "FSX_CLIENT_SG=${FSX_CLIENT_SG} not found"
        else
            [[ "${cl}" == *"client_default=0"* ]] && pass "FSX_CLIENT_SG is a dedicated group, not the VPC default group" ||
                fail "FSX_CLIENT_SG is the VPC default security group; create a dedicated client group (references/fsx.md)"
            [[ "${cl}" == *"client_vpc=${fsx_vpc} "* ]] && pass "FSX_CLIENT_SG is in the FSx VPC" ||
                fail "FSX_CLIENT_SG is not in the FSx VPC ${fsx_vpc}"
            missing=$(sed -E 's/.*client_missing=([^ ]*).*/\1/' <<< "${cl}")
            [[ "${missing}" == none ]] && pass "FSx and FSX_CLIENT_SG rules allow TCP 988 and 1018-1023 both ways" ||
                fail "security group rules missing for FSX_CLIENT_SG: ${missing} (references/fsx.md)"
            cidrs=$(sed -E 's/.*client_cidr_sources=([^ ]*).*/\1/' <<< "${cl}")
            [[ "${cidrs}" == none ]] && pass "FSX_CLIENT_SG accepts traffic only from security groups" ||
                fail "FSX_CLIENT_SG accepts inbound traffic from address ranges or prefix lists (${cidrs}); every cluster node inherits that. Its inbound sources must be security group IDs only (put SSH and other access in a separate group, references/fsx.md)"
        fi
    fi
fi

fi  # aws_ok

echo "=== Mounted file system ==="
if findmnt -t lustre /fsx >/dev/null 2>&1; then
    pass "/fsx is mounted as Lustre"
    src=$(findmnt -n -o SOURCE /fsx)
    if [[ -z "${mount_name}" ]]; then
        info "MountName unknown (FSx API unavailable); skipped the check that /fsx belongs to the given FSX_ID"
    elif [[ "${src}" == *"/${mount_name}" ]]; then
        pass "the mount at /fsx belongs to ${FSX_ID} (MountName matches)"
    else
        fail "the mount at /fsx does not match MountName of ${FSX_ID}"
    fi
    if command -v lfs >/dev/null 2>&1; then
        lfs df -h /fsx
    else
        warn "lfs not found; skipping lfs df -h"
    fi
    read -r size_b used_b avail_b < <(df -B1 --output=size,used,avail /fsx | tail -n1)
    free_gb=$((avail_b / 1073741824))
    info "df: size=$((size_b / 1073741824)) GiB used=$((used_b / 1073741824)) GiB free=${free_gb} GiB"
    (( free_gb >= MIN_FREE_GB )) && pass "free space ${free_gb} GiB >= MIN_FREE_GB=${MIN_FREE_GB}" || fail "free space ${free_gb} GiB < MIN_FREE_GB=${MIN_FREE_GB}"
    entries=$(find /fsx -mindepth 1 -maxdepth 1 ! -name lost+found 2>/dev/null | wc -l | tr -d ' ')
    if [[ "${entries}" == 0 ]]; then
        info "FSx is empty (0 entries besides lost+found, used $((used_b / 1048576)) MiB)"
    else
        info "FSx is not empty: ${entries} top-level entries besides lost+found, used $((used_b / 1073741824)) GiB"
    fi
    if grep -qs -- "-wrf-${WRF_VERSION}\$" /fsx/aarch64/.world; then
        warn "WRF ${WRF_VERSION} is already installed under /fsx/aarch64 ($(grep -- "-wrf-${WRF_VERSION}\$" /fsx/aarch64/.world | tr '\n' ' ')); verify it instead of rebuilding"
    else
        pass "WRF ${WRF_VERSION} is not installed under /fsx/aarch64 yet"
    fi
else
    info "/fsx is not mounted on this host; capacity, emptiness and existing-stack checks skipped. Mount FSx and rerun on the node."
fi

echo "=== SUMMARY ==="
echo "PASSED=${passes} WARNINGS=${warnings} FAILURES=${failures}"
(( failures == 0 ))
