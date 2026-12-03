#!/usr/bin/env python3
"""Validated configuration, socket probes and statistics for the Bash CLI."""

import collections
import contextlib
import datetime as dt
import gzip
import http.client
import ipaddress
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import socket
import stat
import ssl
import sys
import tarfile
import time

DOMAIN_LABEL = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
DOMAIN_RE = re.compile(rf"(?:{DOMAIN_LABEL}\.)+{DOMAIN_LABEL}", re.ASCII)
BOUNDS = {
    "PORT": (1, 65535), "STAGING": (0, 1), "PROPAGATION": (10, 900),
    "TCP_GLOBAL": (1, 240), "TCP_SOURCE": (1, 240),
    "HTTP_GLOBAL": (1, 10000), "HTTP_SOURCE": (1, 10000),
    "HTTP_BURST": (0, 10000), "HTTP_CONN_GLOBAL": (1, 240),
    "HTTP_CONN_SOURCE": (1, 240), "RESPONSE_BPS": (128, 10485760),
    "HEADER_TIMEOUT": (2, 60), "IDLE_TIMEOUT": (3, 120),
    "BUDGET_GB": (0, 1000000), "BUDGET_PERCENT": (1, 100),
}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def domain(value):
    value = value.lower()
    require(len(value) <= 253 and DOMAIN_RE.fullmatch(value), "域名须使用完整 DNS 名称，国际域名请使用 Punycode。")
    return value


def ip_literal(value):
    require("[" not in value and "]" not in value and "%" not in value, "IP 地址使用无方括号、无作用域的格式。")
    parsed = ipaddress.ip_address(value)
    require(not parsed.is_multicast and not getattr(parsed, "ipv4_mapped", None), "拒绝多播及 IPv4 映射地址。")
    return parsed


def endpoint(value):
    try:
        address = ip_literal(value)
    except ValueError:
        return domain(value)
    require(not address.is_unspecified, "Target 地址不能是通配地址。")
    return str(address)


def validate(path):
    c = dict(line.split("=", 1) for line in Path(path).read_text(encoding="utf-8").splitlines())
    require(c["MODE"] in ("local", "central"), "MODE 应为 local 或 central。")
    c["DOMAIN"] = domain(c["DOMAIN"])
    original = c["LISTEN"].split(",")
    require(1 <= len(original) <= 8, "LISTEN 须包含 1 至 8 个逗号分隔的 IP。")
    addresses = [ip_literal(x) for x in original]
    require(len(set(addresses)) == len(addresses), "LISTEN 包含重复地址。")
    for address in addresses:
        if address.is_unspecified:
            require(sum(x.version == address.version for x in addresses) == 1, "同一地址族不能同时使用通配地址和指定地址。")
    c["LISTEN"] = ",".join(map(str, addresses))
    if c["MODE"] == "local":
        require(all(x.is_loopback for x in addresses), "本地模式仅允许回环监听。")
        require(not c["ALLOW"] and not c["TARGET_HOST"], "本地模式请清空 ALLOW 和 TARGET_HOST。")
    else:
        require(bool(c["ALLOW"] and c["TARGET_HOST"]), "集中式模式需要 ALLOW 和 TARGET_HOST。")
        c["TARGET_HOST"] = endpoint(c["TARGET_HOST"])
        entries = c["ALLOW"].split(",")
        require(len(entries) <= 256, "白名单最多支持 256 项。")
        nets = []
        for entry in entries:
            ip_literal(entry.split("/")[0])
            net = ipaddress.ip_network(entry, strict=True)
            require(net.prefixlen > 0, "白名单禁止 /0。")
            nets.append(net)
        require(len(nets) == len(set(nets)), "白名单含重复地址或网段。")
        c["ALLOW"] = ",".join(map(str, nets))
    for key, (lo, hi) in BOUNDS.items():
        value = c[key]
        require(bool(re.fullmatch(r"[0-9]{1,9}", value)) and lo <= int(value) <= hi, f"{key} 超出范围 {lo}–{hi}。")
        c[key] = str(int(value))
    require(c["PAGE"] in ("welcome", "personal", "tech", "japanese", "custom"), "未知网页模板。")
    require(c["CERT_MODE"] in ("http-01", "cloudflare", "manual"), "CERT_MODE 应为 http-01、cloudflare 或 manual。")
    require(c["CERT_MODE"] != "http-01" or c["PORT"] != "80", "HTTP-01 需要为签发和续期保留 TCP 80。请选择其他 Target 端口。")
    if c["CERT_MODE"] == "manual":
        for key in ("CERT_FILE", "KEY_FILE"):
            require(c[key].startswith("/") and all(ord(ch) >= 32 for ch in c[key]), f"{key} 须为绝对路径。")
        require(c["STAGING"] == "0", "手动证书使用系统 CA 验证。")
    else:
        require(not c["CERT_FILE"] and not c["KEY_FILE"], "ACME 模式请清空 CERT_FILE 和 KEY_FILE。")
        if c["CERT_MODE"] == "cloudflare" or c["EMAIL"]:
            require(bool(re.fullmatch(r"[A-Za-z0-9_.+%-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}", c["EMAIL"])), "请输入有效的 EMAIL。")
    require(not c["VNSTAT_IFACE"] or bool(re.fullmatch(r"[A-Za-z0-9_.-]{1,15}", c["VNSTAT_IFACE"])), "无效的 vnStat 网卡名称。")
    require(c["BUDGET_GB"] == "0" or bool(c["VNSTAT_IFACE"]), "启用预算时须配置 VNSTAT_IFACE。")
    for key, value in c.items():
        print(f"{key}={value}")


