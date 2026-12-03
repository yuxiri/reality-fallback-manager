#!/usr/bin/env bash

target_host() {
    if [[ ${CFG[MODE]} == central ]]; then say "${CFG[TARGET_HOST]}"; else say "${CFG[LISTEN]%%,*}"; fi
}

integration_help() {
    local host addr
    local -a listeners=()
    host=$(target_host)
    if [[ $host == *:* ]]; then host="[$host]"; fi
    say '回落限速建议 · 独立静态目标优先沿用 RFM 限制。Xray v25.6.8+ 可按需配置双向单连接限制。详见 docs/xray.md。'
    if [[ ${CFG[MODE]} == central ]]; then
        warn '集中目标是共享故障点。跨地区 RTT 增加握手延迟。请在每台节点上运行 rfm test。'
    fi
    if [[ ${CFG[STAGING]} == 1 ]]; then warn '当前使用测试证书。'; fi
    printf '\n%s\n' '3x-ui → 编辑 REALITY 入站'
    if [[ ${CFG[MODE]} == central ]]; then
        printf '  远端节点 Target / Dest = %s:%s\n' "$host" "${CFG[PORT]}"
        IFS=, read -r -a listeners <<< "${CFG[LISTEN]}"
        for addr in "${listeners[@]}"; do
            case $addr in
                127.*) ;;
                ::1) addr="[$addr]" ;;
                *) continue ;;
            esac
            printf '  同机节点 Target / Dest = %s:%s\n' "$addr" "${CFG[PORT]}"
            break
        done
    else
        printf '  Target / Dest = %s:%s\n' "$host" "${CFG[PORT]}"
    fi
    printf '  Server Names = %s\n  Xver = 0\n' "${CFG[DOMAIN]}"
    printf '\n%s\n' 'VLESS 客户端'
    printf '  SNI / serverName = %s\n' "${CFG[DOMAIN]}"
    say '  节点地址、端口、UUID、公钥和 Short ID 沿用原值。'
}

