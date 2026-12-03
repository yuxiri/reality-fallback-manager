# REALITY Fallback Manager

RFM manages a dedicated static HTTPS Target for Xray or 3x-ui VLESS REALITY inbounds. Local mode defaults to `127.0.0.1:8443`. Central mode supports source allowlists and dual-stack listeners. The isolated systemd-managed Nginx instance serves a small static page over TLS 1.3 and HTTP/2.

**Version 0.1.4** · MIT · [中文](README.md) · [Verification](docs/verification.md)

## One-command GitHub install

Run the following in a Linux terminal with `curl` installed. The installer requests sudo if needed after verifying the package.

```bash
rfm_bootstrap=$(curl -fsSL -H 'Accept: application/vnd.github.raw+json' 'https://api.github.com/repos/yuxiri/reality-fallback-manager/contents/bootstrap.sh?ref=main') && bash -c "$rfm_bootstrap" --
```

The bootstrap verifies the archive against its embedded SHA-256 and starts the interactive installer. Append `--update` to update an existing installation.

Select **HTTP-01** if your domain already resolves to the VPS and public TCP 80 is reachable and free during issuance and renewal. The contact email is optional. For unattended installation use `sudo bash install.sh --domain site.example.com --cert-mode http-01`.

## Install from the local distribution

The intended platforms are Debian 11/12/13 and Ubuntu 22.04/24.04, with systemd on AMD64 or ARM64. See verification results for the tested environments. Copy the archive and checksum file to Linux and compare the digest with the value from your distribution channel.

```bash
sha256sum -c reality-fallback-manager.tar.gz.sha256
tar -xzf reality-fallback-manager.tar.gz
cd reality-fallback-manager
sudo env RFM_LANG=en bash install.sh
```

The same installer works from the project source directory. The installed menu is available with `sudo env RFM_LANG=en rfm`.

For unattended local installation, edit `DOMAIN` and `EMAIL` in a copy of [the local example](config/local.example.conf). Create a Cloudflare token scoped to DNS Edit in the required zone. Write only `dns_cloudflare_api_token = YOUR_TOKEN` to a root-owned mode-0600 file using a private editor or secret manager. Pass the path to the installer.

```bash
sudo bash install.sh --config /root/rfm-local.conf --credentials-file /root/rfm-cloudflare.ini
sudo rfm test
sudo rfm suggest
```

To reuse a certificate, use `--cert-mode manual --cert-file /absolute/fullchain.pem --key-file /absolute/privkey.pem`. RFM validates the chain against the system trust store, checks the domain and key, and copies them into a protected snapshot. After the external renewer changes both files, run `sudo rfm cert sync`.

For a certificate issued on the same server by 3x-ui, select **4. Reuse 3x-ui certificate** to use the standard files under `/root/cert/<domain>/`. The 3x-ui ACME client continues to handle renewal. RFM checks the files with its certificate maintenance timer. [3x-ui certificate guide](https://github.com/MHSanaei/3x-ui/blob/main/docs/content/docs/en/config/ssl-certificates.mdx)

For central installation, edit [the central template](config/central.example.conf). Supply reachable bind addresses, a direct or VPN Target hostname, and each node's real IPv4/IPv6 egress addresses or CIDRs. The SNI name can differ from the hostname used to dial. Central mode increases handshake latency by the additional RTT and introduces a shared failure point. Test from every node:

```bash
bash rfm.sh test --host origin.example.com --port 8443 --sni site.example.com
```

## Configure Xray or 3x-ui

| Field | Example |
| --- | --- |
| Target / Dest | `127.0.0.1:8443` locally, or `origin.example.com:8443` centrally |
| Server Names / Client SNI | `site.example.com` |
| Xver | `0` |
| Client connection address and port | Existing Xray node inbound address and port |

Keep the matching credentials and flow in the client and server. Use `[IPv6]:port` for IPv6 Targets. Measure a regular HTTPS request through the public Xray inbound and a valid VLESS connection. Xray v25.6.8 introduced optional directional fallback limits per connection. The core still needs a reachable Target when establishing valid connections. See source references and configuration examples in [the Xray guide](docs/xray.md).

## Operate

```bash
sudo rfm status
sudo rfm doctor
sudo rfm traffic
sudo rfm traffic --logs http
sudo rfm configure --set HTTP_GLOBAL=30 --page tech
sudo rfm cert status
sudo rfm cert renew
sudo rfm backup create /root/rfm-settings.tar.gz
sudo rfm backup restore /root/rfm-settings.tar.gz
sudo rfm update --archive /root/reality-fallback-manager.tar.gz --sha256 VERIFIED_DIGEST
sudo rfm uninstall --keep-data
```

Configuration uses `KEY=VALUE`, with literal values. Options override config files, which override the active settings. Backups contain site settings and the page. Certificates, ACME accounts and token files remain in the protected project state. `--purge` removes that state after an uninstall. Source certificates, distribution packages and existing node configurations are managed separately.

RFM limits TCP concurrency and HTTP request rate, concurrency and per-response speed. Central ACLs use the direct peer address. Local mode sees loopback for connections from Xray, so it uses aggregate keys. Logs distinguish HTTP response bytes and TCP/TLS payload. Interface usage is available through optional vnStat; hosting invoices can use different accounting. These application-level limits leave upstream link saturation possible.

[Operations and troubleshooting](docs/operations.md) · [Cloudflare instructions](docs/cloudflare.md) · [Testing](docs/verification.md) · [Release workflow](docs/releasing.md) · [Security](SECURITY.md) · [MIT](LICENSE)