def credential(source, destination):
    # Read only an owner-only regular file. O_NONBLOCK also avoids hanging on a FIFO.
    fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and info.st_mode & 0o077 == 0,
                "凭据必须是 root 拥有且模式为 0600 或 0400 的普通文件。")
        contents = stream.read(4097)
    match = re.fullmatch(rb"[ \t]*dns_cloudflare_api_token[ \t]*=[ \t]*([A-Za-z0-9_-]{20,256})[ \t]*\r?\n?", contents)
    require(bool(match), "凭据文件仅接受一行 dns_cloudflare_api_token。")
    if destination != "-":
        fd = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "wb") as stream:
            stream.write(b"dns_cloudflare_api_token = " + match[1] + b"\n")


def port_check(port, requested, skip):
    port = int(port)
    with contextlib.ExitStack() as stack:
        for value in requested.split(","):
            if value in skip.split(","):
                continue
            address = ip_literal(value)
            family = socket.AF_INET if address.version == 4 else socket.AF_INET6
            sock = stack.enter_context(socket.socket(family, socket.SOCK_STREAM))
            try:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                if address.version == 6:
                    sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                sock.bind((value, port))
                sock.listen(1)
            except OSError as exc:
                raise ValueError(f"无法监听 {value} 端口 {port}，请检查地址和端口占用或换用其他端口。({exc.strerror})") from None


def tls_context(ca):
    ctx = ssl.create_default_context(cafile=ca or None)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.set_alpn_protocols(["h2", "http/1.1"])
    return ctx


def probe(host, port, name, ca, source=""):
    start = time.monotonic()
    with socket.create_connection((host, int(port)), timeout=7, source_address=(source, 0) if source else None) as raw:
        connected = time.monotonic()
        print(f"TCP 可达 · {(connected-start)*1000:.1f} ms · {raw.getpeername()[0]}", flush=True)
        ctx = tls_context(ca)
        with ctx.wrap_socket(raw, server_hostname=name) as secure:
            elapsed = time.monotonic() - connected
            print(f"证书链与域名验证通过 · {secure.version()} · {elapsed*1000:.1f} ms")
            alpn = secure.selected_alpn_protocol()
            print(f"ALPN · {alpn or '未协商'}")
            require(alpn == "h2", "HTTP/2 ALPN 验证失败。")


def health(sockpath, name, expected_path, cert_file):
    # Only the private socket is probed here. Certificate trust is checked before activation.
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as raw:
        raw.settimeout(0.7)
        raw.connect(sockpath)
        with ctx.wrap_socket(raw, server_hostname=name) as secure:
            generation = Path(expected_path).parent.name
            leaf = Path(cert_file).read_text(encoding="ascii").split("-----END CERTIFICATE-----", 1)[0]
            expected_cert = ssl.PEM_cert_to_DER_cert(leaf + "-----END CERTIFICATE-----")
            require(secure.getpeercert(binary_form=True) == expected_cert, "后端使用了其他证书。")
            request = f"GET / HTTP/1.1\r\nHost: {name}\r\nConnection: close\r\n\r\n"
            secure.sendall(request.encode("ascii"))
            response = http.client.HTTPResponse(secure)
            response.begin()
            require(response.status == 200 and response.getheader("X-RFM-Generation") == generation
                    and response.read(98305) == Path(expected_path).read_bytes(),
                    "后端 HTTP 健康检查失败。")


