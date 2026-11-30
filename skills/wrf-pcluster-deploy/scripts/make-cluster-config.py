#!/usr/bin/env python3
"""Write an AWS ParallelCluster 3 configuration for a WRF cluster on Graviton4 with the WRF
stack shared from an existing FSx for Lustre file system mounted at /fsx.

Queues follow the workload the user chose:
  --queue small        c8g.16xlarge, no EFA (single-node jobs, many small independent runs)
  --queue large        c8g.48xlarge, EFA + placement group (multi-node, large domains)
  --queue large24      c8g.24xlarge, EFA + placement group
  --queue NAME:TYPE[:efa][:max=N][:min=N]   any other c8g queue, e.g. large:c8g.24xlarge:efa:max=2
EFA is only accepted on instance types that support it (c8g.16xlarge does not).

Example:
  make-cluster-config.py --region cn-northwest-1 --head-subnet subnet-pub --compute-subnet subnet-priv \\
    --fsx-id fs-0123 --fsx-client-sg sg-0123 --bootstrap-s3 s3://my-bucket/wrf/node-bootstrap.sh \\
    --src-s3 s3://my-bucket/hpc-src --skills-s3 s3://my-bucket/wrf/wrf-skills.tgz \\
    --allowed-ssh-cidr 10.0.0.0/16 --queue small:max=8 --queue large:max=4 > cluster.yaml
Then validate without creating anything:
  pcluster create-cluster --cluster-name wrf --cluster-configuration cluster.yaml --dryrun true --region <region>
"""
import argparse
import ipaddress
import json
import re
import subprocess
import sys

# vCPUs, EFA support (Graviton4 c8g family, cn-north-1 / cn-northwest-1 / global regions)
C8G = {
    "c8g.xlarge": (4, False), "c8g.2xlarge": (8, False), "c8g.4xlarge": (16, False),
    "c8g.8xlarge": (32, False), "c8g.12xlarge": (48, False), "c8g.16xlarge": (64, False),
    "c8g.24xlarge": (96, True), "c8g.48xlarge": (192, True), "c8g.metal-24xl": (96, True),
    "c8g.metal-48xl": (192, True),
}
PRESETS = {
    "small": ("c8g.16xlarge", False),
    "large": ("c8g.48xlarge", True),
    "large24": ("c8g.24xlarge", True),
}


def parse_queue(spec):
    parts = spec.split(":")
    name = parts[0]
    if not re.fullmatch(r"[a-z][a-z0-9-]{0,24}", name):
        sys.exit(f"queue name {name!r}: lowercase letters, digits and '-', start with a letter, at most 25 characters")
    itype, efa = PRESETS.get(name, (None, False))
    mx, mn = 4, 0
    for p in parts[1:]:
        if p == "efa":
            efa = True
        elif p == "noefa":
            efa = False
        elif p.startswith("max="):
            mx = int(p[4:])
        elif p.startswith("min="):
            mn = int(p[4:])
        elif p in C8G:
            itype = p
        else:
            sys.exit(f"queue {spec!r}: unknown field {p!r}")
    if itype is None:
        sys.exit(f"queue {spec!r}: give an instance type, e.g. {name}:c8g.24xlarge:efa")
    if itype not in C8G:
        sys.exit(f"queue {spec!r}: {itype} is not a Graviton4 c8g type this skill supports")
    if efa and not C8G[itype][1]:
        sys.exit(f"queue {spec!r}: {itype} does not support EFA; use c8g.24xlarge or c8g.48xlarge for EFA")
    if not (0 <= mn <= mx and mx >= 1):
        sys.exit(f"queue {spec!r}: need 0 <= min <= max and max >= 1")
    return {"name": name, "type": itype, "efa": efa, "max": mx, "min": mn}


def s3_split(uri):
    m = re.fullmatch(r"s3://([a-z0-9][a-z0-9.-]{1,61}[a-z0-9])(?:/([A-Za-z0-9!_.*'()/-]*))?", uri or "")
    if not m:
        sys.exit(f"not an s3:// URI (bucket and key with letters, digits and !_.*'()/- only): {uri!r}")
    return m.group(1), (m.group(2) or "").strip("/")


def check(value, pattern, what):
    """Every value that reaches the YAML must have the expected format."""
    if value is not None and not re.fullmatch(pattern, value):
        sys.exit(f"{what}: unexpected value {value!r}")
    return value


