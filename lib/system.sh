#!/usr/bin/env bash

require_system() {
    local os arch
    os=$(awk -F= '$1=="ID" {id=$2} $1=="VERSION_ID" {version=$2}
        END {gsub(/"/,"",id); gsub(/"/,"",version); print id ":" version}' /etc/os-release)
    case $os in debian:11|debian:12|debian:13|ubuntu:22.04|ubuntu:24.04) ;; *) die '支持 Debian 11/12/13 与 Ubuntu 22.04/24.04。';; esac
    arch=$(dpkg --print-architecture)
    [[ $arch == amd64 || $arch == arm64 ]] || die '支持 AMD64 / ARM64。'
    if [[ $(cat /proc/1/comm) != systemd ]] || ! systemctl show -p Version >/dev/null; then
        die '需要正在运行的 systemd。'
    fi
    say "系统 $os · $arch · systemd"
}

system_inventory() {
    local service name
    printf '现有服务：'
    for service in x-ui 3x-ui xray nginx caddy cloudflared mihomo docker certbot ufw nftables firewalld; do
        if systemctl is-active --quiet "$service"; then printf ' %s(active)' "$service"; fi
    done
    printf '\n现有程序：'
    for name in x-ui xray nginx caddy cloudflared mihomo docker certbot openssl ufw nft iptables; do
        if command -v "$name" >/dev/null; then printf ' %s' "$name"; fi
    done
    printf '\n'
    for name in /etc/nginx/nginx.conf /etc/caddy/Caddyfile /etc/letsencrypt/live /var/lib/acme; do
        if [[ -e $name ]]; then say "找到 $name"; fi
    done
    if command -v ss >/dev/null; then ss -H -ltn 'sport = :80 or sport = :443' || true; fi
    say 'IPv4 / IPv6 路由检查（本机路由层）'
    if command -v ip >/dev/null; then
        ip -4 route get 1.1.1.1 2>/dev/null || say 'IPv4 无外部路由'
        ip -6 route get 2606:4700:4700::1111 2>/dev/null || say 'IPv6 无外部路由'
    fi
    if [[ -n ${CFG[DOMAIN]:-} ]]; then
        say "检查站点域名解析 · ${CFG[DOMAIN]}"
        timeout 4 getent ahosts "${CFG[DOMAIN]}" | awk '!seen[$1]++ {print $1}' ||
            say '未取得地址记录；DNS-01 可在没有 A/AAAA 的情况下签发。'
    fi
    if command -v nft >/dev/null && [[ $EUID == 0 ]]; then
        local tables
        if tables=$(timeout 3 nft list tables 2>/dev/null); then
            say "nftables 表数 · $(printf '%s' "$tables" | awk 'NF {count++} END {print count+0}')"
        else
            say 'nftables 规则读取失败'
        fi
    fi
    if command -v iptables >/dev/null && [[ $EUID == 0 ]]; then
        say 'iptables INPUT 默认策略：'
        timeout 3 iptables -S INPUT 2>/dev/null | awk '$1=="-P" {print $3}' || true
    fi
}

ensure_python() {
    if command -v python3 >/dev/null; then return 0; fi
    apt-get update -qq
    apt_install_safe python3
}

apt_install_safe() {
    local apt_plan
    apt_plan=$(LC_ALL=C apt-get -s --no-install-recommends install "$@") || die '无法解析发行版依赖。'
    if grep -Eq '^(Remv |Inst [^ ]+ \[)' <<< "$apt_plan"; then
        die '安装所需依赖将升级或删除现有软件包。请在维护窗口处理依赖后重试。'
    fi
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -q -y --no-install-recommends install "$@"
}

deps_install() {
    local needs_mask=0 package
    local -a want=() required=(iproute2 openssl ca-certificates python3 logrotate curl procps)
    local have_nginx=0 modules
    if [[ -x /usr/sbin/nginx ]]; then
        have_nginx=1
        modules=$(/usr/sbin/nginx -V 2>&1)
    else
        required+=(nginx libnginx-mod-stream)
    fi
    if (( have_nginx )) && [[ " $modules " != *' --with-stream '* && ! -f /usr/lib/nginx/modules/ngx_stream_module.so ]]; then
        required+=(libnginx-mod-stream)
    fi
    if [[ ${CFG[CERT_MODE]} != manual ]]; then required+=(certbot); fi
    if [[ ${CFG[CERT_MODE]} == cloudflare ]]; then required+=(python3-certbot-dns-cloudflare); fi
    for package in "${required[@]}"; do
        if ! dpkg-query -W -f='${db:Status-Status}\n' "$package" 2>/dev/null | grep -qx installed; then want+=("$package"); fi
    done
    if (("${#want[@]}" == 0)); then return 0; fi
    apt-get update -qq
    if (( ! have_nginx )); then
        [[ $(systemctl show -p LoadState --value nginx.service) == not-found ]] ||
            die '发现既有 nginx.service。请先由管理员准备 Nginx 及 stream 模块。'
        touch "$PACKAGE_MASK_MARKER"
        systemctl --runtime mask nginx.service >/dev/null
        needs_mask=1
    fi
    apt_install_safe "${want[@]}"
    if (( needs_mask )); then package_mask_cleanup; fi
}

readonly PACKAGE_MASK_MARKER="/run/lock/$APP.nginx-mask"
package_mask_cleanup() {
    if [[ -f $PACKAGE_MASK_MARKER ]]; then
        # The distro unit was absent before this operation. Prevent activation on reboot.
        if [[ $(readlink /run/systemd/system/nginx.service || true) == /dev/null ]]; then
            if [[ -e /lib/systemd/system/nginx.service ]]; then
                systemctl disable nginx.service >/dev/null 2>&1 || return 1
            fi
            systemctl --runtime unmask nginx.service >/dev/null || return 1
        fi
        rm -f -- "$PACKAGE_MASK_MARKER" || return 1
    fi
}

stream_module() {
    local options
    options=$(/usr/sbin/nginx -V 2>&1)
    [[ $options == *--with-http_ssl_module* && $options == *--with-http_v2_module* &&
       $options == *--with-http_realip_module* ]] ||
        die 'Nginx 缺少 HTTP SSL、HTTP/2 或 Real IP 模块。'
    # Debian 11 builds stream separately. Its executable does not report dynamic
    # module flags in nginx -V. nginx -t verifies the loaded SSL preread module.
    if [[ " $options " != *' --with-stream '* ]]; then
        [[ -f /usr/lib/nginx/modules/ngx_stream_module.so ]] || die '缺少发行版 Nginx stream 动态模块。'
        say 'load_module /usr/lib/nginx/modules/ngx_stream_module.so;'
    fi
}

nginx_exec() {
    local mode=$1 conf=$2 version
    local -a options=(-p "$STATE/" -c "$conf" -g 'daemon off;')
    version=$(/usr/sbin/nginx -h 2>&1)
    if [[ $version == *'-e filename'* ]]; then options+=(-e stderr); fi
    if [[ $mode == check ]]; then
        /usr/sbin/nginx "${options[@]}" -t
    else
        exec /usr/sbin/nginx "${options[@]}"
    fi
}
