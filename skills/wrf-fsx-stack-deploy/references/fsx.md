# FSx for Lustre 处理

## 安全组
FSx 和它的客户端（编译机、所有集群节点）各用一个**专用**安全组，不要用 VPC 默认安全组：默认安全组往往带着别的规则，所有成员都会继承。规则按 AWS 文档 "File system access control with Amazon VPC"：

| 安全组 | 挂在哪 | 入站规则 | 出站 |
|--|--|--|--|
| `wrf-fsx-sg` | FSx 的网卡 | TCP 988、1018–1023，来源：它自己、`wrf-fsx-client-sg` | 默认（全部放行） |
| `wrf-fsx-client-sg` | 编译机、集群节点（`make-cluster-config.py --fsx-client-sg`） | TCP 988、1018–1023，来源：它自己、`wrf-fsx-sg` | 默认（全部放行） |

来源只填安全组 ID，不填 CIDR 或前缀列表。新建安全组前先问用户。

```bash
VPC=<FSx 所在的 VPC>
FSX_SG=$(aws ec2 create-security-group --vpc-id "$VPC" --group-name wrf-fsx-sg \
  --description "FSx for Lustre holding the WRF stack" --query GroupId --output text)
CLIENT_SG=$(aws ec2 create-security-group --vpc-id "$VPC" --group-name wrf-fsx-client-sg \
  --description "Clients of the WRF FSx for Lustre (build and cluster nodes)" --query GroupId --output text)
for p in 988 1018-1023; do
  lo=${p%-*}; hi=${p#*-}
  aws ec2 authorize-security-group-ingress --group-id "$FSX_SG" \
    --ip-permissions "IpProtocol=tcp,FromPort=$lo,ToPort=$hi,UserIdGroupPairs=[{GroupId=$FSX_SG},{GroupId=$CLIENT_SG}]"
  aws ec2 authorize-security-group-ingress --group-id "$CLIENT_SG" \
    --ip-permissions "IpProtocol=tcp,FromPort=$lo,ToPort=$hi,UserIdGroupPairs=[{GroupId=$CLIENT_SG},{GroupId=$FSX_SG}]"
done
```

检查（`FSX_ID`、`SUBNET_ID`、`AWS_REGION` 必填，`AWS_PROFILE` 可选）：
```bash
FSX_ID=<fs-id> SUBNET_ID=<节点子网> AWS_REGION=<region> AWS_PROFILE=<profile> FSX_CLIENT_SG=$CLIENT_SG scripts/fsx-precheck.sh
```
安全组相关的项目全部 PASS。FSx 组覆盖 Lustre 端口（或全部端口）的规则、以及客户端组的入站规则，只要来源里有 CIDR（含私有网段、IPv6）或前缀列表，都判 FAIL：改成安全组 ID。

## 现有 FSx 用的是默认安全组
`fsx-precheck.sh` 报 `the FSx uses the VPC default security group` 时，按下面的顺序迁移，不用重建 FSx。每一步改安全组前都先问用户。

1. 按上一节建好 `wrf-fsx-sg` 和 `wrf-fsx-client-sg`。
2. 查 FSx 的网卡和当前安全组：
   ```bash
   aws fsx describe-file-systems --file-system-ids <fs-id> --query 'FileSystems[0].NetworkInterfaceIds'
   aws ec2 describe-network-interfaces --network-interface-ids <eni> ... --query 'NetworkInterfaces[].[NetworkInterfaceId,Groups[].GroupId]'
   ```
3. 先**加上** `wrf-fsx-sg`，保留原来的组，正在挂载的客户端不受影响（`--groups` 会替换整个列表，所以把原来的组也写上）：
   ```bash
   aws ec2 modify-network-interface-attribute --network-interface-id <eni> --groups "$FSX_SG" <原来的组>
   ```
   每块网卡都要改。AWS 文档允许这样更换 FSx 网卡的安全组；网卡的其他属性不要改，也不要删除网卡。
4. 让客户端改用 `wrf-fsx-client-sg`：独立编译机给实例加上这个组；集群用 `--fsx-client-sg $CLIENT_SG` 重新生成配置并新建（已有集群上改 `AdditionalSecurityGroups` 需要停掉计算队列，直接新建更简单）。
5. 确认用新安全组的客户端能挂载 FSx、`wrf_verify.sh` 通过之后，从网卡上**去掉**默认安全组：
   ```bash
   aws ec2 modify-network-interface-attribute --network-interface-id <eni> --groups "$FSX_SG"
   ```
   去掉之前，确认已经没有只靠默认安全组访问 FSx 的客户端，否则它们会断开。
