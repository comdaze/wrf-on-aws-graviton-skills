# 网络

## 子网
| 节点 | 子网 | 要求 |
|--|--|--|
| 头节点 | 公有或私有 | 能访问互联网或所需的 VPC 终端节点；用 Session Manager 时不需要公网 IP |
| 计算节点 | 私有 | 和 FSx 同一个可用区；默认路由指向 NAT，或配齐 VPC 终端节点 |

- 一个 EFA 队列的所有节点必须在同一个子网，并开启 placement group（生成脚本已处理）。
- 没有 NAT 的私有子网，要按 ParallelCluster 官方文档中"无互联网访问的子网"一节配齐终端节点（EC2、CloudFormation、S3、DynamoDB、Logs、STS、SSM 等），部署前对照所用版本的文档核对清单。
- 读 S3 源码缓存和算例数据走 S3 网关终端节点，不经 NAT，也不产生 NAT 流量费。

检查子网路由：
```bash
aws ec2 describe-route-tables --filters Name=association.subnet-id,Values=<subnet> \
  --query 'RouteTables[].Routes[?DestinationCidrBlock==`0.0.0.0/0`]'
aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values=<vpc> --query 'VpcEndpoints[].ServiceName'
```
子网没有显式关联路由表时，用的是 VPC 的主路由表。

## FSx 安全组
ParallelCluster 给头节点和计算节点各建一个安全组。FSx 的安全组必须放通这些节点的 TCP 988 和 1018–1023，否则挂载失败，创建集群时的 FSx 网络校验也会报错。

两种做法：
1. 推荐：准备一个"FSx 客户端"安全组，FSx 安全组的入站规则允许它（TCP 988、1018–1023）。生成配置时用 `--fsx-client-sg` 加到所有节点上，不用改 FSx 安全组。如果 FSx 安全组有自引用规则，直接用 FSx 安全组本身作为客户端安全组即可。
2. 在 FSx 安全组里加入站规则，来源填集群创建后的头节点和计算节点安全组。要在集群建好后再改，改安全组前先问用户。

## EFA
- EFA 流量要求节点之间所有流量互通。ParallelCluster 自动建的计算节点安全组带自引用规则，满足要求；自带安全组时要加"本安全组所有流量"的入站和出站规则。
- c8g.16xlarge 不支持 EFA；c8g.24xlarge、c8g.48xlarge 支持。

## 中国区
- 分区 aws-cn，ARN 前缀 `arn:aws-cn:`，S3 端点 `*.amazonaws.com.cn`，EC2 服务主体 `ec2.amazonaws.com.cn`。
- ParallelCluster 的 CLI 和集群在 cn-north-1、cn-northwest-1 都可用，模板和资源从中国区的 S3 下载。
- pip 从 PyPI 下载可能较慢，可以在本机或海外机器上运行 pcluster CLI（只需要能访问目标区域的 API）。
- c8g.16xlarge、c8g.24xlarge、c8g.48xlarge 在宁夏的 1a、1b、1c 和北京的 1a、1b、1d 都有供货（2026-11 查询），c8gn 很少。部署前用 `aws ec2 describe-instance-type-offerings --location-type availability-zone` 核对计算子网所在的可用区。
