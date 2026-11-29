# FSx for Lustre 处理

## 安全组
FSx 安全组需要放通两组来源的 TCP 988 和 TCP 1018–1023：
- FSx 自身所在的安全组
- 客户端（编译机、计算节点）的安全组

来源要填安全组 ID，不要填 0.0.0.0/0。

## 挂载
```bash
sudo mount -t lustre -o noatime,flock "${FSX_DNS}@tcp:/${FSX_MOUNTNAME}" /fsx
```
独立节点用 `sudo scripts/node-bootstrap.sh --fsx-dns <dns> --mountname <name>` 挂载并写入 fstab（`_netdev,noatime,flock`），否则重启后不会自动挂载。集群节点由 ParallelCluster 的 SharedStorage（`FsxLustreSettings.FileSystemId`）挂载，不要再写 fstab。

## 分支一：新建
1. 先告诉用户持续费用（容量 × 吞吐档位），等用户确认。
2. 创建参数：Persistent 2、SSD、`FileSystemTypeVersion=2.15`、LZ4，子网为 `$SUBNET_ID`。
3. 等状态变为 AVAILABLE，再运行 `scripts/fsx-precheck.sh`，全部 PASS 后继续。

## 分支二：复用
1. 运行 `scripts/fsx-precheck.sh`。版本不是 2.15，或者与子网不在同一 VPC 或 AZ 时，不要复用。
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
