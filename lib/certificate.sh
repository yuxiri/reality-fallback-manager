#!/usr/bin/env bash

CERT_PATH= KEY_PATH= ACME_ENV= ACME_CERT= CREDENTIAL_PATH= CERT_TMP=

cert_paths() {
    if [[ ${CFG[CERT_MODE]} == manual ]]; then
        CERT_PATH=${CFG[CERT_FILE]} KEY_PATH=${CFG[KEY_FILE]}
        return
    fi
    ACME_ENV="$ACME/production"
    if [[ ${CFG[STAGING]} == 1 ]]; then ACME_ENV="$ACME/staging"; fi
    # Keep existing DNS-01 lineages intact when switching validation methods.
    if [[ ${CFG[CERT_MODE]} == http-01 ]]; then ACME_ENV="$ACME/http-01/${ACME_ENV##*/}"; fi
    # Certbot's certificate name must remain a safe filename even for long DNS names.
    ACME_CERT=$(printf '%s' "${CFG[DOMAIN]}" | sha256sum | cut -c1-32)
    CERT_PATH="$ACME_ENV/config/live/$ACME_CERT/fullchain.pem"
    KEY_PATH="$ACME_ENV/config/live/$ACME_CERT/privkey.pem"
    CREDENTIAL_PATH="$ACME_ENV/$ACME_CERT.ini"
}

cert_credentials() {
    local source=$1 temp
    [[ ${CFG[CERT_MODE]} == cloudflare ]] || die 'Cloudflare 凭据仅用于 Cloudflare DNS-01 模式。'
    install -d -m 0700 "$ACME" "$ACME_ENV"
    temp="$CREDENTIAL_PATH.new"
    rm -f -- "$temp"
    if ! helper credential "$source" "$temp"; then
        rm -f -- "$temp"
        die 'Cloudflare 凭据未更新。'
    fi
    mv -Tf -- "$temp" "$CREDENTIAL_PATH"
}

certbot_run() {
    local operation=$1 failure=0 output=/dev/null
    local -a verbosity=(--quiet)
    shift
    if [[ ${CFG[CERT_MODE]} == cloudflare ]]; then helper credential "$CREDENTIAL_PATH" '-' || return 1; fi
    [[ -x /usr/bin/certbot ]] || { warn '未安装系统 Certbot。'; return 1; }
    install -d -m 0700 -o root -g root "$ACME" "$ACME_ENV"
    # Certbot requires exact 0755 modes here with --strict-permissions.
    # The enclosing 0700 ACME directory still protects the entire tree.
    install -d -m 0755 -o root -g root "$ACME_ENV/config" "$ACME_ENV/work" \
        "$ACME_ENV/config/renewal-hooks/pre" "$ACME_ENV/config/renewal-hooks/deploy" \
        "$ACME_ENV/config/renewal-hooks/post"
    CERT_TMP=$(mktemp -d "/run/$APP-acme.XXXXXXXX")
    # Older Certbot versions accept only a regular file for --config.
    : > "$CERT_TMP/cli.ini"
    # Certbot's rotating debug handler uses this filename. Backup count zero
    # keeps this sink in place, and the temporary directory contains early errors.
    ln -s /dev/null "$CERT_TMP/letsencrypt.log"
    if [[ ${CFG[CERT_MODE]} == http-01 ]]; then
        output="$CERT_TMP/http-01.out"
        verbosity=()
        if [[ -z ${CFG[EMAIL]} ]]; then
            set -- "$@" --agree-tos --register-unsafely-without-email
        else
            set -- "$@" --agree-tos --email "${CFG[EMAIL]}"
        fi
    fi
    TMPDIR="$CERT_TMP" timeout --kill-after=10s 30m env -u CF_API_KEY -u CF_API_TOKEN -u CF_API_EMAIL \
        -u CLOUDFLARE_API_KEY -u CLOUDFLARE_API_TOKEN -u CLOUDFLARE_EMAIL \
        /usr/bin/certbot "$operation" --non-interactive "${verbosity[@]}" --strict-permissions \
        --config "$CERT_TMP/cli.ini" --config-dir "$ACME_ENV/config" --work-dir "$ACME_ENV/work" \
        --logs-dir "$CERT_TMP" --max-log-backups 0 --cert-name "$ACME_CERT" "$@" \
        >"$output" 2>&1 || failure=$?
    if (( failure )) && [[ $output != /dev/null && -s $output ]]; then
        warn 'Certbot 返回的验证详情：'
        LC_ALL=C tail -n 20 "$output" | sed -E \
            -e 's@(/\.well-known/acme-challenge/)[^[:space:]]+@\1[redacted]@g' \
            -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+/[redacted]/g' \
            -e 's/[[:cntrl:]]//g' >&2 || true
    fi
    rm -rf -- "$CERT_TMP"
    CERT_TMP=
    if (( failure )); then
        logger -p daemon.warning -t rfm -- "ACME $operation failed (exit $failure)" || true
        if [[ ${CFG[CERT_MODE]} == http-01 ]]; then
            warn "HTTP-01 $operation 失败（退出码 $failure）。请检查 A/AAAA、云防火墙和 TCP 80 占用。"
        else
            warn "ACME $operation 失败（退出码 $failure）。请检查 Token 区域权限、DNS 传播和出站 HTTPS。"
        fi
        return "$failure"
    fi
}