def safe_unpack(archive, output, kind):
    source, output = Path(archive), Path(output)
    root = "reality-fallback-manager"
    top_files = {"VERSION", "rfm.sh", "install.sh", "uninstall.sh", "README.md", "README_EN.md",
                 "CHANGELOG.md", "SECURITY.md", "LICENSE", ".gitattributes", ".gitignore"}
    top_dirs = {"lib", "config", "templates", "systemd", "tests", "docs", "scripts", ".github"}
    backup_files = {"config", "page.html"}
    max_size = 16 * 1024 * 1024
    require(source.stat().st_size <= max_size, "归档体积超出限制。")
    total, files = 0, set()
    with tarfile.open(source, "r:gz", errorlevel=2) as bundle:
        for index, entry in enumerate(bundle):
            require(index < 512, "归档项过多。")
            pieces = PurePosixPath(entry.name).parts
            require(pieces and all(re.fullmatch(r"[.a-zA-Z0-9_-]+", part) and part not in (".", "..") for part in pieces),
                    "归档包含非法路径。")
            if kind == "backup":
                require(len(pieces) == 1 and pieces[0] in backup_files and entry.isfile(), "备份包含未授权文件。")
            else:
                require(pieces[0] == root and (len(pieces) == 1 or pieces[1] in top_dirs or
                        (len(pieces) == 2 and pieces[1] in top_files and entry.isfile())), "发布归档结构错误。")
            dest = output.joinpath(*pieces)
            if entry.isdir():
                dest.mkdir(mode=0o755, parents=True, exist_ok=True)
                continue
            require(entry.isfile() and pieces not in files, "归档只允许目录和普通文件。")
            total += entry.size
            require(total <= max_size, "归档解包后超出限制。")
            files.add(pieces)
            dest.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
            with bundle.extractfile(entry) as src, dest.open("xb") as target:
                shutil.copyfileobj(src, target)
    if kind == "backup":
        require(files == {(x,) for x in backup_files}, "备份必须包含配置与网页。")
    else:
        required = ("rfm.sh", "VERSION", "lib/helper.py", "config/default.conf", "systemd/reality-fallback-manager.service")
        require(all((output / root / name).is_file() for name in required), "发布归档缺少必要文件。")


def statistics(directory):
    now = dt.datetime.now()
    dates = {"今日": now.date(), "本月": now.date().replace(day=1)}
    totals = {label: [0] * 9 for label in dates}
    codes = {"HTTP": collections.Counter(), "TCP": collections.Counter()}
    for layer, name in (("HTTP", "http.log"), ("TCP", "tcp.log")):
        for path in sorted(Path(directory).glob(name + "*")):
            if not re.fullmatch(re.escape(name) + r"(?:\.\d+(?:\.gz)?)?", path.name):
                continue
            open_log = gzip.open if path.suffix == ".gz" else open
            try:
                with open_log(path, "rt", encoding="ascii", errors="replace") as log:
                    for row in log:
                        cols = row.split()
                        if len(cols) < 6:
                            continue
                        try:
                            date = dt.datetime.fromtimestamp(float(cols[0])).date()
                            status, value1, value2 = map(int, cols[2:5])
                        except (ValueError, OverflowError, OSError):
                            continue
                        if date >= dates["本月"]:
                            codes[layer][status] += 1
                        for label, first in dates.items():
                            if date < first:
                                continue
                            counts = totals[label]
                            if layer == "HTTP":
                                counts[0] += 1
                                counts[1] += value1
                                counts[2] += value2
                                counts[3] += status >= 400
                                counts[4] += status == 429
                            else:
                                counts[5] += 1
                                counts[6] += value1
                                counts[7] += value2
                                counts[8] += status >= 400
            except FileNotFoundError:
                continue
    for label, c in totals.items():
        print(f"{label} HTTP · {c[0]} 请求 · 响应体 {c[1]} B · 含 HTTP 响应头 {c[2]} B · 4xx/5xx {c[3]} · 429 {c[4]}")
        print(f"{label} TCP · {c[5]} 已结束连接 · 接收 {c[6]} B · 发送 {c[7]} B · 异常 {c[8]}")
    for layer, counts in codes.items():
        print(f"本月 {layer} 状态 · " + (" ".join(f"{k}={v}" for k, v in sorted(counts.items())) or "无记录"))


def month_total(interface):
    data = json.load(sys.stdin)
    for device in data["interfaces"]:
        if device["name"] == interface and device["traffic"]["month"]:
            current = dt.date.today()
            for month in device["traffic"]["month"]:
                if month["date"]["year"] == current.year and month["date"]["month"] == current.month:
                    print(int(month["rx"]) + int(month["tx"]))
                    return
            print(0)
            return
    raise ValueError("vnStat 尚无所选网卡的月度数据。")


COMMANDS = {"validate": validate, "credential": credential, "port-check": port_check,
            "probe": probe, "health": health, "unpack": safe_unpack, "stats": statistics,
            "month-total": month_total}

if __name__ == "__main__":
    command = sys.argv[1]
    try:
        COMMANDS[command](*sys.argv[2:])
    except (OSError, ValueError, KeyError, tarfile.TarError, http.client.HTTPException) as error:
        if command == "credential":
            # Tracebacks or parser diagnostics could contain credential material.
            print("RFM: 无法验证或安装 Cloudflare 凭据文件。请检查文件所有权、模式和单行 Token 格式。", file=sys.stderr)
        else:
            print(f"RFM: {error}", file=sys.stderr)
        sys.exit(1)
