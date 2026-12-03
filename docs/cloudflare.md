# Cloudflare DNS-01 与证书续期

域名已直连 VPS 且公网 TCP 80 可用时，可在安装向导选择 [HTTP-01 自动签发](../README.md#本地部署)。本页适用于使用 Cloudflare DNS-01 的站点。

1. 在 Cloudflare 控制台的个人资料中进入 API Tokens，创建自定义 Token。
2. 添加 **Zone → DNS → Edit**，资源选 **Include → Specific zone**，只添加证书所在的 DNS 区域。这是 Certbot 插件推荐的权限范围。如果组织策略限制区域查找，检查 Cloudflare 错误并仅在确有需要时为同一区域补充 Zone Read。
3. 可按实际固定出口限制 Token 的使用 IP。Token 过期前安排替换。每个独立管理边界使用独立 Token。[Certbot Cloudflare 插件文档](https://certbot-dns-cloudflare.readthedocs.io/en/stable/)
4. 使用 root 下的受控编辑器或现有秘密管理系统写入仅 root 可读的文件。使用以下命令创建空文件，再编辑内容。

```bash
sudo install -m 0600 /dev/null /root/rfm-cloudflare.ini
sudoedit /root/rfm-cloudflare.ini
```

文件仅含一行，将占位文本替换为真实 Token。

```ini
dns_cloudflare_api_token = REPLACE_IN_THE_EDITOR
```

安装时传入文件路径。

```bash
sudo bash install.sh --config config/local.example.conf --credentials-file /root/rfm-cloudflare.ini
sudo rfm cert status
sudo rfm cert renew
```

安装器将 Token 保存在独立、仅 root 可读的证书环境。后续换 Token 使用 `sudo rfm cert credentials --file /root/rfm-cloudflare.ini`。首次使用 Let’s Encrypt ECDSA P-256。DNS-01 通过 `_acme-challenge` TXT 验证。站点可没有 A/AAAA，公网 80 可以关闭。集中模式连接名称需直达服务器或 VPN。若名称在 Cloudflare 管理，应使用 DNS-only 或单独的直连名称。

## 演练与运行

用配置 `STAGING=1` 和独立测试域名做首次演练。测试 CA 不在公开信任库中。验证测试证书可用 `rfm test --ca-file /path/to/staging-roots.pem`。切换生产用 `rfm configure --staging 0 --credentials-file /root/rfm-cloudflare.ini`，两套环境凭据和证书各自保存。针对生产已签证书，`sudo rfm cert dry-run` 发起 ACME 演练，运行证书保持原样。

计划任务每天尝试两次，Certbot 判断是否到期。RFM 验证新证书的域名、链、有效期及私钥，再验证 Nginx 并平滑重载。失败后现有快照继续提供服务。失败告警写入系统日志，可接入现有告警平台。查看 `journalctl -u reality-fallback-manager-renew.service` 或 `journalctl -t rfm`。RFM 丢弃 Certbot 原始输出和常规调试日志。

已有证书用手动模式，提供完整证书链和 root 控制的私钥。外部 ACME 客户端可在更新两个文件后执行 `sudo rfm cert sync`。RFM 计时器也会定期检查文件。手动模式本身不调用 ACME。
