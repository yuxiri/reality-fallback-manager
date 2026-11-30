# Xray / 3x-ui 集成

本地模式运行 `sudo rfm test`。集中模式应从白名单内的真实出站地址测试：`rfm test --host origin.example.com --port 8443 --sni site.example.com`。该命令验证证书链、域名、TLS 1.3 和 ALPN，并在 curl 支持 HTTP/2 时发起实际 GET。

## 3x-ui 示例

以现有 VLESS + REALITY 入站为例。先用面板备份并记录原值。面板可能把 Target 写作 Dest。当前面板源码可核对字段名称与可用的回落限速选项。[3x-ui REALITY 配置模型](https://github.com/MHSanaei/3x-ui/blob/main/frontend/src/schemas/protocols/security/reality.ts)

| 字段 | 本地模式 | 集中式模式 |
| --- | --- | --- |
| Target / Dest | `127.0.0.1:8443` | `origin.example.com:8443` |
| Server Names | `site.example.com` | `site.example.com` |
| Xver | `0` | `0` |
| 客户端地址与端口 | 原 Xray 节点地址及入站端口 | 同左 |
| 客户端 SNI / serverName | `site.example.com` | 同左 |

IPv6 Target 使用 `[2001:db8::25]:8443`。RFM 的对外监听直接接收 TLS，Xray 使用 Xver 0。继续使用原节点的 UUID、公钥、Short ID 和流控方式，保持两端一致。RAW + VLESS Vision 通常用 `xtls-rprx-vision` 和支持的指纹，例如 `chrome`。旧核心可能使用 `dest` 和 `publicKey`，新核心的客户端可使用 `password`。面板没有回落限速栏时，使用 RFM 的默认限制，避免直接编辑面板数据库。

在节点外的测试机上，用信任站点证书的 HTTP 客户端向**节点入站端口**发送普通 TLS GET。

```bash
curl --http2 --connect-to site.example.com:443:NODE_IP:443 https://site.example.com/
```

页面应与 Target 一致。用正常 VLESS 客户端通过同一入站访问你控制的测试网站，确认认证后的出站和大对象传输。支持的核心可用 `xray tls ping site.example.com` 检查目标 TLS 特性。若域名没有 A/AAAA，使用显式连接端点的测试方式。Xray 启动阶段可能主动探测 Target，分别记录首次就绪时间和稳定状态。

## 回落语义与版本

回落 token bucket 最早出现在稳定版 [Xray-core v25.6.8](https://github.com/XTLS/Xray-core/releases/tag/v25.6.8)，引入记录见 [#4553](https://github.com/XTLS/Xray-core/pull/4553)。[Xray 配置构建](https://github.com/XTLS/Xray-core/blob/main/infra/conf/transport_internet.go) 读取字段，[REALITY 适配代码](https://github.com/XTLS/Xray-core/blob/main/transport/internet/reality/config.go) 转给 [REALITY 服务实现](https://github.com/XTLS/REALITY/blob/main/tls.go)。

- `limitFallbackUpload` 从未认证客户端到 Target。 `limitFallbackDownload` 从 Target 到未认证客户端。两个方向各有自己的桶，每条回落连接单独计量。
- `afterBytes` 为跳过计量的字节阈值。实现以 Read 批次判断，跨阈值的整个批次可能先通过。初始镜像的 ClientHello 和下行预读缓冲也可能先通过。
- `bytesPerSec` 为可持续补充速率，单位 B/s。为 0 时该方向关闭限速。
- `burstBytesPerSec` 在所核对源码中作为桶容量（字节）。桶一开始有余额，实际容量至少为 `bytesPerSec`。设为 0 仍有此最小容量。对早期核心，按该版本依赖的 REALITY 源码复核细节。
- 认证成功后的 VLESS 转发不经上述回落复制路径。核心仍会连接 Target 并使用握手记录，因此 Target 宕机、ACL 配错或 TCP 限制耗尽可能影响正常连接的建立。
- 独立目标的页面很小，初始部署建议两方向的 `bytesPerSec` 均为 0。确有需要时按实测握手开销、网页大小及客户端体验调试。官方文档提示启用回落限速会形成协议指纹。[XTLS 官方 REALITY 文档](https://xtls.github.io/en/config/transports/reality.html)

可选实验配置位于 `streamSettings.realitySettings`。

```json
{
  "limitFallbackUpload": {"afterBytes": 16384, "bytesPerSec": 8192, "burstBytesPerSec": 16384},
  "limitFallbackDownload": {"afterBytes": 16384, "bytesPerSec": 16384, "burstBytesPerSec": 32768}
}
```

回滚时在面板还原 Target、Server Names 和 Xver，然后同步测试客户端 SNI。站点可独立通过 `rfm backup restore` 恢复。
