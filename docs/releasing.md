# 打包与维护

将源码保存到自己的版本库。GitHub Actions 在 PR、常规推送或手动触发时执行静态和隔离集成测试，详见工作流。标签 `vMAJOR.MINOR.PATCH` 必须与 `VERSION` 匹配。打包工作流会生成供维护者下载的 Actions artifacts。选择已通过 CI 的包，在有明确发布授权时由维护者将两个文件附到正式发布。当前交付通过本地归档安装。

```bash
bash tests/static.sh
bash scripts/package.sh ./build
(cd build && sha256sum -c reality-fallback-manager.tar.gz.sha256)
```

升级前备份并核对可信渠道提供的 SHA-256。归档一旦发布即保持版本内容固定，下一次变更递增 `VERSION`。

```bash
sudo rfm backup create /root/rfm-before-update.tar.gz
sudo rfm update --archive ./build/reality-fallback-manager.tar.gz --sha256 VERIFIED_DIGEST
sudo rfm update --rollback
```

自有仓库已经有稳定 Release 和同名两个发布资产时，可用 `sudo rfm update --repo OWNER/REPO`，或追加 `--version 0.1.0`。使用真实的仓库名。GitHub 下载受 HTTPS 和校验文件保护，摘要不构成独立签名，应从独立可信渠道核对。本地首次固定版本安装选择对应版本的发布归档，检查解包后的 `VERSION`，再执行 `install.sh`。

当前私有仓库的一键初装从 `dist` 分支取下载包。维护时在该分支的新版本目录 `vMAJOR.MINOR.PATCH/` 增加安装包与 SHA-256 文件，保留历史版本内容。验证两个文件后再调整 `bootstrap.sh` 中的默认版本与摘要。独立指定其他版本时，同时传入受信任的 `--sha256` 值。

维护时更新发行版 Nginx、OpenSSL、Certbot 和 Xray，重新测试实际节点版本。变更默认值应验证旧配置的平滑安装；变更 systemd 沙箱属性后，在维护窗口重启服务以应用新的运行环境。新增归档格式和配置项时验证前一版的兼容性和回滚路径。证书过期和预算告警可由既有系统日志告警收集。
