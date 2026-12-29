# server-scripts

> 服务器运维 Shell 脚本集合 —— 安全、幂等、可无人值守。
> Safe, idempotent shell scripts for unattended servers.

机器没人看管的时候，脚本就是替你盯着的那双手。本仓库存放这样的脚本：**巡检、备份、日志处理、部署发布、批量操作**——每一个都能独立运行、能进 cron、能在凌晨三点出事时把现场记录得清清楚楚。

## 设计原则（House Rules）

| # | 规则 | 理由 |
|---|------|------|
| 1 | `#!/usr/bin/env bash` + `set -euo pipefail` 开头 | 出错立刻停，不带病狂奔 |
| 2 | 变量必加引号（`"$var"`、`"${arr[@]}"`） | 空格和通配符专治不服 |
| 3 | 幂等：跑一次和跑一百次，结果一样 | cron 与重试场景的基本盘 |
| 4 | 改动前先备份 | 后悔药先备好 |
| 5 | 破坏性操作默认 dry-run，`--apply` 才动真格 | 生产不可逆操作必须先演练 |
| 6 | 有日志、有退出码（关键步骤带时间戳，失败 `exit N`） | 没日志的脚本等于没写 |
| 7 | 危险命令加守卫（`${VAR:?}`、`mktemp`、`trap ... EXIT`） | 现场要收干净 |
| 8 | 可读性 > 炫技（文件头注释 + `usage()`） | 三个月后的你会感谢现在的自己 |
| 9 | 交付前自查：空跑一遍、列预期输出、给回滚方法 | 让脚本稳稳地跑，让人安心地睡 |

## 目录结构

```
scripts/    # 各功能脚本（巡检 / 备份 / 日志 / 部署……），每个自带 usage
lib/        # 公共函数库（日志、重试、告警），供 scripts/ 引用
config/     # 配置样例（*.conf.example；真实配置不进仓库）
docs/       # 运行手册与补充文档
```

## 脚本骨架

新脚本从这里起步：

```bash
#!/usr/bin/env bash
#
# NAME:  <脚本名>.sh — 一句话说明用途
# USAGE: ./<脚本名>.sh [--apply] [--help]
# NOTE:  默认 dry-run；--apply 才真正执行。回滚：<怎么回滚>
#
set -euo pipefail

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法: <脚本名>.sh [--apply]
  --apply  真正执行（默认只输出计划）
EOF
}

main() {
  local apply=0
  while (( $# )); do
    case "$1" in
      --apply)   apply=1 ;;
      --help|-h) usage; exit 0 ;;
      *)         die "未知参数: $1（试试 --help）" ;;
    esac
    shift
  done

  # 1) 前置检查 → 2) 输出执行计划 → 3) 仅当 apply=1 才动手
  (( apply )) || { log "dry-run 完毕；确认无误后加 --apply 执行"; exit 0; }
}

main "$@"
```

## 使用方式

```bash
git clone https://github.com/mask47631/server-scripts.git
cd server-scripts

./scripts/disk-check.sh                  # 默认 dry-run，先看计划
sudo ./scripts/disk-check.sh --apply     # 确认无误再动真格
```

⚠️ 动生产之前：先在测试机或快照上跑一遍；心里备好回滚方案。

## 新增脚本

1. 放进 `scripts/`，命名 `kebab-case.sh`（如 `disk-check.sh`）；
2. 带文件头（用途 / 用法 / 注意事项）和 `usage()`；
3. 默认 dry-run；破坏性操作必须是显式开关；
4. 自测：空跑一遍，列出预期输出与回滚方式；
5. 提交信息用：`add: <脚本> — <用途>`。

## License

[MIT](LICENSE) — 拿去用，改了也欢迎。

---

> 维护风格：「脚本编写1号」—— 让脚本稳稳地跑，让人安心地睡。
