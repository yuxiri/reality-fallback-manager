# REALITY Fallback Manager

RFM 在 Debian 和 Ubuntu 上安装、管理独立的静态 HTTPS Target，供 Xray / 3x-ui 的 VLESS REALITY 入站使用。本地模式默认监听 `127.0.0.1:8443`。集中模式可使用双栈和多节点来源白名单。两种模式都提供 TLS 1.3、HTTP/2、小体积静态页面和独立 systemd 服务。

**版本 0.1.4** · MIT · [English](README_EN.md) · [测试与验证](docs/verification.md)

## GitHub 一键安装

在 Linux 终端执行以下命令。下载安装包只需要 `curl` 和网络连接。下载和校验完成后，安装器会在需要时请求 sudo 权限。

```bash
rfm_bootstrap=$(curl -fsSL -H 'Accept: application/vnd.github.raw+json' 'https://api.github.com/repos/yuxiri/reality-fallback-manager/contents/bootstrap.sh?ref=main') && bash -c "$rfm_bootstrap" --
```

脚本从 [dist 分支](https://github.com/yuxiri/reality-fallback-manager/tree/dist/v0.1.4) 下载安装包，经 SHA-256 校验后打开安装向导。已经安装的用户在上述命令末尾加 `--update` 即可更新。

## 离线安装

支持 Debian 11/12/13、Ubuntu 22.04/24.04 的 AMD64 与 ARM64。请使用有 systemd 的 Linux 主机。验证覆盖见测试报告。发行版包提供 Nginx、OpenSSL、Python 3、logrotate、curl、iproute2 和可选 Certbot；项目没有管理面板或额外常驻数据库。

从本地发布压缩包安装。将压缩包及同目录的 SHA-256 校验文件复制到 Linux，核对交付渠道提供的摘要。

```bash
sha256sum -c reality-fallback-manager.tar.gz.sha256
tar -xzf reality-fallback-manager.tar.gz
cd reality-fallback-manager
sudo bash install.sh
```

已有源码可以直接进入项目根目录执行同一个 `install.sh`。安装后用 `sudo rfm` 打开中文菜单，或用 `sudo env RFM_LANG=en rfm` 打开英文菜单。安装脚本和 CLI 支持批量分发后用相同配置重复执行。

### 本地部署

域名已指向 VPS 时，直接在安装向导选 **1. 自动签发 HTTP-01**。用 A 记录指向公网 IPv4。有可用的公网 IPv6 再添加 AAAA。公网 TCP 80 必须可达，签发和自动续期时该端口需要空闲。Certbot 临时监听 80，回落站点使用自己的端口，Xray 继续使用 443。邮箱选填，留空直接按回车。 [Let’s Encrypt 验证说明](https://letsencrypt.org/docs/challenge-types/)

无人值守安装使用 `sudo bash install.sh --domain site.example.com --cert-mode http-01`。已有站点先升级工具，再用 `sudo rfm configure --cert-mode http-01 --email '' --cert-file '' --key-file '' --staging 0` 切换。

公网 80 不能用于验证时，可在向导选择 Cloudflare DNS-01。自动签发使用 [Cloudflare 域名级 Token](docs/cloudflare.md)。复制示例后修改域名与邮箱。

```bash
cp config/local.example.conf local.conf
# Edit DOMAIN and EMAIL in local.conf.
sudo bash install.sh --config local.conf --credentials-file /root/rfm-cloudflare.ini
sudo rfm test
sudo rfm suggest
```

用已有证书也可一次安装。

如果 3x-ui 已在同一台 VPS 为该域名签发证书，向导可以选 **4. 复用 3x-ui 证书**。RFM 使用 `/root/cert/域名/fullchain.pem` 和 `privkey.pem`，续期仍由 3x-ui 的 ACME 客户端负责。保存新证书后，RFM 的证书维护计时器会同步，也可以手动运行 `sudo rfm cert sync`。 [3x-ui 证书指南](https://github.com/MHSanaei/3x-ui/blob/main/docs/content/docs/en/config/ssl-certificates.mdx)

```bash
sudo bash install.sh --domain site.example.com --cert-mode manual \
  --cert-file /etc/letsencrypt/live/site.example.com/fullchain.pem \
  --key-file /etc/letsencrypt/live/site.example.com/privkey.pem
```

本地 Target 拨号走回环，不增加 VPS 与远端 Target 之间的传输。客户端与 Xray 入站之间的回落流量仍使用公网链路。若需要回环 IPv6，可设置 `LISTEN=127.0.0.1,::1`，或将 `::1` 放第一项让建议输出使用 IPv6。

### 集中部署

编辑 [集中模式示例](config/central.example.conf)。用可达的 Origin/VPN 地址和各节点真实出口替换占位值。若 IPv6 由主机禁用，移除 IPv6 监听。通过配置文件改用 Cloudflare 时，清空 `CERT_FILE` 和 `KEY_FILE`，填入 `EMAIL` 并传入凭据文件。

```bash
cp config/central.example.conf central.conf
# Edit DOMAIN, TARGET_HOST, ALLOW and the certificate paths.
sudo bash install.sh --config central.conf
# Run from each Xray node, from its expected egress address.
bash rfm.sh test --host origin.example.com --port 8443 --sni site.example.com
```

对外监听上的 ACL 允许配置的 IPv4/IPv6 地址或 CIDR，在 TLS 后端前生效。测试前检查云防火墙、NAT 及真实出站地址，明确允许各节点连接该端口。集中目标是这些节点的共享故障点，额外 RTT 会进入握手路径。跨地区部署可建独立的亚洲、欧洲、美洲实例，各自设置 DNS 名、证书和白名单。接入后用 [3x-ui 参数示例](docs/xray.md) 手动更新各节点。

## 日常管理

```bash
sudo rfm status
sudo rfm doctor
sudo rfm traffic
sudo rfm traffic --logs tcp
sudo rfm configure --page japanese
sudo rfm configure --set HTTP_GLOBAL=30 --set TCP_GLOBAL=80
sudo rfm configure --html /root/site.html
sudo rfm cert renew
sudo rfm backup create /root/rfm-config.tar.gz
sudo rfm backup restore /root/rfm-config.tar.gz
sudo rfm uninstall --keep-data
```

打开 `rfm --help` 查看所有命令。配置是 UTF-8 的 `KEY=VALUE` 文本，不需要引号，不执行 Shell。层级为内置默认 → 已部署值 → 指定文件 → CLI 覆盖。备份恢复从默认值重新应用归档。完全卸载用 `--purge`，范围见 [运维手册](docs/operations.md)。

## 节点与流量

部署结果会给出 Target、Server Names、Xver 0 和客户端同步项，详见 [Xray/3x-ui 参数与限速源码](docs/xray.md)。HTTP 请求数、HTTP 响应字节、TCP/TLS 应用负载和可选网卡账本分别统计。独立 TCP/HTTP 聚合前置限制、无外部资源的页面和非预期 SNI 拒绝可降低滥用成本。真实互联网入站仍可能在前置限制生效前消耗带宽。具体边界和排查方法见 [运维手册](docs/operations.md)。

## 目录

| 目录 | 内容 |
| --- | --- |
| `lib/` | Bash 管理逻辑与 Python 标准库辅助程序 |
| `config/`、`templates/`、`systemd/` | 默认值、部署示例、内置页面和服务单元 |
| `tests/` | 单元、systemd 集成和 Xray 端到端测试 |
| `docs/` | 安装运维、Cloudflare、3x-ui、验证与发布 |
| `scripts/`、`.github/workflows/` | 发布打包和 CI |

参阅 [发布流程](docs/releasing.md)、[变更日志](CHANGELOG.md)、[安全问题反馈](SECURITY.md) 和 [许可证](LICENSE)。
