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
| `--optimize` | 应用网络优化（BBR + UDP 大缓冲 + 文件描述符） |
| `--no-optimize` | 跳过网络优化（默认交互式会询问） |
| `--reality` | 同时启用 VLESS + REALITY（占 TCP 443，nginx 退到本机 8443） |
| `--no-reality` | 不启用 REALITY（默认） |
| `--show-secret` | 配合 `--check`：输出含明文密码的完整链接（默认脱敏） |
| `--dns-cf` | 用 Cloudflare DNS-01 签发证书（80 端口不通、或域名托管在 Cloudflare 时用） |
| `--help` | 显示帮助 |

### 6. 网络优化（`--optimize`）

```bash
sudo bash node-init.sh --redeploy --yes --optimize   # 已部署的机器上补做优化
```

做三件事，全部可重复执行、原文件先备份：

| 项目 | 内容 |
|---|---|
| 拥塞控制 | `net.ipv4.tcp_congestion_control=bbr`、`net.core.default_qdisc=fq`（高丢包链路吞吐明显好于 cubic） |
| UDP 缓冲 | `rmem_max/wmem_max=26214400`（25MB）、`rmem_default/wmem_default=1048576`，Hysteria2 官方要求 ≥16MB |
| 文件描述符 | `fs.file-max=1048576`、`somaxconn=8192`，并给 `hysteria-server` 加 `LimitNOFILE=1048576` |

落盘位置：`/etc/sysctl.d/99-node-init-net.conf` 与 `/etc/systemd/system/hysteria-server.service.d/limit.conf`。

验证：

```bash
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.core.rmem_max
systemctl show hysteria-server -p LimitNOFILE      # 应为 1048576
bash node-init.sh --check                          # 会有一行「优化   bbr/fq  rmem_max=26214400」
```

不想要就别加 `--optimize`；交互式安装时脚本会问一次（默认 Y），也可以用 `--no-optimize` 明确跳过。

### 7. REALITY（TCP 443 兜底通道，`--reality`）

Hysteria2 走 UDP，遇到只放行 TCP 443 的网络（酒店、校园、部分公司）会连不上。加 `--reality` 会同时部署一条 **VLESS + Vision + REALITY** 的 TCP 通道做兜底。

端口分配（关键）：

| 端口 | 归属 |
|---|---|
| TCP 443 | Xray REALITY（对外唯一 TLS 入口） |
| 127.0.0.1:8443 | Nginx（只监听本机，作为 REALITY 的回落目标） |
| TCP 80 | Nginx（ACME 验证 + 跳转 HTTPS） |
| UDP 443 | Hysteria2（不变） |

浏览 `https://你的域名` 时：443 上是 Xray，普通浏览器流量被原样转给本机 8443 的 Nginx，所以你看到的仍然是**自己的域名 + 真证书 + 伪装网页**；只有持有密钥的客户端才会被识别为代理流量。

证书改为 webroot 方式签发（不再用 `certbot --nginx`），脚本会把续期方式一并迁移，可用 `certbot renew --dry-run` 验证。

```bash
sudo bash node-init.sh --redeploy --yes --reality      # 已有部署上追加 REALITY
sudo bash node-init.sh --redeploy --yes --no-reality   # 退回纯 Hysteria2 拓扑
```

结束时与 `--check` 都会给出客户端链接：

```
vless://<uuid>@你的域名:443?encryption=none&security=reality&sni=你的域名&fp=chrome&pbk=<公钥>&sid=<shortId>&type=tcp&flow=xtls-rprx-vision#REALITY-你的域名
```

重跑不会更换 uuid / 私钥 / shortId，已发出的链接继续有效。

### 8. 节点命名与 Clash 配置

执行过程中会问一次节点名称：

```
请输入节点名称（客户端里显示的名字，如 HK-1；留空则用域名）: HK-1
```

生成的客户端节点名就是 `HK-1-HY2` 与 `HK-1-REALITY`，分享链接的备注名同步（`hysteria2://…#HK-1-HY2`、`vless://…#HK-1-REALITY`）。名称会写进 `/var/lib/node-init/state.json`，之后 `--check` 显示的链接也用这个名字。

### 9. Clash / Mihomo 客户端配置

脚本执行结束会额外生成一份可直接使用的客户端配置：

```
/root/mihomo.yaml
```

内容包含当前已部署的全部节点（`<名称>-HY2` 与 `<名称>-REALITY`，两者都在时自动组成 `PROXY` 选择组），`mixed-port: 7890`，局域网直连规则。需要 **mihomo / Clash.Meta 内核**（Clash 原版不支持 hysteria2 与 vless-reality）。

```bash
# 拷到本地后用 mihomo 内核客户端加载（Clash Verge Rev / Mihomo Party / OpenClash 等）
scp root@你的服务器:/root/mihomo.yaml ./mihomo.yaml
```

重跑脚本会覆盖这个文件，但节点凭据不变（uuid/私钥/shortId/密码都沿用），已导入的客户端不用改。

> 兼容性：脚本固定安装 **Xray v25.12.8**。Xray 26.x 的 REALITY 改用 X25519MLKEM768（后量子混合密钥交换），mihomo 客户端尚未支持，会报 `REALITY authentication failed` —— 所以这里特意锁版本。生成的两条节点已用 mihomo 1.19.36、sing-box 1.14、Xray 26 客户端实测可用。

### 注意事项

- 需要 root（`--check`、`--dry-run` 除外）；目标系统 Debian / Ubuntu + systemd。
- 域名需先解析到本机，否则 Let's Encrypt 签发会失败。
- 重复执行不会更换 hysteria2 密码，已发出的客户端链接继续有效。
- 被覆盖的配置一律先备份为 `*.bak.<时间戳>`；不改防火墙、不改 SSH。
- 执行结束后会自动检测服务与端口并列出摘要，异常时以非 0 退出。

## License

[MIT](LICENSE)