6. 重跑 `FSX_ID=<fs-id> SUBNET_ID=<节点子网> AWS_REGION=<region> FSX_CLIENT_SG=$CLIENT_SG scripts/fsx-precheck.sh`。

## 挂载
```bash
sudo mount -t lustre -o noatime,flock,nosuid,nodev "${FSX_DNS}@tcp:/${FSX_MOUNTNAME}" /fsx
```
独立节点用 `sudo scripts/node-bootstrap.sh --fsx-dns <dns> --mountname <name>` 挂载并写入 fstab（`_netdev,noatime,flock,nosuid,nodev`），否则重启后不会自动挂载。
`nosuid,nodev`：栈里没有 setuid 程序和设备文件，共享文件系统上也不该有，这两个选项让其他用户放到 FSx 上的这类文件不起作用。
集群节点由 ParallelCluster 的 SharedStorage（`FsxLustreSettings.FileSystemId`）挂载，ParallelCluster 3 不支持自定义挂载选项，不要再写 fstab。`node-bootstrap.sh` 发现 `/fsx` 已挂载但缺 `nosuid` 或 `nodev` 时，执行 `mount -o remount,nosuid,nodev /fsx`；重新挂载失败或之后仍缺这两个选项时脚本失败退出，节点不会带着可用 setuid 的 `/fsx` 加入集群（AL2023 + Lustre 2.15 的头节点和计算节点上实测重新挂载成功）。**重新挂载只对本次开机有效**，ParallelCluster 写的 fstab 不变；重启过的节点用 `findmnt -n -o OPTIONS /fsx` 核对，缺少时以 root 重新运行 `node-bootstrap.sh`。

`PREFIX` 不要直接用 1777 的 `/fsx`：PREFIX 本身必须属于 root、不能被组或其他用户写，没有粘滞位例外。用专用目录，例如 `PREFIX=/fsx/wrf-stack/4.6.0`（由 `build-wrf-stack.sh` 以 root 创建）。

## 分支一：新建
1. 先告诉用户持续费用（容量 × 吞吐档位），等用户确认。
2. 按上文建好 `wrf-fsx-sg` 和 `wrf-fsx-client-sg`。
3. 创建参数：Persistent 2、SSD、`FileSystemTypeVersion=2.15`、LZ4，子网为 `$SUBNET_ID`，安全组只用 `wrf-fsx-sg`（`--security-group-ids "$FSX_SG"`）。
4. 等状态变为 AVAILABLE，再运行 `FSX_ID=<fs-id> SUBNET_ID=<节点子网> AWS_REGION=<region> FSX_CLIENT_SG=$CLIENT_SG scripts/fsx-precheck.sh`，全部 PASS 后继续。

## 分支二：复用
1. 运行 `FSX_ID=<fs-id> SUBNET_ID=<节点子网> AWS_REGION=<region> FSX_CLIENT_SG=<客户端安全组> scripts/fsx-precheck.sh`。版本不是 2.15，或者与子网不在同一 VPC 或 AZ 时，不要复用。FSx 用的是默认安全组时，先按"现有 FSx 用的是默认安全组"迁移。
2. 如果 `/fsx/aarch64/.world` 里已有同版本 WRF（`fsx-precheck.sh` 会给 WARN），先问用户选哪种做法：
   - 直接验收（SKILL.md 第 6 步）
   - 换一个版本目录
   - 确认覆盖

## 分支三：服务端 2.10，与 2.15 客户端不兼容
先用 `fsx-precheck.sh` 判断 FSx 是否为空：除 lost+found 外没有任何条目，且已用空间约为 0。

**为空**
- 逐个确认 ID，并列出不能动的资源。
- 删除后按 2.15 重建。
- 不要反复原地升级。挂载失败后，内核里残留的客户端连接会导致升级失败。

**有数据**：不要删除。推荐做法：
1. 新建一个 2.15 的 FSx。
2. 迁移数据，二选一：在同时挂载两个 FSx 的节点上用 `rsync -aHAX` 复制；或通过已关联的 S3 数据仓库先导出、再导入。
3. 校验文件数和字节数一致，且 `rsync -aHnc` 的差异为 0。
4. 用户确认后再删旧 FSx。

如果用户坚持原地升级：
1. 先备份到 S3。
2. 在所有客户端上 `umount`，再卸载 lustre 和 lnet 内核模块，或者直接停掉实例。
3. 确认已经没有客户端连接后，执行 `aws fsx update-file-system --file-system-type-version 2.15`。
