# 内置编译引擎

这里是 [aws-hpc-builder](https://github.com/aws-samples/aws-hpc-builder)（`hpc_build.sh`）中 WRF 栈用到的部分，
本 skill 直接用它编译，不需要另外下载 aws-hpc-builder。来源 commit 见 `SOURCE`，许可证见 `LICENSE`。

## 包含的内容

| 部分 | 内容 |
|--|--|
| `hpc_build.sh` | 编译入口，与来源逐字节相同 |
| `modules/` | compiler（Arm Compiler for Linux 24.04）、openmpi、zlib、hdf5、pnetcdf、netcdf-c、netcdf-fortran、jasper、wrf、wps、wrfda、obsgrid；`sources.lock` 是所有源码包的 SHA256 |
| `modules/modules.dep` | 只保留上述模块的 `armgcc-openmpi` 和 `gcc-openmpi` 依赖行 |
| `patch/` | aarch64 + Arm GNU / GNU + Open MPI 的 WRF、WPS 补丁，以及与编译器无关的补丁 |
| `scripts/` | 环境脚本模板、`wrf_common.sh`、`wrf_verify.sh`（验收）、`fetch_sources.sh`（准备源码缓存） |

其他编译器（armclang、icc、amdclang 等）、其他 MPI 和其他应用没有带进来。

## 安全相关的默认行为
- 每个模块解压前按 `modules/sources.lock` 校验源码包；没有登记的包（例如改了版本）直接报错，
  确需使用时设置 `HPC_ALLOW_UNPINNED_SOURCES=1`。
- Noah-MP 按 WRF 发布版本固定的 commit 检出。
- 不做系统升级（`HPC_SYSTEM_UPDATE=1` 才做）。

## 更新
不要直接改这里的文件。改动先在 aws-hpc-builder 上做并测试，再运行：

```bash
tools/sync-builder.sh <aws-hpc-builder 检出目录> <git ref>
```

然后重新编译并验收（见 `../SKILL.md`），通过后再提交。
