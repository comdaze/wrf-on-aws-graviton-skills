# 常见问题

## 编译
| 现象 | 原因和处理 |
|--|--|
| `ERROR: run hpc_build.sh as a regular user ...` | 用 ec2-user 等普通用户运行。ACfL 安装器用 root 会注册 RPM，同一台机器给第二个目录安装时会删掉第一份编译器 |
| `ERROR: ... the C compiler is /usr/bin/gcc` | 模块环境没加载到 FSx 上的 Arm 编译器，检查 `${PREFIX}/aarch64/opt/modulefiles` 和 `module avail` |
| `... is not a valid libtool archive` | 编译器的 `.la` 文件指向不存在的路径，通常是被 root 安装或重装破坏，删除 `${PREFIX}/aarch64/opt` 后用普通用户重装 |
| `ERROR: checksum mismatch for <file>` | 缓存或下载的源码包和 `modules/sources.lock` 不一致，删掉后重新从 S3 或上游取 |
| WRFDA 报 `No rule to make target 'md_calls.m4'` | 并行编译的已知问题，构建会自动补跑；补跑仍失败再看日志的第一处错误 |
| WRF/WPS/WRFDA 报找不到可执行文件 | `./compile` 失败时不一定返回非零，看 hpc_build 日志里该模块的第一处 `Error` |

## 运行和验收
| 现象 | 原因和处理 |
|--|--|
| EFA 节点上 wrf.exe 读完 wrfinput 后不再前进，所有进程 100% CPU，没有报错 | systemd-logind `RemoveIPC=yes` 在作业开始约 10 秒后删掉了 `/dev/shm` 里的 MPI 共享内存（`strace -p <pid>` 可见反复 `openat("/dev/shm/...") = -1 ENOENT`）。节点要用新版 `node-bootstrap.sh`（设 `RemoveIPC=no`），已启动的节点 `power_down_force` 重建；`wrf_verify.sh` 会报这一项 |
| WRF 报 `error opening wrfinput_d01 ... ierr=-1021` | NetCDF 不支持 NetCDF-4（没启用 HDF5）。`nc-config --has-hdf5` 必须是 yes；用旧版 hpc_build 编的栈要重编 NetCDF-C 及以上 |
| wrf.exe 第一步就段错误（signal 11） | `fast` 配置在 8–10 MB 栈限制下会崩：作业里 `ulimit -s unlimited`，节点用 `node-bootstrap.sh --stack-unlimited`；或改用 `ieee` |
| 以 root 跑 mpirun 失败 | 用普通用户；`wrf_verify.sh` 检测到 root 会自动允许并给 WARN |
| 重启后 `/fsx` 不见了 | FSx 没写进 fstab：`node-bootstrap.sh --fsx-dns ... --mountname ...`，集群节点用 ParallelCluster SharedStorage |
| `wrf_verify.sh` 报 CPU 不兼容 | 栈按更新一代的 Graviton 编译，在当前节点上不能运行，用 `HPC_CPU_TARGET` 重编 |
| `wrf_verify.sh` 报 `libraries outside PREFIX and the OS image` | 程序链接到了 PREFIX、系统库目录和 `/opt/amazon/efa` 之外的库（或经相对路径找到的库），需要按日志修正编译或运行环境 |
| `wrf_verify.sh` 报 `library paths that non-root users can change` | 库文件本身没问题，但它或某个上级目录不属于 root，或能被组/其他用户写（常见：PREFIX 属于 ec2-user，或 PREFIX=/fsx 而 /fsx 是 1777；后者改用 `/fsx/wrf-stack/4.6.0` 这样的专用目录）。修正属主和权限（`sudo chown root:root <目录> && sudo chmod go-w <目录>`）后**只重跑** `build-wrf-stack.sh verify`，通过后 stage 从 `verify-failed` 变成 `done`，不用重编 |
| `build-wrf-stack.sh status` 显示 `on <主机> (cannot confirm from here)` | 编译记录在别的主机上、又没有可查的 Slurm 作业。到那台主机上看；确认已经不在运行（例如编译机已终止）后删掉 `${PREFIX}/log/wrf-stack-build.pid` |
| `no sha256 pinned for <包名> in modules/sources.lock` | 选了 `sources.lock` 里没有的版本。把该包的 SHA256 登记到 `builder/modules/sources.lock`，或在确认来源可信后把该包文件名加进 `HPC_UNPINNED_SOURCES` |
| `fsx-precheck.sh` 报 `pl-...(entries not readable)` | 安全组规则用了前缀列表，但当前凭证没有 `ec2:GetManagedPrefixListEntries`，无法确认其中没有公网地址。补上这个只读权限后重跑 |
| `HPC_SRC_CACHE=... must belong to root or <用户>` | 源码缓存目录能被其他用户写，里面的包会以 root 编译安装。改成 root 或编译用户所有、权限 0755 |
| `... is not a directory owned by <用户> (or is a symlink)` | 编译目录 `HPC_BUILD_WORKDIR` 被别人预先建好或是符号链接。删除后重试，或换一个自己的目录 |
| `... (PREFIX=... or above) must belong to root and not be group/world writable` | PREFIX 或它的某个上级目录属于普通用户（常见：先以 ec2-user 建了 PREFIX 来放 skill 副本）。按提示 `sudo chown root:root <目录> && sudo chmod go-w <目录>`，skill 副本移到 PREFIX 之外（例如 `/fsx/src/wrf-skills`） |
| `... (at or above HPC_BUILDER_DIR=...) belongs to another user ...` 或 `... in HPC_BUILDER_DIR is group/world writable ...` | skill 副本放在别人能改的目录里，或解压后权限带了组/其他用户写。放到自己的目录，`chmod -R go-w`，或重新解压一份 |
| `-c ...: only armgcc` / `-i ...: only openmpi` | builder 只支持 Arm Compiler for Linux（armgcc）+ Open MPI，其他编译器和 MPI 已删除 |
| `CMake 3.18 or later is needed` | 节点上没有系统 CMake：`sudo dnf -y install cmake`（AL2023 的 CMake 满足要求） |