def ssh_source(value, region, allow_anywhere=False):
    """--allowed-ssh-cidr: an IPv4/IPv6 CIDR or a managed prefix list ID. A /0 (0.0.0.0/0, ::/0)
    is refused unless allow_anywhere (--allow-ssh-from-anywhere) is given."""
    if re.fullmatch(r"pl-[0-9a-f]{8,17}", value):
        # a managed prefix list may itself hold 0.0.0.0/0: read its entries (aws CLI, read-only
        # ec2:GetManagedPrefixListEntries) and apply the same rule; refuse when they cannot be read
        try:
            out = subprocess.run(
                ["aws", "ec2", "get-managed-prefix-list-entries", "--prefix-list-id", value,
                 "--region", region, "--query", "Entries[].Cidr", "--output", "json"],
                stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120, check=True).stdout
            cidrs = json.loads(out) or []
        except (OSError, subprocess.SubprocessError, ValueError) as e:
            detail = getattr(e, "stderr", "") or str(e)
            sys.exit(f"--allowed-ssh-cidr {value}: cannot read the entries of the prefix list with the aws CLI "
                     f"({detail.strip()[:200]}); give a CIDR instead, or run where the CLI can call "
                     "ec2:GetManagedPrefixListEntries")
        anywhere = [c for c in cidrs if ipaddress.ip_network(c, strict=False).prefixlen == 0]
        if anywhere:
            if not allow_anywhere:
                sys.exit(f"--allowed-ssh-cidr {value}: the prefix list holds {', '.join(anywhere)}, which would open SSH "
                         "on the head node to the whole internet; use another list or a CIDR, or add "
                         "--allow-ssh-from-anywhere if that is intended")
            print(f"WARNING: --allowed-ssh-cidr {value} holds {', '.join(anywhere)} and opens SSH on the head node to "
                  "the whole internet (--allow-ssh-from-anywhere)", file=sys.stderr)
        return value
    try:
        net = ipaddress.ip_network(value, strict=True)
    except ValueError:
        sys.exit(f"--allowed-ssh-cidr: not a CIDR (e.g. 10.0.0.0/16) or prefix list ID (pl-...): {value!r}")
    if net.prefixlen == 0:
        if not allow_anywhere:
            sys.exit(f"--allowed-ssh-cidr {value} would open SSH on the head node to the whole internet; give the "
                     "VPC CIDR, an admin network or a prefix list, or add --allow-ssh-from-anywhere if that is intended")
        print(f"WARNING: --allowed-ssh-cidr {value} opens SSH on the head node to the whole internet "
              "(--allow-ssh-from-anywhere)", file=sys.stderr)
    return str(net)


