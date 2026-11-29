# InfraForge 部署机（EC2 实例角色）最小权限

适用：在一台 EC2 上运行 InfraForge 的 `deploy.sh` / `destroy.sh`（`cdk deploy` / `cdk destroy`），
目标区域已经完成 CDK bootstrap（qualifier `hnb659fds`）。基于 InfraForge main@2bac14c48e80。

## 在客户账号里落地：make-deployer-role.sh
用客户账号的管理员凭证运行（例如部署机还挂着 admin 角色时在部署机上运行）：
```bash
./make-deployer-role.sh plan   --region <REGION> [--stack-name <name>] [--ssm] [--src-s3 s3://bucket/prefix] [--allow-admin-exec-role]   # 只读
./make-deployer-role.sh create --region <REGION> ...                          # 建角色和实例配置文件
./make-deployer-role.sh attach --region <REGION> --instance-id <i-xxx> ...    # 换掉部署机的 admin 角色
```
- 分区（aws / aws-cn）、账号、CDK qualifier 自动发现；EC2 信任主体在中国区是 `ec2.amazonaws.com.cn`。
- plan 会检查 CDK 角色是否存在并信任本账号，渲染策略，跑 Access Analyzer 和 11 个模拟用例，任何一项失败都不会改动账号。
- attach 前把原来的实例配置文件写进 `rollback-<instance>.sh`。回滚需要管理员凭证，换角色后部署机自己没有这个权限，要在控制台、CloudShell 或其他管理员环境里执行。

## 文件
- `deployer-instance-role-policy.json`：实例角色的身份策略。把 `<ACCOUNT_ID>`、`<REGION>`、
  `<STACK_NAME>`（config.json 里的 `global.stackName`，默认 `aws-infra-forge`）换成实际值。
- `autopilot-raw.json`：IAM Policy Autopilot 0.4.0 对合成阶段直接调用 SDK 的 8 个 Go 文件
  的原始分析结果（账号和区域已换成占位符），供审计对照。
- `make-deployer-role.sh`：在客户账号里生成、校验、创建并切换部署机角色，见上文。

## 权限来源
1. `cdk deploy` 通过 bootstrap 角色工作：`deploy-role` 提交 CloudFormation 变更集，
   `file-publishing-role` 上传 Lambda 代码和脚本资产；资源由 `cfn-exec-role` 创建。
   实例角色只需要 `sts:AssumeRole` 这两个角色。
2. InfraForge 在合成阶段用实例角色自己的凭证直接调用 SDK（Autopilot 分析结果）：
   `ec2:DescribeAvailabilityZones/DescribeImages/DescribeKeyPairs/DescribePlacementGroups`、
   `iam:GetInstanceProfile`、`secretsmanager:DescribeSecret/GetSecretValue`。

相对 Autopilot 原始结果的收窄：
- 去掉 `s3:GetBucketLocation`：只有 EKS 方案调用。
- 去掉 `ssm:GetParameter`：所在函数 `GetOrCreatePassword` 没有调用方。
- 去掉 `kms:Decrypt`：密码 secret 未指定 KMS 密钥，使用 AWS 托管密钥。
- secret 限定为 `<STACK_NAME>-*`（AD 密码 `<stack>-<id>-DirectoryPassword`，RDS 密码 `<stack>-<id>-password`）。
- EC2 Describe 限定在目标区域。

## 不需要的
- `lookup-role`：栈没有指定 env，不做上下文查询。复用已有 VPC（`vpcId`）时会走
  `Vpc.fromLookup`，那时需要加上 `cdk-hnb659fds-lookup-role-<ACCOUNT_ID>-<REGION>`，并给栈指定 env。
- `image-publishing-role`：没有 Docker 镜像资产。
- 直接的 CloudFormation、IAM、EC2 创建权限。

## 这个角色限制不了什么
这里的策略限制的是部署机凭证直接能做的事。通过 `deploy-role` 提交的模板由 `cfn-exec-role` 执行，
默认 bootstrap 给它挂的是 `AdministratorAccess`，所以部署机仍然可以部署任意模板，例如建一个管理员 IAM
角色，等于间接拥有账号管理员权限。模拟用例只覆盖部署机凭证本身。

`make-deployer-role.sh` 遇到这种执行角色（或读不到它的策略）时，检查默认失败，不会建角色。两种处理：
- 推荐：按下文收窄执行角色后重跑。
- 接受现状：加 `--allow-admin-exec-role`，并把部署机当作管理员级别的主机保护。这个决定要客户确认。

要把间接权限也收窄，用自定义的执行策略重新 bootstrap（需要管理员，且会影响这个区域里所有用 CDK 部署的栈）：

```bash
# 先按 InfraForge 实际创建的资源（VPC、FSx、Directory Service、RDS、ParallelCluster 及其 IAM 角色等）
# 写一个托管策略，再：
cdk bootstrap aws://<ACCOUNT_ID>/<REGION> \
  --cloudformation-execution-policies arn:<partition>:iam::<ACCOUNT_ID>:policy/<scoped-cfn-exec-policy>
```

InfraForge 会创建 IAM 角色，所以执行策略里仍要有带条件的 IAM 权限（例如限定角色名前缀并要求
permissions boundary），否则部署会失败。在做到这一步之前，应把部署机当作管理员级别的主机来保护：
只用 Session Manager 登录、不开 SSH、限制谁能在上面执行命令。

## 审计
部署机上的操作都通过 AWS API 完成，由账号的 CloudTrail 记录（角色会话名是实例 ID）。确认账号有开启
多区域 CloudTrail，并把日志存到只读的 S3 桶。

## 使用前提
- 实例上设置 `AWS_REGION`（Go SDK 默认不从实例元数据读取区域，InfraForge 用它判断分区）。
- 不要用这个角色运行 `bootstrap.sh`：bootstrap 需要管理员权限，且脚本带 `--force`。
- 用 Session Manager 登录时另挂 `AmazonSSMManagedInstanceCore`。

## 验证
- IAM Access Analyzer `validate-policy`：无发现项。
- `simulate-custom-policy` 12 个用例全部符合预期（允许 2 个 CDK 角色、目标区域 Describe、
  本栈 secret；拒绝 cfn-exec-role、其他区域、其他 secret、直接 CreateStack/CreateRole/PassRole）。
  这些用例只验证部署机凭证的直接权限，经由 CloudFormation 的间接权限见上文。
