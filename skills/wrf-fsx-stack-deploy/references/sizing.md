# 选型参考

## 实例
- c8g 只有 16xlarge（64 核）、24xlarge（96 核）和 48xlarge（192 核）这几档大规格，没有 32xlarge。
- EFA 只在 24xlarge 及以上规格支持。
- 单节点 64 核的作业用 c8g.16xlarge；大作业优先用一台 24xlarge 单机，比多机更快、更简单。
- 只有单机不够时，才用多台 24xlarge 或 48xlarge 加 EFA。EFA 本身不收费。

## 操作系统
- 用 Amazon Linux 2023。AL2 已于 2026-06-30 停止支持。
- 在 AL2 上编译的程序不能直接拷到 AL2023 上用：glibc 和 libgfortran 版本不同，要重新编译。

## FSx for Lustre
| 项 | 建议 | 建好后能否修改 |
|--|--|--|
| 部署类型 | Persistent 2，SSD | 不能 |
| Lustre 版本 | 2.15 | 2.10 可升级，但见 fsx.md |
| 每单位吞吐 | 125 或 250 MB/s/TiB 起步 | 可以，在线修改 |
| 容量 | 按数据量定，最小 1.2 TiB | 只能扩大 |
| 数据压缩 | LZ4 | 可以，但只对新写入的数据生效 |

## 编译器
- **默认**：Arm Compiler for Linux（ACfL）24.04 附带的 Arm GNU 13.2（gfortran）。已验证能编译全套组件。
- ACfL 已停止维护，后继产品是 Arm Toolchain for Linux（ATfL）。ATfL 基于 LLVM，Fortran 编译器是 armflang，不附带 GCC。
- WRF 的 configure 没有现成的 aarch64 flang 配置，所以 ATfL 只作为可选评测项，需要另做适配。
- 每次运行前先查 Arm 官网确认可用版本，并告诉用户。
- 不要回退到系统自带的 gcc，也不要用 `/opt/amazon/openmpi`。
- 可选提速：让 wrf.exe 链接 ArmPL 的 libamath 和 libastring。Arm 在 Graviton3 上测得约 13% 的提升，该数据包含 zlib 优化。

## 中国区
- cn-north-1 和 cn-northwest-1 都属于 `aws-cn` 分区，ARN 前缀是 `arn:aws-cn:`，S3 端点是 `*.amazonaws.com.cn`。
- 两个区域的 AMI ID 不同，要分别查：
  `aws ec2 describe-images --owners amazon --filters Name=name,Values=aws-parallelcluster-*amzn2023*arm64*`
