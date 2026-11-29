# 编译引擎：aws-hpc-builder

上游：https://github.com/aws-samples/aws-hpc-builder ，基于 commit
`e54b033e9584072395321d013d6ebe44792442a4`。

## 本方案使用的版本

fork 的 `pr/3-shared-fsx-defaults` 分支（commit `1faaf78`），即下面三个 PR 叠加后的状态。
它和在宁夏 c8g.16xlarge + FSx for Lustre 2.15 上完整测过的版本逐字节一致。

## 拆给上游的 PR（依次叠加）

| PR | 分支 | 内容 | 是否改变默认行为 |
|--|--|--|--|
| 1 | `pr/1-al2023-graviton-fixes` | AL2023 + Graviton + WRF 4.4+ 的修复：ACfL 以普通用户安装并修正 `/opt/arm` 路径、检查栈编译器；Open MPI 4.1.8 + EFA libfabric；NetCDF-C 启用 HDF5；WRF/WRFDA 用 release 包、按名称选 configure 选项、并行编译带补跑；WPS 跟随已编的 WRF 并加 4.6 补丁；fabtests 语法错误 | 默认版本改为 4.6.0；ACfL 需要普通用户运行 |
| 2 | `pr/2-opt-in-features` | 可选功能：`HPC_SRC_CACHE`/`HPC_SRC_S3` 源码缓存与 `sources.lock` 校验、`fetch_sources.sh`、`HPC_CPU_TARGET`、`HPC_OPT_PROFILE`（默认 `fast`，保持原 `-Ofast` 选项）、OBSGRID 模块、`wrf_verify.sh` | 否 |
| 3 | `pr/3-shared-fsx-defaults` | 面向 FSx 共享栈的默认值：默认不做 `dnf update`、`/fsx` 必须是 Lustre、`HPC_OPT_PROFILE` 默认 `ieee`、AL2 告警、README 和 CHANGELOG | 是，需要和维护者讨论 |

PR 1 和 PR 2 单独合并时只做过语法检查和改动范围核对，完整编译测试做的是三者叠加后的版本。

## 编译命令（本方案的默认用法）

以有 sudo 权限的普通用户（例如 ec2-user）运行，PREFIX 为 FSx 挂载点：

```bash
export HPC_SRC_S3=s3://<bucket>/<prefix>      # 中国区：源码缓存，见 scripts/fetch_sources.sh
export HPC_CPU_TARGET=neoverse-v2             # Graviton4
./hpc_build.sh -p /fsx -m wrf -M 4.6.0
./hpc_build.sh -p /fsx -m wps -M 4.6.0
./hpc_build.sh -p /fsx -m wrfda -M 4.6.0
./hpc_build.sh -p /fsx -m obsgrid
/fsx/scripts/wrf_verify.sh                     # 在计算节点上验收
```
