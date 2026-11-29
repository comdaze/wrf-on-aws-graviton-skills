# WRF 4.6.0 构建对比（Graviton4）

环境：1 台 c8g.16xlarge（64 核），ParallelCluster 3.16.3 AL2023 arm64 AMI，FSx for Lustre 2.15，
2026-11-27 测试。

## 参与对比的构建

| 构建 | 编译器 | WRF 选项 | 并行方式 |
|--|--|--|--|
| A | Arm GNU 13.2（ACfL 24.04） | `-O2 -ftree-vectorize -funroll-loops`（WRF 默认） | dmpar |
| B | Arm GNU 13.2 | `-Ofast -mcpu=neoverse-v2` + ArmPL（aws-hpc-builder 原有补丁） | dm+sm |
| C | 系统 GCC 11.5 | WRF 默认 `-O2` | dmpar |
| D | Arm GNU 13.2 | `-O3 -mcpu=neoverse-v2 -funroll-loops` | dmpar |
| I | aws-hpc-builder `HPC_OPT_PROFILE=ieee`（与 D 相同选项） | | dmpar |
| F | aws-hpc-builder `HPC_OPT_PROFILE=fast` 加 `-fno-stack-arrays`（测后已去掉该选项） | | dm+sm |

## NCAR CONUS 12 km（v4.4 基准，12 小时、600 步、64 个 MPI 进程）

每步平均耗时（去掉第一步，每个构建跑两次）。"相对 A" 是速度比：A 的每步耗时 ÷ 该构建的每步耗时 − 1。

| 构建 | 每步耗时 | 相对 A |
|--|--|--|
| A | 0.5249 / 0.5256 s | 基准 |
| C | 0.5270 / 0.5265 s | 慢 0.3% |
| D | 0.4978 / 0.4978 s | 快 5.5% |
| I | 0.4986 / 0.4981 s | 快 5.4%，输出与 D 逐位相同 |
| B | 0.4813 / 0.4818 s | 快 9.1%，需要 `ulimit -s unlimited` |
| F | 0.5128 / 0.5133 s | 快 2.4%，比 I 慢 2.9% |

- B 在 10 MB 栈限制下 wrf.exe 段错误（`-Ofast` 自带 `-fstack-arrays`），加 `-fno-stack-arrays`（F）后不崩但变慢。
- 同一构建两次运行的输出逐位相同。

12 小时后各场与 A 的差异（RMSE 除以 A 场的标准差）：

| 对比 | T2 | U10 | RAINNC | W |
|--|--|--|--|--|
| A 与 C | 0.51% | 2.1% | 2.9% | 15% |
| A 与 D | 0.52% | 2.1% | 2.8% | 15% |
| A 与 B | 0.52% | 2.1% | 3.1% | 15% |
| A 与 NCAR 官方 GNU 输出（WRF 4.4，144 进程） | 0.94% | 4.4% | 10% | 28% |

## Hurricane Matthew（NCAR 教程数据，GFS 1 度，27 km，48 小时）

所有构建 WPS → real → wrf 全流程通过。WPS 输出（met_em）在 A 与 B 之间 87 个变量逐位相同。
风暴中心（内部水面格点最低海平面气压）9 个时次与 A 一致，中心气压最多差 1.1 hPa；
D/I 在 10-07 18 时跳到相邻的另一个低压格点（相距 60 km），其余时次一致。

## 文件

- `results/`：两轮测试的原始报告。
- `tools/compare.f90`：比较两个 WRF/WPS NetCDF 文件（RMSE、风暴路径）；`tools/make_namelist.py`：
  从 em_real 模板生成 Matthew 的 namelist.input。
- `as-run/`：当时实际运行的编排脚本，路径写死为测试目录，仅作记录。