http_challenge_preflight() {
    local listeners
    listeners=$(ss -H -ltn 'sport = :80') || die '无法检查 TCP 80 的占用。'
    [[ -z $listeners ]] || die 'TCP 80 正被占用。HTTP-01 需要空闲的公网 TCP 80。'
    timeout 5 getent ahosts "${CFG[DOMAIN]}" >/dev/null ||
        die '域名尚未解析。请添加指向 VPS 的 A 或 AAAA 记录，并等待生效。'
}

cert_ensure() {
    local -a options=()
    cert_paths
    if [[ -n $CREDENTIAL_FILE ]]; then cert_credentials "$CREDENTIAL_FILE"; fi
    if [[ ${CFG[CERT_MODE]} == manual || (-s $CERT_PATH && -s $KEY_PATH) ]]; then return 0; fi
    if [[ ${CFG[STAGING]} == 1 ]]; then options+=(--staging); fi
    if [[ ${CFG[CERT_MODE]} == http-01 ]]; then
        http_challenge_preflight
        options+=(--standalone --preferred-challenges http-01)
    else
        options+=(--dns-cloudflare --dns-cloudflare-credentials "$CREDENTIAL_PATH"
            --dns-cloudflare-propagation-seconds "${CFG[PROPAGATION]}" --agree-tos --email "${CFG[EMAIL]}")
    fi
    certbot_run certonly \
        --key-type ecdsa --elliptic-curve secp256r1 -d "${CFG[DOMAIN]}" "${options[@]}"
}

cert_snapshot() {
    local dir=$1 mode owner cert_pub key_pub
    [[ -f $CERT_PATH && -f $KEY_PATH ]] || die '证书或私钥文件不存在。'
    read -r mode owner < <(stat -Lc '%a %u' -- "$KEY_PATH")
    if ! [[ $owner == 0 && $mode =~ ^[0-7]{3,4}$ ]] || (( (8#$mode & 027) != 0 )); then
        die '私钥须由 root 拥有，权限建议 0600。'
    fi
    install -m 0600 -- "$CERT_PATH" "$dir/fullchain.pem"
    install -m 0600 -- "$KEY_PATH" "$dir/privkey.pem"
    cert_pub=$(openssl x509 -in "$dir/fullchain.pem" -noout -pubkey 2>/dev/null) ||
        die '证书必须是 PEM 格式。'
    key_pub=$(openssl pkey -passin pass: -in "$dir/privkey.pem" -pubout 2>/dev/null) ||
        die '私钥必须是可读取的非加密 PEM 文件。'
    [[ $cert_pub == "$key_pub" ]] || die '证书与私钥不匹配。'
    if [[ ${CFG[STAGING]} == 1 ]]; then
        openssl verify -partial_chain -trusted "$dir/fullchain.pem" -purpose sslserver \
            -verify_hostname "${CFG[DOMAIN]}" "$dir/fullchain.pem" >/dev/null 2>&1 ||
            die '测试证书的域名或时间校验失败。'
        warn '正在使用 ACME 测试环境证书。公开客户端通常不会信任。'
    else
        openssl verify -untrusted "$dir/fullchain.pem" -purpose sslserver \
            -verify_hostname "${CFG[DOMAIN]}" "$dir/fullchain.pem" >/dev/null 2>&1 ||
            die '证书链、有效期或域名验证失败，请提供受系统信任的完整证书链。'
    fi
}

cert_status() {
    local x end now epoch days
    x="$ACTIVE/fullchain.pem"
    [[ -r $x ]] || die '找不到运行中的证书。'
    end=$(openssl x509 -enddate -noout -in "$x")
    epoch=$(date -d "${end#notAfter=}" +%s)
    now=$(date +%s)
    days=$(( (epoch-now) / 86400 ))
    say "证书到期 · ${end#notAfter=} · 剩余 $days 天（取整）"
    if ! openssl x509 -in "$x" -checkend 1814400 -noout >/dev/null; then
        logger -p daemon.warning -t rfm -- 'Certificate expires within 21 days' || true
        warn '证书将在 21 天内过期或已过期。'
    fi
    (( epoch > now ))
}

cert_maintain() {
    local action=$1
    validate_config
    cert_paths
    if [[ $action == dry-run ]]; then
        [[ ${CFG[CERT_MODE]} != manual ]] || die '手动证书没有 ACME dry-run。'
        if [[ ${CFG[CERT_MODE]} == http-01 ]]; then http_challenge_preflight; fi
        certbot_run renew --dry-run
        say 'ACME 演练成功，运行证书保持原样。'
        return
    fi
    if [[ $action == renew && ${CFG[CERT_MODE]} != manual ]]; then
        if ! certbot_run renew; then
            cert_status || true
            die '证书续期未完成。查看 journalctl -u reality-fallback-manager-renew.service。'
        fi
    fi
    if [[ ! -s $CERT_PATH || ! -s $KEY_PATH ]]; then
        logger -p daemon.warning -t rfm -- 'Configured certificate source is missing' || true
        cert_status || true
        die '证书来源文件缺失，运行中的证书保持原样。'
    fi
    if ! cmp -s -- "$CERT_PATH" "$ACTIVE/fullchain.pem" || ! cmp -s -- "$KEY_PATH" "$ACTIVE/privkey.pem"; then
        deploy_current_certificate
    fi
    cert_status
}