## 日志的可见性
- `${PREFIX}/log` 属于编译用户、权限 0755：编译日志（`wrf-stack-build.log`、`hpc_build-<主机>.log`）和验收报告（`wrf-verify-*.log`）所有用户可读。
  里面是编译命令、路径、版本、主机名和检查结果，不含凭证（S3 访问用实例角色，脚本不打印环境变量）。
- 站点要求日志不能被其他用户读时：`sudo chmod 750 ${PREFIX}/log`（需要时 `sudo chgrp <管理组> ${PREFIX}/log`），
  已有文件 `chmod o-r`。影响：其他用户的 `build-wrf-stack.sh status` 看不到进度；
  `cluster-acceptance.sh` 和验收报告默认写在 `${PREFIX}/log` 下，只能由编译用户（或该组成员）运行和查看；
  `wrf_verify.sh` 本身不受影响（其他用户运行时报告默认写到 `/tmp`）。
- 审计：AWS API 操作看账号的 CloudTrail；节点上的 bootstrap 输出和 Slurm 日志在集群的 CloudWatch Logs 日志组里（见 `wrf-pcluster-deploy` SKILL.md 第 4 步）。

## 中国区下载
- 直连 GitHub 和 Arm 官网只有 20–60 KB/s，2 GB 的编译器包要几个小时。
- 在海外 EC2 或本机运行 `builder/scripts/fetch_sources.sh --with-compiler --upload`，再用 `HPC_SRC_S3` 编译。
- WRF 必须用 release 附件（带 Noah-MP），GitHub 按 tag 自动打包的 tarball 校验值不同，会被拒绝。

## 不要做的事
- 不要先编到本地盘再拷到 FSx：RPATH、MPI wrapper、`.la` 都是绝对路径。
- 不要在 ParallelCluster 节点上执行 `dnf update`：内核可能和 Lustre 客户端、EFA 驱动不匹配。
- 不要覆盖已有的版本，先验收或换 PREFIX。
