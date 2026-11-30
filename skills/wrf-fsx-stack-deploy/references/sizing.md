# 选型参考

## 机型（Graviton4）
| 业务类型 | 队列机型 | EFA |
|--|--|--|
| 单节点作业、多个独立小作业（集合预报、小区域） | c8g.16xlarge（64 核，128 GiB） | 不支持 |
| 多节点大区域、高分辨率 | c8g.24xlarge（96 核）或 c8g.48xlarge（192 核），开 placement group | 支持 |

- 三种机型都是 Graviton4，用 `HPC_CPU_TARGET=neoverse-v2` 编一套栈就能都跑。混入 Graviton3（c7g）时改用 `neoverse-v1`。
- Open MPI 链接 `/opt/amazon/efa` 的 libfabric：有 EFA 的节点走 EFA，没有的走 TCP 和共享内存。
- c8gn 在宁夏、北京的库存很少，暂不考虑。各区域、可用区的供货用 `aws ec2 describe-instance-type-offerings` 查。
- 头节点与计算节点必须同为 arm64，用 c8g.xlarge 或 c8g.2xlarge 即可。

## 操作系统
- Amazon Linux 2023（ParallelCluster 官方 AMI）。AL2 已于 2026-06-30 停止支持。
- AL2 上编译的程序不能拷到 AL2023 上用，glibc 和 libgfortran 不同。

## FSx for Lustre
| 项 | 建议 | 建好后能否修改 |
|--|--|--|
| 部署类型 | Persistent 2，SSD | 不能 |
| Lustre 版本 | 2.15 | 2.10 可升级，但见 fsx.md |
| 每单位吞吐 | 125 或 250 MB/s/TiB 起步 | 可以，在线修改 |
| 容量 | 最小 1.2 TiB，按数据量定 | 只能扩大 |
| 数据压缩 | LZ4 | 可以，只对新写入的数据生效 |

软件栈约占 6–7 GB（编译器约 5 GB），源码缓存约 2.2 GB。

## 编译器和选项
- Arm Compiler for Linux 24.04 附带的 Arm GNU 13.2。ACfL 已停止维护，后继的 Arm Toolchain for Linux 基于 LLVM，WRF 没有现成配置，暂不使用。
- WRF/WRFDA 编译选项（NCAR CONUS 12 km、64 进程实测，相对 WRF 默认 `-O2`）：

| `HPC_OPT_PROFILE` | 选项 | 速度 | 说明 |
|--|--|--|--|
| `ieee`（默认） | dmpar，`-O3 -mcpu=neoverse-v2 -funroll-loops` | +5.4% | IEEE 浮点，普通栈限制即可 |
| `fast` | dm+sm，`-Ofast` + ArmPL | +9.1% | 不符合 IEEE；作业必须 `ulimit -s unlimited`，节点用 `node-bootstrap.sh --stack-unlimited` |

两种配置与 `-O2` 构建的 12 小时结果差异，和换一个 GCC 版本相当（T2 的 RMSE 约为其标准差的 0.5%）。详见本仓库 `docs/benchmarks.md`。

## 中国区
- cn-north-1 和 cn-northwest-1 属于 `aws-cn` 分区，ARN 前缀 `arn:aws-cn:`，S3 端点 `*.amazonaws.com.cn`，EC2 信任主体 `ec2.amazonaws.com.cn`。
- AMI ID 两个区域不同：`aws ec2 describe-images --owners amazon --filters Name=name,Values=aws-parallelcluster-*amzn2023*arm64*`。
