#!/usr/bin/env bash

translate() { if [[ ${RFM_LANG:-zh} == en ]]; then say "$2"; else say "$1"; fi; }

ask() {
    local -n destination=$1
    local text
    text=$(translate "$2" "$3")
    if ! read -r -p "$text " destination; then return 1; fi
}

wizard() {
    local mode=$1 domain listen port target allow email cert key credential answer
    local -a options=(--mode "$mode")
    ask domain '站点域名：' 'Site domain:' || return
    if [[ $mode == central ]]; then
        ask listen '监听 IP，多个以逗号分隔：' 'Bind IPs, comma-separated:' || return
        ask target '节点用于连接的 Target 主机名或 IP：' 'Target hostname or IP used by nodes:' || return
        ask allow '真实节点出口 IP/CIDR，逗号分隔：' 'Node egress IPs/CIDRs, comma-separated:' || return
        options+=(--listen "$listen" --target-host "$target" --allow "$allow")
    else
        ask listen '回环 IP，回车用 127.0.0.1：' 'Loopback IPs [127.0.0.1]:' || return
        options+=(--listen "${listen:-127.0.0.1}" --target-host '' --allow '')
    fi
    ask port '监听端口，回车用 8443：' 'Listen port [8443]:' || return
    options+=(--domain "$domain" --port "${port:-8443}")
    ask answer '证书模式，1 自动签发（域名已解析、80 端口空闲），2 Cloudflare，3 自选证书文件，4 复用 3x-ui 证书 [1]：' 'Certificates: 1 HTTP-01, 2 Cloudflare, 3 custom PEM files, 4 reuse 3x-ui certificate [1]:' || return
    case ${answer:-1} in
        1)
            ask email 'Let’s Encrypt 邮箱（选填，直接回车跳过）：' 'Let’s Encrypt email (optional, Enter to skip):' || return
            options+=(--cert-mode http-01 --email "$email" --cert-file '' --key-file '' --staging 0)
            ;;
        2)
            ask email 'Let’s Encrypt 邮箱：' 'Let’s Encrypt email:' || return
            ask credential 'Cloudflare 凭据文件路径（文件中存储 Token）：' 'Cloudflare credentials file path:' || return
            options+=(--cert-mode cloudflare --email "$email" --credentials-file "$credential" --cert-file '' --key-file '' --staging 0)
            ;;
        3)
            ask cert 'Fullchain PEM 绝对路径：' 'Fullchain PEM absolute path:' || return
            ask key '私钥 PEM 绝对路径：' 'Private-key PEM absolute path:' || return
            options+=(--cert-mode manual --cert-file "$cert" --key-file "$key" --staging 0)
            ;;
        4)
            cert="/root/cert/${domain,,}/fullchain.pem"
            key="/root/cert/${domain,,}/privkey.pem"
            options+=(--cert-mode manual --cert-file "$cert" --key-file "$key" --staging 0)
            ;;
        *) return 1 ;;
    esac
    bash "$BASE/rfm.sh" install "${options[@]}"
}

menu() {
    local choice a b
    while true; do
        say 'REALITY Fallback Manager'
        if [[ ${RFM_LANG:-zh} == en ]]; then
            cat <<'EOF'
1. Install local site
2. Install central site
3. Change domain or listener
4. Set rate and security controls
5. Change static page
6. Certificate management
7. Service status
8. Traffic and request statistics
9. Test TLS and HTTP/2
10. Change allowlist
11. Backup or restore
12. Update manager
13. Uninstall
0. Exit
EOF
        else
            cat <<'EOF'
1. 一键安装本地回落站点
2. 一键安装集中式回落站点
3. 修改域名及监听端口
4. 管理限速及安全配置
5. 更换静态网页
6. 管理 HTTPS 证书
7. 查看服务状态
8. 查看流量及访问统计
9. 测试 TLS / HTTP2 / REALITY Target
10. 管理远程节点白名单
11. 备份及恢复配置
12. 更新管理工具
13. 卸载
0. 退出
EOF
        fi
        ask choice '选择：' 'Selection:' || return 0
        case $choice in
            1) if wizard local; then return 0; fi ;;
            2) if wizard central; then return 0; fi ;;
            3)
                ask a '新域名，回车保留：' 'New domain, blank to keep:' || return 0
                ask b '新端口，回车保留：' 'New port, blank to keep:' || return 0
                local -a changes=()
                if [[ -n $a ]]; then changes+=(--domain "$a"); fi
                if [[ -n $b ]]; then changes+=(--port "$b"); fi
                if (("${#changes[@]}")); then bash "$BASE/rfm.sh" configure "${changes[@]}" || true; fi
                ;;
            4)
                ask a '配置项，例如 HTTP_GLOBAL=25（详见示例配置）：' 'Setting such as HTTP_GLOBAL=25:' || return 0
                bash "$BASE/rfm.sh" configure --set "$a" || true
                ;;
            5)
                ask a '模板 welcome/personal/tech/japanese，或自定义 HTML 文件路径：' 'Template name or custom HTML file path:' || return 0
                case $a in
                    welcome|personal|tech|japanese) bash "$BASE/rfm.sh" configure --page "$a" || true ;;
                    *) bash "$BASE/rfm.sh" configure --html "$a" || true ;;
                esac
                ;;
            6)
                ask a '操作 status / renew / dry-run / sync / credentials：' 'Action status / renew / dry-run / sync / credentials:' || return 0
                if [[ $a == credentials ]]; then
                    ask b '凭据文件路径：' 'Credential file path:' || return 0
                    bash "$BASE/rfm.sh" cert credentials --file "$b" || true
                else
                    bash "$BASE/rfm.sh" cert "$a" || true
                fi
                ;;
            7) bash "$BASE/rfm.sh" status || true ;;
            8) bash "$BASE/rfm.sh" traffic || true ;;
            9) bash "$BASE/rfm.sh" test || true ;;
            10)
                ask a '所有远程节点的出口 IP/CIDR，逗号分隔（已监听的回环地址自动放行）：' 'All remote node egress IPs/CIDRs, comma-separated (explicit loopback listeners are allowed automatically):' || return 0
                bash "$BASE/rfm.sh" configure --allow "$a" || true
                ;;
            11)
                ask a '操作 create / restore：' 'Action create / restore:' || return 0
                ask b '归档路径：' 'Archive path:' || return 0
                bash "$BASE/rfm.sh" backup "$a" "$b" || true
                ;;
            12)
                ask a '受信任的 GitHub owner/repo：' 'Trusted GitHub owner/repo:' || return 0
                bash "$BASE/rfm.sh" update --repo "$a" && return 0
                ;;
            13)
                ask a '输入 --keep-data 或 --purge 确认：' 'Enter --keep-data or --purge to confirm:' || return 0
                bash "$BASE/rfm.sh" uninstall "$a" && return 0
                ;;
            0) return 0 ;;
            *) translate '无效选择。' 'Invalid selection.' ;;
        esac
    done
}