class Y:
    """Tiny YAML emitter for nested dicts/lists of scalars."""
    def __init__(self):
        self.lines = []

    @staticmethod
    def scalar(v):
        if isinstance(v, bool):
            return "true" if v else "false"
        if isinstance(v, int):
            return str(v)
        s = str(v)
        if any(ord(c) < 0x20 or ord(c) == 0x7f for c in s):
            sys.exit(f"control character in value {s!r}")
        if re.fullmatch(r"[A-Za-z0-9_./:@-]+", s) and not s.startswith(("-", "*")):
            return s
        return json.dumps(s)   # a JSON string is a valid YAML double-quoted scalar, fully escaped

    def emit(self, obj, ind=0):
        pad = "  " * ind
        if isinstance(obj, dict):
            for k, v in obj.items():
                if isinstance(v, (dict, list)) and v:
                    self.lines.append(f"{pad}{k}:")
                    self.emit(v, ind + 1)
                else:
                    self.lines.append(f"{pad}{k}: {self.scalar(v)}")
        else:
            for item in obj:
                if isinstance(item, dict):
                    first = True
                    for k, v in item.items():
                        lead = f"{pad}- " if first else f"{pad}  "
                        first = False
                        if isinstance(v, (dict, list)) and v:
                            self.lines.append(f"{lead}{k}:")
                            self.emit(v, ind + 2)
                        else:
                            self.lines.append(f"{lead}{k}: {self.scalar(v)}")
                else:
                    self.lines.append(f"{pad}- {self.scalar(item)}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--region", required=True)
    ap.add_argument("--head-subnet", required=True, help="head node subnet (public, or private with NAT/endpoints)")
    ap.add_argument("--compute-subnet", required=True, help="compute subnet, same AZ as the FSx file system")
    ap.add_argument("--fsx-id", required=True, help="existing FSx for Lustre 2.15 file system")
    ap.add_argument("--fsx-client-sg", action="append", default=[],
                    help="dedicated FSx client security group (wrf-fsx-client-sg) that the FSx security group "
                    "accepts on 988 and 1018-1023; added to all nodes. Not the VPC default group: every node would "
                    "inherit its rules. Check it first with FSX_ID=<fs-id> SUBNET_ID=<subnet> AWS_REGION=<region> "
                    "FSX_CLIENT_SG=<sg> fsx-precheck.sh")
    ap.add_argument("--bootstrap-s3", required=True, help="s3:// URI of node-bootstrap.sh")
    ap.add_argument("--src-s3", help="s3:// source cache prefix the build nodes read (HPC_SRC_S3)")
    ap.add_argument("--data-s3", help="s3:// prefix with staged WRF input data the nodes read (wrf-run skill)")
    ap.add_argument("--skills-s3", help="s3:// URI of the skills archive made by package-skills.sh, e.g. "
                    "s3://<bucket>/<prefix>/wrf-skills.tgz; the head node gets read-only access to this object only")
    ap.add_argument("--queue", action="append", required=True, help="small | large | large24 | NAME:TYPE[:efa][:max=N]")
    ap.add_argument("--head-type", default="c8g.2xlarge")
    ap.add_argument("--key-name", help="EC2 key pair; omit to use Session Manager only")
    ap.add_argument("--allowed-ssh-cidr", required=True,
                    help="CIDR or managed prefix list (pl-...) allowed to reach SSH on the head node, e.g. the VPC "
                    "CIDR or an admin network. Required: ParallelCluster opens port 22 to 0.0.0.0/0 otherwise, even "
                    "without a key pair. 0.0.0.0/0 and ::/0 are refused unless --allow-ssh-from-anywhere is given; "
                    "the entries of a prefix list are read with the aws CLI (ec2:GetManagedPrefixListEntries) and "
                    "checked the same way")
    ap.add_argument("--allow-ssh-from-anywhere", action="store_true",
                    help="accept a /0 --allowed-ssh-cidr, or a prefix list holding one (SSH open to the internet); a "
                    "warning is still printed")
    ap.add_argument("--require-stack", action="store_true",
                    help="nodes fail to start when the WRF stack under --stack-prefix does not load (use once "
                    "the stack is built; by default a missing stack is only a warning, so the cluster can be "
                    "created before the stack)")
    ap.add_argument("--log-retention-days", type=int, default=180,
                    help="CloudWatch Logs retention of the cluster logs (default 180)")
    ap.add_argument("--stack-prefix", default="/fsx", help="prefix of the WRF stack on FSx (default /fsx)")
    ap.add_argument("--stack-unlimited", action="store_true", help="stack built with HPC_OPT_PROFILE=fast")
    ap.add_argument("--head-root-gb", type=int, default=100)
    ap.add_argument("--compute-root-gb", type=int, default=100)
    ap.add_argument("--scaledown-minutes", type=int, default=10)
    a = ap.parse_args()

    check(a.region, r"[a-z]{2}(-gov)?-[a-z]+-[0-9]", "--region")
    partition = "aws-cn" if a.region.startswith("cn-") else "aws"
    check(a.head_subnet, r"subnet-[0-9a-f]{8,17}", "--head-subnet")
    check(a.compute_subnet, r"subnet-[0-9a-f]{8,17}", "--compute-subnet")
    check(a.fsx_id, r"fs-[0-9a-f]{8,17}", "--fsx-id")
    for sg in a.fsx_client_sg:
        check(sg, r"sg-[0-9a-f]{8,17}", "--fsx-client-sg")
    check(a.key_name, r"[A-Za-z0-9._-]{1,255}", "--key-name")
    check(a.stack_prefix, r"/fsx(/[A-Za-z0-9._-]+)*", "--stack-prefix (a path on the FSx mount /fsx)")
    ssh_cidr = ssh_source(a.allowed_ssh_cidr, a.region, a.allow_ssh_from_anywhere)
    if a.log_retention_days not in (1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1827, 3653):
        sys.exit("--log-retention-days: one of 1 3 5 7 14 30 60 90 120 150 180 365 400 545 731 1827 3653")
    if a.head_type not in C8G:
        sys.exit(f"--head-type {a.head_type}: the head node must be arm64 like the compute nodes (a c8g type)")
    queues = [parse_queue(q) for q in a.queue]
    if len({q["name"] for q in queues}) != len(queues):
        sys.exit("queue names must be unique")
    bb, bk = s3_split(a.bootstrap_s3)
    if not bk:
        sys.exit("--bootstrap-s3 must name the script object, e.g. s3://bucket/prefix/node-bootstrap.sh")

    s3_access = [{"BucketName": bb, "KeyName": bk, "EnableWriteAccess": False}]
    for uri in filter(None, (a.src_s3, a.data_s3)):
        sb, sk = s3_split(uri)
        s3_access.append({"BucketName": sb, "KeyName": (sk + "/*") if sk else "*", "EnableWriteAccess": False})
    head_s3_access = list(s3_access)
    if a.skills_s3:
        kb, kk = s3_split(a.skills_s3)
        if not kk or kk.endswith("/") or a.skills_s3.endswith("/"):
            sys.exit("--skills-s3 must name the archive object, e.g. s3://<bucket>/<prefix>/wrf-skills.tgz")
        head_s3_access.append({"BucketName": kb, "KeyName": kk, "EnableWriteAccess": False})
    ssm = {"Policy": f"arn:{partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"}
    args = (["--prefix", a.stack_prefix] + (["--stack-unlimited"] if a.stack_unlimited else [])
            + (["--require-stack"] if a.require_stack else []))
    action = {"OnNodeConfigured": {"Script": a.bootstrap_s3, "Args": args}}

    head = {
        "InstanceType": a.head_type,
        "Networking": {"SubnetId": a.head_subnet},
        "LocalStorage": {"RootVolume": {"Size": a.head_root_gb, "Encrypted": True, "VolumeType": "gp3"}},
        "Imds": {"Secured": True},
        "Iam": {"AdditionalIamPolicies": [ssm], "S3Access": head_s3_access},
        "CustomActions": action,
    }
    if a.fsx_client_sg:
        head["Networking"]["AdditionalSecurityGroups"] = a.fsx_client_sg
    head["Ssh"] = {"AllowedIps": ssh_cidr}
    if a.key_name:
        head["Ssh"]["KeyName"] = a.key_name

    slurm_queues = []
    for q in queues:
        net = {"SubnetIds": [a.compute_subnet], "PlacementGroup": {"Enabled": q["efa"]}}
        if a.fsx_client_sg:
            net["AdditionalSecurityGroups"] = a.fsx_client_sg
        cr = {"Name": q["type"].replace(".", "-"), "Instances": [{"InstanceType": q["type"]}],
              "MinCount": q["min"], "MaxCount": q["max"]}
        if q["efa"]:
            cr["Efa"] = {"Enabled": True}
        slurm_queues.append({
            "Name": q["name"],
            "CapacityType": "ONDEMAND",
            "Networking": net,
            "ComputeResources": [cr],
            "ComputeSettings": {"LocalStorage": {"RootVolume": {"Size": a.compute_root_gb, "Encrypted": True, "VolumeType": "gp3"}}},
            "Iam": {"AdditionalIamPolicies": [ssm], "S3Access": s3_access},
            "CustomActions": action,
        })

    cfg = {
        "Region": a.region,
        "Image": {"Os": "alinux2023"},
        # IMDSv2 only on every node (the ParallelCluster default since 3.7, stated explicitly)
        "Imds": {"ImdsSupport": "v2.0"},
        "HeadNode": head,
        "Scheduling": {
            "Scheduler": "slurm",
            "SlurmSettings": {"ScaledownIdletime": a.scaledown_minutes, "QueueUpdateStrategy": "DRAIN"},
            "SlurmQueues": slurm_queues,
        },
        "SharedStorage": [{
            "MountDir": "/fsx",
            "Name": "fsx",
            "StorageType": "FsxLustre",
            "FsxLustreSettings": {"FileSystemId": a.fsx_id},
        }],
        # cluster logs (slurmctld, cfn-init, node bootstrap output, ...) go to CloudWatch Logs
        "Monitoring": {"Logs": {"CloudWatch": {"Enabled": True, "RetentionInDays": a.log_retention_days,
                                               "DeletionPolicy": "Retain"}}},
        "Tags": [{"Key": "workload", "Value": "wrf"}],
    }
    y = Y()
    y.lines.append("# AWS ParallelCluster 3 configuration: WRF on Graviton4 with the stack shared from FSx for Lustre")
    y.lines.append("# queues: " + ", ".join(f"{q['name']}={q['type']}{' EFA' if q['efa'] else ''} max {q['max']}" for q in queues))
    y.emit(cfg)
    sys.stdout.write("\n".join(y.lines) + "\n")


if __name__ == "__main__":
    main()
