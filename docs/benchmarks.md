# WRF 4.6.0 on Graviton4：编译选项和扩展性实测

全部在宁夏区（cn-northwest-1），ParallelCluster 3.16.3 的 AL2023 arm64 AMI，FSx for Lustre 2.15。
复现方法：`skills/wrf-run` 的 `run-case.sh conus12km` / `run-case.sh matthew`，精度用 `skills/wrf-run/scripts/compare.f90`。

## 结论

- 默认编译选项 `HPC_OPT_PROFILE=ieee`（`-O3 -mcpu=neoverse-v2 -funroll-loops`，dmpar）比 WRF 默认 `-O2` 快 5.4%，结果差异和换一个 GCC 版本相当。
- `fast`（`-Ofast` + ArmPL，dm+sm）再快约 3.5%，但作业必须 `ulimit -s unlimited`，否则 wrf.exe 段错误。
- 加 `-fno-stack-arrays` 能去掉对栈大小的要求，但比 `ieee` 还慢 2.9%，所以不采用。
- c8g.24xlarge + EFA 从 1 节点到 2 节点加速 1.93 倍（并行效率 96%）。

## 编译选项对比（2026-11-27，1 台 c8g.16xlarge，64 个 MPI 进程）

| 构建 | 编译器和选项 | 并行方式 |
|--|--|--|
| A | Arm GNU 13.2（ACfL 24.04），WRF 默认 `-O2 -ftree-vectorize -funroll-loops` | dmpar |
| B | Arm GNU 13.2，`-Ofast -mcpu=neoverse-v2` + ArmPL（即 `fast`） | dm+sm |
| C | 系统 GCC 11.5，WRF 默认 `-O2` | dmpar |
| D | Arm GNU 13.2，`-O3 -mcpu=neoverse-v2 -funroll-loops` | dmpar |
| I | builder `HPC_OPT_PROFILE=ieee`（与 D 选项相同） | dmpar |
| F | `fast` 加 `-fno-stack-arrays` | dm+sm |

### NCAR CONUS 12 km（v4.4 基准，12 小时、600 步）

每步平均耗时，去掉第一步，每个构建跑两次。"相对 A" = A 的每步耗时 ÷ 该构建的每步耗时 − 1。

| 构建 | 每步耗时 | 相对 A |
|--|--|--|
| A | 0.5249 / 0.5256 s | 基准 |
| C | 0.5270 / 0.5265 s | 慢 0.3% |
| D | 0.4978 / 0.4978 s | 快 5.5% |
| I | 0.4986 / 0.4981 s | 快 5.4%，输出与 D 逐位相同 |
| B | 0.4813 / 0.4818 s | 快 9.1%，需要 `ulimit -s unlimited` |
| F | 0.5128 / 0.5133 s | 快 2.4%，比 I 慢 2.9% |

- B 在 10 MB 栈限制下段错误（`-Ofast` 自带 `-fstack-arrays`）。B 当时的 NetCDF 没有启用 HDF5，CONUS 输入转成 CDF5 后运行。
- 同一构建两次运行的输出逐位相同。

12 小时后各场与 A 的差异（RMSE 除以 A 场的标准差）：

| 对比 | T2 | U10 | RAINNC | W |
|--|--|--|--|--|
| A 与 C（换编译器版本） | 0.51% | 2.1% | 2.9% | 15% |
| A 与 D / I | 0.52% | 2.1% | 2.8% | 15% |
| A 与 B / F | 0.52% | 2.1% | 3.1% | 15% |
| A 与 NCAR 官方 GNU 输出（WRF 4.4，144 进程） | 0.94% | 4.4% | 10% | 28% |

### Hurricane Matthew（NCAR 教程数据，GFS 1 度，27 km，48 小时）

- 所有构建 WPS → real → wrf 全流程通过；WPS 输出（met_em）在 A 与 B 之间 87 个变量逐位相同。
- 风暴中心（内部水面格点最低海平面气压）9 个时次与 A 一致，中心气压最多差 1.1 hPa；D/I 在 10-07 18 时落到相邻的另一个低压格点（相距 60 km），其余时次一致。

## 多节点扩展（2026-11-30，`ieee` 构建）

用 skill 在集群上从头编译的栈（`wrf-fsx-stack-deploy` 2.2.0），CONUS 12 km，每种配置跑 3 次：

| 配置 | 3 次每步耗时（s） | 中位数 |
|--|--|--|
| 1 × c8g.16xlarge（64 进程，无 EFA） | 0.4869 / 0.4877 / 0.4888 | 0.488 |
| 1 × c8g.24xlarge（96 进程） | 0.3865 / 0.3870 / 0.3870 | 0.387 |
| 2 × c8g.24xlarge（192 进程，EFA） | 0.2005 / 0.2009 / 0.2010 | 0.201 |

- 1 节点 → 2 节点加速 1.93 倍，并行效率 = 0.387 ÷ (2 × 0.201) = 96%。
- 同时测得两节点 EFA ping-pong 延迟 12–20 µs（几次测量）、带宽约 4.5 GB/s（Open MPI OFI）。
