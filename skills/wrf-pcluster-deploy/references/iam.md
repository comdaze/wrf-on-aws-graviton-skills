# 权限

## 操作者（运行 pcluster CLI 的身份）
ParallelCluster 官方文档 "AWS Identity and Access Management permissions in AWS ParallelCluster"
（https://docs.aws.amazon.com/parallelcluster/latest/ug/iam-roles-in-parallelcluster-v3.html）给出了示例策略：

| 策略 | 什么时候需要 |
|--|--|
| Base AWS ParallelCluster `pcluster` user policy | 总是需要 |
| Additional ... policy when using Amazon FSx for Lustre | 集群挂载 FSx（本方案总是需要） |
| Privileged IAM access mode | 让 ParallelCluster 自动创建头节点、计算节点和 Lambda 的 IAM 角色（默认方式） |
| Restricted IAM access mode / PermissionsBoundary mode | 客户不允许操作者创建任意 IAM 角色时；前者要提前建好角色，后者给所有创建的角色加权限边界 |

中国区把策略里的 `arn:aws:` 换成 `arn:aws-cn:`。

`wrf-fsx-stack-deploy/scripts/fsx-precheck.sh` 只读，另外需要：`fsx:DescribeFileSystems`、
`ec2:DescribeSubnets`、`ec2:DescribeNetworkInterfaces`、`ec2:DescribeSecurityGroups`、
`ec2:GetManagedPrefixListEntries`（安全组规则用了前缀列表时；`make-cluster-config.py` 的 `--allowed-ssh-cidr` 是前缀列表时也要用它读出条目）。

## 集群节点
生成的配置不使用自定义角色，由 ParallelCluster 创建，额外只加：
- `AmazonSSMManagedInstanceCore`：Session Manager 登录、SSM 运维。
- `S3Access` 只读：`node-bootstrap.sh` 这个对象，以及给定的源码缓存和算例数据前缀；给了 `--skills-s3` 时，头节点还能读 skill 包这一个对象。

## node-bootstrap.sh 的存放
节点以 root 运行 `--bootstrap-s3` 指向的脚本，ParallelCluster 的 CustomActions 不支持校验脚本内容，能改这个对象的人就能在所有节点上以 root 执行命令。所以：
- 只有管理员能写这个 S3 前缀：桶策略或 IAM 策略只给管理员 `s3:PutObject`/`s3:DeleteObject`，其他身份（包括集群节点）没有写权限。
- 桶开启版本控制，脚本被覆盖时能查到旧版本并恢复。
- 上传后记下对象的 sha256（`sha256sum node-bootstrap.sh`）和版本号（`aws s3api head-object ... --query VersionId`），写进交付记录；怀疑被改过时用 `aws s3 cp s3://<bucket>/<key> - | sha256sum` 对比。
- 节点角色对它只读：生成的配置里是 `EnableWriteAccess: false`，不要改成可写，也不要给节点挂 `AmazonS3FullAccess`。

不要给节点挂 `AmazonS3FullAccess`。节点要写 S3（例如把结果传回去）时，单独为那个前缀加 `EnableWriteAccess: true`。
