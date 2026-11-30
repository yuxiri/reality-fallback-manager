# 测试与验证

## 2026-11-30 实测

使用独立的 AMD64 WSL2 Linux 环境运行实际 systemd、发行版 Nginx 和本地测试 CA。Nginx 的常规实例也在测试环境中启动，以验证两者共存。测试只访问当前环境内的服务及公共软件包仓库。

| 环境 | 静态或集成结果 |
| --- | --- |
| Bash、ShellCheck 0.10.0 | 通过 Bash 语法及含 sourced 文件的 ShellCheck 检查 |
| Python 标准库 | 7 个单元测试通过 |
| Debian 11 AMD64 | 通过 systemd 集成及 ACME 替身测试。软件包来自 Debian 官方归档 |
| Debian 12 AMD64 | 通过 systemd 集成及 ACME 替身测试 |
| Debian 13 AMD64 | 通过 systemd 集成、ACME 替身及真实 Xray 端到端测试 |
| Ubuntu 22.04 AMD64 | 通过 systemd 集成及 ACME 替身测试 |
| Ubuntu 24.04 AMD64 | 通过 systemd 集成及 ACME 替身测试 |

systemd 集成测试验证首次及重复安装、包默认 Nginx 启动保护、端口冲突、现有 Nginx 配置和进程共存、双栈 TLS 1.3 及实际 HTTP/2 GET、SNI 和 Host 拒绝、HTTP 方法和请求体限制、TCP/HTTP 并发、请求速率与响应限速、集中 ACL、流量日志与轮转、备份恢复、换证平滑重载、失败及 SIGKILL 回滚、版本升级及失败回滚、保留数据及完整卸载。ACME 替身测试先确认系统 Certbot 可以加载 Cloudflare 插件，再模拟首次签发、续期、dry-run、失败告警和 Token 输出隔离。

在 Debian 13 上使用 Xray v26.11.9，Xray 入口通过普通 TLS 返回约 32 KiB 的回落页。开启实验用回落限速时，同一页直接访问约 0.054 秒，经未认证回落约 7.279 秒。有效的 VLESS REALITY 客户端经相同入口取回约 256 KiB 的完整测试对象，用时约 0.005 秒。这是同机实验结果。回落测试启用的 Xray 限速属于单连接、分方向的限制。

## 验证范围

ARM64 纳入 GitHub Actions 矩阵。GitHub Actions 工作流已在本地解析，尚无远程运行记录。真实 Cloudflare DNS-01 和 Let's Encrypt 签发、3x-ui 界面及订阅同步、跨 VPS 或跨区域链路，以及 vnStat 实际网卡和账单数据仍需对应环境验证。vnStat 月度 JSON 的解析已通过本地单元测试。

Debian 11 的 Nginx 1.18 在 systemd 沙箱中可能提示无法打开发行版默认 error.log。项目使用独立日志路径，配置验证和服务启动已实测通过。

## 重跑

静态检查需要 ShellCheck、Bash 和 Python 3。

```bash
bash tests/static.sh
```

集成测试在独立、可销毁、有 systemd 的 Linux 测试环境中运行。脚本会安装依赖、创建临时 CA 并修改测试环境信任库。ACME 替身仅在测试期间临时替换该环境的 Certbot 可执行文件，并在退出时恢复。使用 CI 中校验过摘要的 Xray 文件。请勿在生产节点运行此测试脚本。

```bash
sudo touch /etc/rfm-test-environment
sudo env RFM_TEST_ACME=1 bash tests/integration.sh
sudo env RFM_TEST_ACME=1 RFM_TEST_XRAY=/path/to/verified/xray bash tests/integration.sh
```

真实 DNS-01 用自己管理的测试域名与最小权限 Token，先按 [Cloudflare 指南](cloudflare.md) 签发测试证书，再对生产证书执行 `rfm cert dry-run`。实际 3x-ui 和跨机链路按 [Xray 指南](xray.md) 从每个节点独立验证。预算和流量告警按 [运维手册](operations.md) 在测试网卡上与 vnStat 原始账本比对。
