#!/usr/bin/env bash

wait_generation() {
    local dir=$1 name attempt error=
    name=$(sed -n 's/^DOMAIN=//p' "$dir/config")
    for ((attempt=0; attempt<25; attempt++)); do
        if error=$(helper health "$RUN/health.sock" "$name" "$dir/page.html" "$dir/fullchain.pem" 2>&1); then return 0; fi
        sleep 0.2
    done
    warn '新配置未通过私有 TLS 健康检查，请查看 RFM systemd 日志。'
    if [[ -n $error ]]; then say "$error" >&2; fi
    return 1
}

deployment_recover() {
    local previous running
    [[ -f $STATE/pending ]] || return 0
    read -r previous running < "$STATE/pending" || return 1
    if [[ $previous == none ]]; then
        systemctl stop "$APP-renew.timer" "$APP-rotate.timer" "$UNIT" || return 1
        systemctl disable "$APP-renew.timer" "$APP-rotate.timer" "$UNIT" >/dev/null || return 1
        rm -f -- "$ACTIVE" || return 1
    else
        [[ $previous == "$GEN"/gen.* && -f $previous/config ]] || { warn '回滚记录无效。'; return 1; }
        atomic_link "$previous" "$ACTIVE" || return 1
        if [[ $running == running ]]; then
            if systemctl is-active --quiet "$UNIT"; then
                systemctl reload "$UNIT" || return 1
            else
                systemctl start "$UNIT" || return 1
            fi
            wait_generation "$previous" || return 1
        else
            systemctl stop "$UNIT" || return 1
        fi
    fi
    rm -f -- "$STATE/pending" || return 1
    TRANSACTION_ARMED=0
    warn '已恢复上一次生效的站点配置。'
}

prepare_candidate() {
    install -d -m 0711 "$GEN"
    CANDIDATE=$(mktemp -d "$GEN/gen.XXXXXXXX")
    chmod 0711 "$CANDIDATE"
}

candidate_page() {
    local dir=$1 source=
    if [[ -n $RESTORED_PAGE ]]; then
        source=$RESTORED_PAGE
    elif [[ ${CFG[PAGE]} != custom ]]; then
        source="$BASE/templates/html/${CFG[PAGE]}.html"
    elif [[ -n $HTML_FILE ]]; then
        source=$HTML_FILE
    elif [[ ${OLD[PAGE]:-} == custom && -f $ACTIVE/page.html ]]; then
        source="$ACTIVE/page.html"
    fi
    [[ -f $source ]] || die '请提供自定义 HTML 文件。'
    local bytes
    bytes=$(stat -Lc %s -- "$source")
    (( bytes >= 1 && bytes <= 98304 )) || die 'HTML 文件大小须在 1 至 98304 字节之间。'
    install -m 0644 -- "$source" "$dir/page.html"
}

check_ports() {
    local skip=
    if [[ ${CFG[PORT]} == "${OLD[PORT]:-}" ]] && systemctl is-active --quiet "$UNIT"; then
        skip=${OLD[LISTEN]}
    fi
    helper port-check "${CFG[PORT]}" "${CFG[LISTEN]}" "$skip"
}

activate_candidate() {
    local dir=$1 previous running=stopped
    config_write "$dir/config"
    if [[ -f $ACTIVE/config ]] && cmp -s "$dir/config" "$ACTIVE/config" &&
       cmp -s "$dir/fullchain.pem" "$ACTIVE/fullchain.pem" && cmp -s "$dir/privkey.pem" "$ACTIVE/privkey.pem" &&
       cmp -s "$dir/page.html" "$ACTIVE/page.html" &&
       [[ $(cat "$ACTIVE/renderer-version" 2>/dev/null || true) == "$VERSION" ]] &&
       systemctl is-active --quiet "$UNIT"; then
        say '站点配置、证书和页面均已生效。'
        return
    fi
    printf '%s\n' "$VERSION" > "$dir/renderer-version"
    render_nginx "$dir"
    if [[ ! -d $RUN ]]; then
        install -d -m 0750 -o root -g "$WORKER" "$RUN"
    fi
    nginx_exec check "$dir/nginx.conf"
    previous=$(readlink "$ACTIVE" || printf none)
    if systemctl is-active --quiet "$UNIT"; then running=running; fi
    printf '%s %s\n' "$previous" "$running" > "$STATE/pending.next"
    mv -Tf -- "$STATE/pending.next" "$STATE/pending"
    TRANSACTION_ARMED=1
    atomic_link "$dir" "$ACTIVE"
    if systemctl is-active --quiet "$UNIT"; then
        systemctl reload "$UNIT"
    else
        systemctl start "$UNIT"
    fi
    wait_generation "$dir"
    systemctl enable "$UNIT" >/dev/null
    systemctl enable --now "$APP-renew.timer" "$APP-rotate.timer" >/dev/null
    rm -f -- "$STATE/pending"
    TRANSACTION_ARMED=0
    # In-flight workers can still refer to an old page during graceful shutdown.
    local stale
    while IFS= read -r -d '' stale; do
        if [[ $stale != "$dir" && $stale != "$previous" ]]; then rm -rf -- "$stale"; fi
    done < <(find "$GEN" -mindepth 1 -maxdepth 1 -type d -name 'gen.*' -mmin +60 -print0)
    say '站点配置已通过校验并生效。'
}

deploy() {
    local operation=$1
    load_layers "$operation"
    if [[ $operation == install || $operation == fresh || $operation == restore ]]; then
        require_system
        ensure_python
    fi
    validate_config
    if [[ $operation == install || $operation == fresh || $operation == restore ]]; then
        system_inventory
    fi
    check_ports
    manager_install
    deps_install
    check_ports
    prepare_candidate
    candidate_page "$CANDIDATE"
    cert_ensure
    cert_snapshot "$CANDIDATE"
    activate_candidate "$CANDIDATE"
    if [[ ${CFG[STAGING]} == 0 ]]; then say '已验证证书完整链、有效期、域名及私钥配对。'; fi
    if [[ $operation == install && ${CFG[MODE]} == local && ${CFG[STAGING]} == 0 ]]; then
        bash "$BASE/rfm.sh" test --host "$(target_host)" --port "${CFG[PORT]}" --sni "${CFG[DOMAIN]}" ||
            warn '本地端到端探测失败，请运行 rfm test 和 rfm doctor。'
    fi
    integration_help
}

deploy_current_certificate() {
    prepare_candidate
    install -m 0644 "$ACTIVE/page.html" "$CANDIDATE/page.html"
    cert_snapshot "$CANDIDATE"
    activate_candidate "$CANDIDATE"
}

backup_create() {
    local archive=$1
    [[ -f $ACTIVE/config ]] || die '没有可备份的配置。'
    [[ ! -e $archive && ! -L $archive ]] || die '备份目标已存在。'
    (set -o noclobber; tar -czf - -C "$ACTIVE" config page.html > "$archive")
    say '已备份配置及页面。'
}

backup_restore() {
    local archive=$1
    shift
    [[ -f $archive ]] || die '备份文件不存在。'
    BOOTSTRAP_TMP=$(mktemp -d)
    helper unpack "$archive" "$BOOTSTRAP_TMP" backup
    CONFIG_FILE="$BOOTSTRAP_TMP/config"
    read_flags "$@"
    if [[ -z $HTML_FILE && ! -v 'OVERRIDE[PAGE]' ]]; then
        RESTORED_PAGE="$BOOTSTRAP_TMP/page.html"
    fi
    deploy restore
}