test_target() {
    local host= port= name= ca= source=
    while (($#)); do
        (($# >= 2)) || die '测试参数缺少值。'
        case $1 in
            --host) host=$2 ;;
            --port) port=$2 ;;
            --sni) name=$2 ;;
            --ca-file) ca=$2 ;;
            --source) source=$2 ;;
            *) die '未知测试参数。' ;;
        esac
        shift 2
    done
    if [[ -z $host || -z $port || -z $name ]]; then
        config_load_active
        if [[ -z $host ]]; then host=$(target_host); fi
        if [[ -z $port ]]; then port=${CFG[PORT]}; fi
        if [[ -z $name ]]; then name=${CFG[DOMAIN]}; fi
    fi
    host=${host#\[}
    host=${host%\]}
    if ! [[ $port =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then die '无效的测试端口。'; fi
    timeout 18 python3 -I "$BASE/lib/helper.py" probe "$host" "$port" "$name" "$ca" "$source"
    if command -v curl >/dev/null && curl --version | grep -q 'Features:.*HTTP2'; then
        local host_arg=$host result
        local -a opts=(--http2 --noproxy '*' --globoff --max-time 15 -sS -o /dev/null -w '%{http_version} %{http_code}')
        if [[ $host_arg == *:* ]]; then host_arg="[$host_arg]"; fi
        if [[ -n $ca ]]; then opts+=(--cacert "$ca"); fi
        if [[ -n $source ]]; then opts+=(--interface "$source"); fi
        result=$(curl "${opts[@]}" --connect-to "$name:$port:$host_arg:$port" "https://$name:$port/")
        say "HTTP · $result"
        [[ $result == '2 200' ]] || die 'HTTP/2 GET 未返回 200。'
    else
        say 'HTTP/2 已完成 ALPN 协商。实际 GET 测试需要支持 HTTP/2 的 curl。'
    fi
}

traffic_connections() {
    local port=${CFG[PORT]} addresses=${CFG[LISTEN]}
    ss -Hnt state established "sport = :$port" |
        awk -v addresses="$addresses" '
            BEGIN { n=split(addresses, listen, ","); for (i=1; i<=n; i++) match_ip[listen[i]]=1 }
            { local_addr=$(NF-1); sub(/:[0-9]+$/, "", local_addr); gsub(/^\[|\]$/, "", local_addr);
              if (local_addr in match_ip || (local_addr ~ /:/ && "::" in match_ip) ||
                  (local_addr !~ /:/ && "0.0.0.0" in match_ip)) {
                  peer=$NF; sub(/:[0-9]+$/, "", peer); gsub(/^\[|\]$/, "", peer);
                  sources[peer]++; total++
              }}
            END { print "当前 TCP ESTABLISHED · " total+0;
                  for (address in sources) print sources[address] "\t" address }'
}

status_service() {
    local state pid row
    config_load_active
    state=$(systemctl is-active "$UNIT") || true
    say "RFM $VERSION · Nginx $state · ${CFG[MODE]}"
    pid=$(systemctl show -p MainPID --value "$UNIT")
    if [[ $pid =~ ^[1-9][0-9]*$ ]]; then
        say 'RFM 进程 · PID/PPID CPU% MEM% RSS(KiB) 命令'
        ps -o pid,ppid,%cpu,%mem,rss,comm -p "$pid" --ppid "$pid" || true
        row=$(systemctl show -p MemoryCurrent --value "$UNIT")
        if [[ $row =~ ^[0-9]+$ ]]; then say "systemd cgroup 内存 · $row B"; fi
    fi
    traffic_connections
    cert_status
    integration_help
    [[ $state == active ]]
}

traffic_report() {
    config_load_active
    helper stats "$LOG"
    traffic_connections
    if [[ -n ${CFG[VNSTAT_IFACE]} ]]; then
        if command -v vnstat >/dev/null; then
            say "网卡 ${CFG[VNSTAT_IFACE]} 全部业务 · vnStat"
            vnstat -i "${CFG[VNSTAT_IFACE]}" -d || true
            vnstat -i "${CFG[VNSTAT_IFACE]}" -m || true
        else
            warn '已配置 vnStat 网卡，但系统未安装 vnStat。'
        fi
    fi
}

check_budget() {
    (( CFG[BUDGET_GB] > 0 )) || return 0
    if ! command -v vnstat >/dev/null; then
        warn '流量预算需要 vnStat 2.x。'
        return 0
    fi
    local used threshold month marker
    if ! used=$(vnstat --json m -i "${CFG[VNSTAT_IFACE]}" 2>/dev/null | helper month-total "${CFG[VNSTAT_IFACE]}"); then
        warn '未能读取 vnStat 本月流量。'
        return 0
    fi
    threshold=$(( CFG[BUDGET_GB] * 1000000000 * CFG[BUDGET_PERCENT] / 100 ))
    month=$(date +%Y-%m)
    marker="$month ${CFG[VNSTAT_IFACE]} $threshold"
    if (( used >= threshold )) && [[ $(cat "$STATE/budget-alert" 2>/dev/null || true) != "$marker" ]]; then
        logger -p daemon.warning -t rfm -- "Monthly interface usage $used bytes crossed alert threshold $threshold bytes"
        warn "网卡本月流量 $used B 已达到告警阈值 $threshold B。"
        printf '%s\n' "$marker" > "$STATE/budget-alert"
    fi
}

rotate_run() {
    /usr/sbin/logrotate -s "$STATE/logrotate.status" "$BASE/config/logrotate.conf"
    if [[ -f $ACTIVE/config ]]; then
        config_load_active
        check_budget
    fi
}

doctor_run() {
    read_config "$BASE/config/default.conf"
    if [[ -f $ACTIVE/config ]]; then read_config "$ACTIVE/config"; fi
    require_system
    system_inventory
    local candidate
    for candidate in /usr/local/x-ui/bin/xray-linux-amd64 /usr/local/x-ui/bin/xray-linux-arm64 /usr/local/bin/xray /usr/bin/xray; do
        if [[ -x $candidate ]]; then
            timeout 3 "$candidate" version 2>/dev/null | sed -n '1p' || true
            break
        fi
    done
    if [[ -f $ACTIVE/nginx.conf ]]; then
        nginx_exec check "$ACTIVE/nginx.conf"
        cert_status
        integration_help
    fi
}
