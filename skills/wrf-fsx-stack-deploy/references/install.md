# 安装本 skill

本 skill 遵循 Agent Skills 开放标准（agentskills.io），目录结构如下：
```
wrf-fsx-stack-deploy/
├── SKILL.md
├── scripts/
├── builder/        # 编译引擎，必须和 scripts/ 放在一起
└── references/
```
目录名必须和 SKILL.md 里的 `name` 一致，都是 `wrf-fsx-stack-deploy`。

## 安装位置
| 工具 | 全局（所有项目） | 项目级 |
|--|--|--|
| Kiro（IDE / CLI） | `~/.kiro/skills/` | `.kiro/skills/` |
| Claude Code | `~/.claude/skills/` | `.claude/skills/` |
| OpenAI Codex CLI | `~/.codex/skills/` | `.agents/skills/` |
| Cursor | `~/.cursor/skills/` | `.cursor/skills/` |

## 安装方法
把三个 skill 链接到你所用工具的 skill 目录（见上表），这样仓库 `git pull` 后就会生效：
```bash
git clone git@github.com:comdaze/wrf-on-aws-graviton-skills.git ~/wrf-on-aws-graviton-skills
SKILLS_HOME=~/.kiro/skills      # Claude Code 用 ~/.claude/skills，Codex CLI 用 ~/.codex/skills
mkdir -p "$SKILLS_HOME"
for s in wrf-pcluster-deploy wrf-fsx-stack-deploy wrf-run; do
  ln -sfn ~/wrf-on-aws-graviton-skills/skills/$s "$SKILLS_HOME/$s"
done
```
Kiro IDE 也可以在 Agent Steering & Skills 面板中，从 GitHub 或 GitLab 仓库 URL 导入。URL 要指向 skill 子目录，不能是仓库根目录。

## 校验
```bash
skills-ref validate ./wrf-fsx-stack-deploy
```

## 使用
- 安装后重新打开会话。
- 用自然语言描述任务即可触发，例如"在宁夏用 c8g 部署 WRF 4.6.0 到 FSx"。
- Kiro 和 Claude Code 也可以用斜杠命令 `/wrf-fsx-stack-deploy` 直接调用。
