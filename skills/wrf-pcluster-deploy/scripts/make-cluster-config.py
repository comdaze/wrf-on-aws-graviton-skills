#!/usr/bin/env python3
"""Write an AWS ParallelCluster 3 configuration for a WRF cluster on Graviton4 with the WRF
stack shared from an existing FSx for Lustre file system mounted at /fsx.

Queues follow the workload the user chose:
  --queue small        c8g.16xlarge, no EFA (single-node jobs, many small independent runs)
  --queue large        c8g.48xlarge, EFA + placement group (multi-node, large domains)
  --queue large24      c8g.24xlarge, EFA + placement group
  --queue NAME:TYPE[:efa][:max=N][:min=N]   any other c8g queue
EFA is only accepted on instance types that support it (c8g.16xlarge does not).

Example:
  make-cluster-config.py --region cn-northwest-1 --head-subnet subnet-pub --compute-subnet subnet-priv \\
    --fsx-id fs-0123 --fsx-client-sg sg-0123 --bootstrap-s3 s3://my-bucket/wrf/node-bootstrap.sh \\
    --src-s3 s3://my-bucket/hpc-src --queue small:max=8 --queue large:max=4 > cluster.yaml
Then validate without creating anything:
  pcluster create-cluster --cluster-name wrf --cluster-configuration cluster.yaml --dryrun true --region <region>
"""
import argparse
import re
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
    m = re.fullmatch(r"s3://([a-z0-9.-]{3,63})(?:/(.*))?", uri or "")
    if not m:
        sys.exit(f"not an s3:// URI: {uri!r}")
    return m.group(1), (m.group(2) or "").strip("/")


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
        return s if re.fullmatch(r"[A-Za-z0-9_./:*@-]+", s) and not s.startswith(("-", "*")) else '"' + s.replace('"', '\\"') + '"'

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
                    help="security group the FSx security group accepts on 988 and 1018-1023; added to all nodes")
    ap.add_argument("--bootstrap-s3", required=True, help="s3:// URI of node-bootstrap.sh")
    ap.add_argument("--src-s3", help="s3:// source cache prefix the build nodes read (HPC_SRC_S3)")
    ap.add_argument("--data-s3", help="s3:// prefix with staged WRF input data the nodes read (wrf-run skill)")
    ap.add_argument("--queue", action="append", required=True, help="small | large | large24 | NAME:TYPE[:efa][:max=N]")
    ap.add_argument("--head-type", default="c8g.2xlarge")
    ap.add_argument("--key-name", help="EC2 key pair; omit to use Session Manager only")
    ap.add_argument("--allowed-ssh-cidr", help="CIDR or prefix list allowed to reach SSH on the head node; "
                    "ParallelCluster opens port 22 to 0.0.0.0/0 when this is not set, even without a key pair")
    ap.add_argument("--stack-prefix", default="/fsx", help="prefix of the WRF stack on FSx (default /fsx)")
    ap.add_argument("--stack-unlimited", action="store_true", help="stack built with HPC_OPT_PROFILE=fast")
    ap.add_argument("--head-root-gb", type=int, default=100)
    ap.add_argument("--compute-root-gb", type=int, default=100)
    ap.add_argument("--scaledown-minutes", type=int, default=10)
    a = ap.parse_args()

    partition = "aws-cn" if a.region.startswith("cn-") else "aws"
    if a.head_type not in C8G:
        sys.exit(f"--head-type {a.head_type}: the head node must be arm64 like the compute nodes (a c8g type)")
    if not a.stack_prefix.startswith("/fsx"):
        sys.exit("--stack-prefix must be on the FSx mount /fsx")
    if not a.allowed_ssh_cidr:
        print("WARNING: no --allowed-ssh-cidr: the head node security group will allow SSH from 0.0.0.0/0; "
              "pass the VPC CIDR or an admin prefix list", file=sys.stderr)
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
    ssm = {"Policy": f"arn:{partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"}
    args = ["--prefix", a.stack_prefix] + (["--stack-unlimited"] if a.stack_unlimited else [])
    action = {"OnNodeConfigured": {"Script": a.bootstrap_s3, "Args": args}}

    head = {
        "InstanceType": a.head_type,
        "Networking": {"SubnetId": a.head_subnet},
        "LocalStorage": {"RootVolume": {"Size": a.head_root_gb, "Encrypted": True, "VolumeType": "gp3"}},
        "Imds": {"Secured": True},
        "Iam": {"AdditionalIamPolicies": [ssm], "S3Access": s3_access},
        "CustomActions": action,
    }
    if a.fsx_client_sg:
        head["Networking"]["AdditionalSecurityGroups"] = a.fsx_client_sg
    if a.key_name or a.allowed_ssh_cidr:
        head["Ssh"] = {}
        if a.key_name:
            head["Ssh"]["KeyName"] = a.key_name
        if a.allowed_ssh_cidr:
            head["Ssh"]["AllowedIps"] = a.allowed_ssh_cidr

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
        "Tags": [{"Key": "workload", "Value": "wrf"}],
    }
    y = Y()
    y.lines.append("# AWS ParallelCluster 3 configuration: WRF on Graviton4 with the stack shared from FSx for Lustre")
    y.lines.append("# queues: " + ", ".join(f"{q['name']}={q['type']}{' EFA' if q['efa'] else ''} max {q['max']}" for q in queues))
    y.emit(cfg)
    sys.stdout.write("\n".join(y.lines) + "\n")


if __name__ == "__main__":
    main()
