# 运维与故障排查

## 布局与选型

项目使用发行版 Nginx。它可以在单一主进程和单一 worker 中运行 stream 和 HTTPS，覆盖 TLS 预读、ACL、HTTP/2、请求限制和可靠平滑重载。Caddy 可配置静态 TLS，但常用二进制缺少这里依赖的 TCP 预读与白名单组合。lighttpd 可作为 HTTPS 静态服务，前置 TCP 限制仍需独立实现。项目用标准发行版安全更新来维护 Nginx、OpenSSL 和 Certbot。

Debian 11 已于 2026-08-31 结束官方 LTS。需要保留 Debian 11 时，由管理员维护可用的软件源和适用的安全更新来源。CI 中的 Debian 11 兼容环境使用官方归档。生产节点维护应优先使用仍有安全更新的发行版。[Debian LTS 公告](https://www.debian.org/News/2026/20260831)

| 路径 | 用途 |
| --- | --- |
| `/usr/local/sbin/rfm` | 管理命令 |
| `/opt/reality-fallback-manager/` | 版本与当前管理工具 |
| `/var/lib/reality-fallback-manager/active` | 原子切换的当前配置、页面及证书快照 |
| `/var/lib/reality-fallback-manager/acme/` | root 专用的证书账户、源证书与凭据 |
| `/var/log/reality-fallback-manager/` | root 可读的独立 TCP 与 HTTP 访问日志 |
| `/run/reality-fallback-manager/` | systemd 管理的私有 UNIX sockets、临时文件与 PID |
| `/etc/systemd/system/reality-fallback-manager*` | 项目专用单元 |

首次补装发行版 Nginx 时，安装器暂时 mask 原本不存在的发行版 Nginx 默认服务，随后禁用默认服务的开机启动并移除 RFM 自己创建的 mask。现有运行实例的配置和启用状态保持原样。安装器检测依赖若会升级或卸载既有软件包，会提示本机管理员维护依赖后重试。项目服务更新前会验证语法，启动或平滑重载后会校验私有 TLS 站点的活跃代、证书和页面。更改同端口的通配监听与具体绑定如果发生自有 socket 冲突，可先切换至空闲端口，完成地址修改后再换回并同步节点。

## 流量边界

| 层 | 控制 | 范围 |
| --- | --- | --- |
| TCP | `TCP_GLOBAL` 默认 96，集中模式 `TCP_SOURCE` 默认 24 | RFM listener 上的已接收会话，包括等待 ClientHello 的会话。白名单在 TLS 后端前生效。SYN、内核队列和上游带宽仍有独立开销 |
| TCP/TLS | `HEADER_TIMEOUT` 默认 8 秒，`IDLE_TIMEOUT` 默认 20 秒 | ClientHello 预读、HTTP 头用前者，stream 转发空闲和 HTTP 写入间隔用后者。Nginx HTTP 的握手等待使用 header timeout。最大 ClientHello 预读缓冲 16 KiB |
| HTTP | `HTTP_GLOBAL` 默认 40 r/s，`HTTP_SOURCE` 默认 10 r/s，`HTTP_BURST` 默认 16 | 按实例 / 集中模式直接来源的共享区计量。格式异常、错误 SNI 或 Host 可能在该阶段前已拒绝 |
| HTTP | `HTTP_CONN_GLOBAL` 默认 48，`HTTP_CONN_SOURCE` 默认 12 | 请求头处理后进入限制。HTTP/2 并发请求分别计数，单 TCP 会话最多协商 16 个活动流 |
| HTTP | `RESPONSE_BPS` 默认 16384 | Nginx 每请求响应发送速率。单独的请求可各自使用额度。TLS/TCP 开销及短小响应存在计时误差 |
| 网卡 | vnStat 可选 | 反映整块网卡全部业务，按系统本地时区用日/月账本统计 |
| Xray | 两个可选的回落 token bucket | 未通过认证的转发路径，详见 [Xray 指南](xray.md) |

本地模式看到 Xray 回环地址，来源限额只在集中模式启用。集中模式识别的是远程节点地址，NAT 后的多个节点共享其来源限额。Nginx 记录的 TCP 字节涵盖进入 stream 的 TLS 数据，忽略内核包头、重传、SYN 和其他链路流量。HTTP 响应体字节与网卡计数有不同含义。跨地区集中部署增加每个节点到后端的承载，计算费用时应检查节点、后端及服务商的计费口径。

真正跨连接的字节速率控制需要由网络层实施。例如 tc 可在专用接口或独立流量类上整形，nftables 可对分类流量设定速率和丢弃规则。共享队列、回环、双栈、容器 NAT 与 ingress 的行为不同，规则必须根据拓扑设计、从 SSH 之外具备控制路径并能回滚。RFM 没有自动写入 tc/nftables。主机的防火墙和上游 DDoS 产品可以补充边界防护，饱和和服务商计费仍取决于真实入站流量。

## 异常定位

1. 用 `sudo rfm status`、`sudo rfm traffic` 及 `sudo rfm traffic --logs tcp` 查看连接、资源、TCP/HTTP 字节和异常状态。TCP 403 通常是 ACL，503 常为会话限制，502 可能是预期的错误 SNI 拒绝，也可能是私有后端不可达。HTTP 429 检查请求或并发额度，421 检查 Host。
2. 用 `sudo rfm doctor` 查看路由、DNS、监听和现有服务，检查 `journalctl -u reality-fallback-manager.service`。安装时的地址族探测基于本机路由表，端到端通过 `rfm test` 从你的节点验证。
3. 集中模式测试目标 TCP 和 SNI，确认 DNS 指向直连 Origin/VPN 地址，实际出口在白名单。白名单包含所有符合 CIDR 的机器，建议使用每节点 /32 或 /128。`rfm configure --allow CIDR1,CIDR2` 会替换整份远端白名单。RFM 会自动放行明确配置为监听地址的回环 IP，同机 Xray 可继续使用该回环地址。
4. 比对 Xray 节点与后端网卡的增量。在异常窗口检查 Xray 的普通代理总流量、RFM TCP 字节，以及是否存在大量没有进入 HTTP 层的连接。谨慎在流量高峰收紧 TCP 参数，以免影响新的认证握手。
5. 对 TLS 失败，先确认域名、完整链、时钟、证书来源文件及信任库，再测试 TLS 版本与 ALPN。证书续期告警查看 `journalctl -t rfm`。

访问日志记录时间、直接来源、状态、字节、时长和 HTTP 限制结果，不记录 URL、头值或请求体。异常级别的 Nginx 运行诊断走 systemd journal。每分钟检查轮转，达到 4 MiB 或跨日后压缩轮转，保留最多 35 份/类；两次检查之间可超过 4 MiB，轮转频繁时月统计只覆盖仍保留的日志。HTTP/TCP 的当前文件和轮转文件均参与统计。若有隐私保留政策，可在系统层限制访问和保留期。

可选网卡预算示例，在先由管理员安装并初始化 vnStat 2.x 后配置：

```bash
sudo rfm configure --set VNSTAT_IFACE=eth0 --set BUDGET_GB=500 --set BUDGET_PERCENT=80
sudo rfm traffic
journalctl -t rfm
```

预算按十进制 GB 计量，达到阈值时按月、网卡和阈值告警，不会关闭服务。

## 备份、恢复、迁移与卸载

`sudo rfm backup create /root/rfm-config.tar.gz` 导出有效设置及网页，模式为 0600。导入之前准备归档内证书路径所需的文件，或通过 `--cert-file`、`--key-file` 覆盖。跨机恢复 ACME 需单独提供区域凭据文件或恢复受控的 ACME 数据目录。重部署时先执行安装，再运行 `rfm backup restore`，也可从源码执行 `sudo bash rfm.sh backup restore /root/rfm-config.tar.gz ...`。

完整灾备需要在备份窗口额外保存 `/var/lib/reality-fallback-manager/`，加密保存且保留权限；这里有账号、Token 与私钥。将归档和当前版本摘要分开保存。恢复到干净主机前检查绑定及证书路径，保留旧主机 TCP/443 的回退方案。

用 `sudo rfm uninstall --keep-data` 卸载服务和工具并保留项目数据、证书及日志。用 `--purge` 一并删除项目管理的数据。外部证书和网页、发行版软件包、现有防火墙及节点设置由管理员独立管理。安装与卸载不负责撤销已经签发的证书。
