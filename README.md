# server-scripts

节点服务器初始化脚本：Hysteria2 + Nginx 伪装站点 + Let's Encrypt 证书 + 自动续期。

## 使用方法

### 1. 下载

```bash
curl -fsSL https://mask47631.github.io/server-scripts/scripts/node-init.sh -o node-init.sh
sha256sum node-init.sh     # 可选：核对下载完整性
```

备用地址：`https://raw.githubusercontent.com/mask47631/server-scripts/main/scripts/node-init.sh`

### 2. 查看当前状态（只读）

```bash
bash node-init.sh --check
```

不必用 root，也不会改动任何文件。输出一段摘要（服务、端口、证书、软件版本、上次执行、客户端链接），并用退出码表示结果：

| 退出码 | 含义 |
|---|---|
| `0` | 已安装且健康 |
| `1` | 未安装（本机没执行过） |
| `2` | 已安装但存在异常（逐条列出） |

### 3. 预演（不落地）

```bash
bash node-init.sh --dry-run
```

走完整个交互与检查，只打印"将要执行"的动作，不写任何文件，不需要 root。

### 4. 正式安装 / 重新部署

```bash
sudo bash node-init.sh                    # 交互式
sudo bash node-init.sh --yes              # 跳过确认（已部署时会被拒绝，防误覆盖）
sudo bash node-init.sh --redeploy --yes   # 明确覆盖重装（原文件先备份为 *.bak.<时间戳>）
```

已经部署过的机器直接裸跑时，脚本会先打印状态摘要，再问"是否重新部署"，**默认 N**——直接回车即保持现状退出，零改动。

### 5. 参数速查

| 参数 | 作用 |
|---|---|
| `--check`（别名 `--status`） | 只读状态摘要，退出码 0/1/2 |
| `--dry-run` | 预演，不改任何文件 |
| `--yes` / `-y` | 跳过执行前确认（已部署需配合 `--redeploy`） |
| `--redeploy` | 允许在已部署的机器上非交互重装 |
| `--help` | 显示帮助 |

### 注意事项

- 需要 root（`--check`、`--dry-run` 除外）；目标系统 Debian / Ubuntu + systemd。
- 域名需先解析到本机，否则 Let's Encrypt 签发会失败。
- 重复执行不会更换 hysteria2 密码，已发出的客户端链接继续有效。
- 被覆盖的配置一律先备份为 `*.bak.<时间戳>`；不改防火墙、不改 SSH。
- 执行结束后会自动检测服务与端口并列出摘要，异常时以非 0 退出。

## License

[MIT](LICENSE)
