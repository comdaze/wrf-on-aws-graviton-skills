# 常见问题

## 编译
| 现象 | 处理 |
|--|--|
| WPS 在 aarch64 上找不到平台配置 | `build.sh` 会给 `arch/configure.defaults` 的 gfortran 段加上 aarch64 |
| WPS 或 OBSGRID 链接 NetCDF 失败 | 链接顺序要写成 `-lnetcdff -lnetcdf` |
| GCC 10+ 报 argument mismatch | 加 `-fallow-argument-mismatch` |
| Open MPI 的 OFI 模块与 AMI 里的新版 libfabric 不兼容 | 用 `--without-libfabric` 编译；c8g.16xlarge 本来就没有 EFA |
| 版本号写成 4.6，导致下载失败 | 写完整三段，例如 4.6.0 |

## 运行和验收
| 现象 | 处理 |
|--|--|
| 以 root 跑 mpirun 失败（SSM 默认是 root） | 改用 ec2-user；`verify.sh` 检测到 root 时会自动加 `--allow-run-as-root` |
| 重启后 `/fsx` 消失，软件栈像是丢了 | FSx 没写进 fstab，重新挂载并写入 fstab |
| ldd 显示 not found | 检查 RPATH 和 `env.sh` 里的路径 |

## 中国区下载
- 直连 GitHub 或 Arm 官网只有 20–60 KB/s。2 GB 的编译器包按这个速度要好几个小时。
- 做法：
  1. 在海外区域的 EC2 或本机运行 `scripts/fetch-sources.sh --with-compiler --upload`。它按 `versions.lock` 下载、校验 SHA256，再传到目标区域的私有 S3（`S3_SRC_URI`）。在海外 EC2 上下载 2 GB 的编译器包大约 2–3 分钟。
  2. 编译机上设置 `S3_SRC_URI`，`build.sh` 会用 `aws s3 cp` 拉取。实例角色没有 S3 权限时，用预签名 URL（`ARM_ARCHIVE_URL`）或提前放进 `SRC_CACHE`。
- 用户本机已有的源码包可以放进 `OUT_DIR`，`fetch-sources.sh` 校验通过后就不再下载。
- WRF 必须用 release 附件 `releases/download/v4.6.0/v4.6.0.tar.gz`。GitHub 按 tag 自动打包的 tarball 校验值不同，会被拒绝。

## 不要做的事
- 不要先编到本地盘再拷到 FSx，绝对路径会失效。
- 不要原样运行 aws-hpc-builder 的模块脚本，原因有三：
  - 会对整机做 sudo 系统更新
  - WPS 硬编码了 WRF 4.5.2
  - Open MPI 4.1.6 的 OFI 与 AMI 里的新版 libfabric 不兼容

  正确做法是用本 skill 的包装脚本，只沿用它的依赖版本。
- 不要覆盖已存在的版本目录。
