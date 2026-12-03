#!/usr/bin/env bash

render_nginx() {
    local dir=$1 addr host v h2_version h2_patch h2_arg=' http2' h2_directive= version module acl= limiter=
    local response_limit="${CFG[RESPONSE_BPS]}" header="${CFG[HEADER_TIMEOUT]}" idle="${CFG[IDLE_TIMEOUT]}"
    module=$(stream_module)
    version=$(/usr/sbin/nginx -v 2>&1)
    version=${version##*/}
    IFS=. read -r v h2_version h2_patch <<< "$version"
    if [[ $v =~ ^[0-9]+$ && $h2_version =~ ^[0-9]+$ && $h2_patch =~ ^[0-9]+$ ]] &&
        (( v > 1 || h2_version > 25 || h2_version == 25 && h2_patch >= 1 )); then
        h2_arg=
        h2_directive='http2 on;'
    fi
    local -a binds=()
    for addr in "${LISTENERS[@]}"; do
        host=$addr
        if [[ $addr == *:* ]]; then host="[$addr]"; fi
        binds+=("listen $host:${CFG[PORT]} backlog=128;")
    done
    if [[ ${CFG[MODE]} == central ]]; then
        # Keep explicitly bound loopback endpoints usable by same-host Xray.
        for addr in "${LISTENERS[@]}"; do
            case $addr in
                127.*|::1) acl+="allow $addr;"$'\n' ;;
            esac
        done
        for addr in "${ALLOWLIST[@]}"; do acl+="allow $addr;"$'\n'; done
        acl+='deny all;'
        limiter="limit_conn rfm_tcp_ip ${CFG[TCP_SOURCE]};"
    fi
    cat > "$dir/nginx.conf" <<EOF
$module
user $WORKER $WORKER;
worker_processes 1;
worker_shutdown_timeout 12s;
pid $RUN/nginx.pid;
error_log stderr crit;
events { worker_connections 1024; }

stream {
    error_log stderr alert;
    log_format rfm_tcp '\$msec \$remote_addr \$status \$bytes_received \$bytes_sent \$session_time';
    access_log $LOG/tcp.log rfm_tcp;
    map \$server_port \$rfm_service { default rfm; }
    limit_conn_zone \$rfm_service zone=rfm_tcp_total:128k;
    limit_conn_zone \$binary_remote_addr zone=rfm_tcp_ip:512k;
    map \$ssl_preread_server_name \$rfm_backend {
        ${CFG[DOMAIN]} unix:$RUN/backend.sock;
        default unix:$RUN/reject.sock;
    }
    server {
        $(printf '%s\n' "${binds[@]}")
        $acl
        limit_conn rfm_tcp_total ${CFG[TCP_GLOBAL]};
        $limiter
        preread_buffer_size 16k;
        preread_timeout ${header}s;
        ssl_preread on;
        proxy_buffer_size 8k;
        proxy_connect_timeout 2s;
        proxy_timeout ${idle}s;
        proxy_protocol on;
        proxy_pass \$rfm_backend;
    }
}
EOF
    local burst= ip_req= ip_conn= domain_re
    domain_re=${CFG[DOMAIN]//./\\.}
    if (( CFG[HTTP_BURST] > 0 )); then burst=" burst=${CFG[HTTP_BURST]} nodelay"; fi
    if [[ ${CFG[MODE]} == central ]]; then
        ip_req="limit_req zone=rfm_http_ip$burst;"
        ip_conn="limit_conn rfm_http_ip_conn ${CFG[HTTP_CONN_SOURCE]};"
    fi
    cat >> "$dir/nginx.conf" <<EOF
http {
    default_type text/html;
    charset utf-8;
    server_tokens off;
    log_format rfm_http '\$msec \$remote_addr \$status \$body_bytes_sent \$bytes_sent \$request_time \$limit_req_status \$limit_conn_status';
    access_log $LOG/http.log rfm_http;
    sendfile on;
    autoindex off;
    client_body_temp_path $RUN/body;
    proxy_temp_path $RUN/proxy;
    fastcgi_temp_path $RUN/fastcgi;
    uwsgi_temp_path $RUN/uwsgi;
    scgi_temp_path $RUN/scgi;
    client_header_buffer_size 1k;
    large_client_header_buffers 2 4k;
    client_max_body_size 1k;
    client_header_timeout ${header}s;
    client_body_timeout ${header}s;
    keepalive_timeout 8s;
    keepalive_requests 20;
    send_timeout ${idle}s;
    reset_timedout_connection on;
    http2_max_concurrent_streams 16;
    ssl_protocols TLSv1.3;
    ssl_session_cache shared:rfm_ssl:512k;
    ssl_session_timeout 5m;
    ssl_certificate $dir/fullchain.pem;
    ssl_certificate_key $dir/privkey.pem;
    max_ranges 0;
    etag on;
    map \$server_name \$rfm_http_service { default rfm; }
    map \$http_host \$rfm_valid_host {
        default 0;
        ~*^$domain_re(?::[0-9][0-9]?[0-9]?[0-9]?[0-9]?)?\$ 1;
    }
    limit_req_zone \$rfm_http_service zone=rfm_http_total:128k rate=${CFG[HTTP_GLOBAL]}r/s;
    limit_req_zone \$binary_remote_addr zone=rfm_http_ip:512k rate=${CFG[HTTP_SOURCE]}r/s;
    limit_conn_zone \$rfm_http_service zone=rfm_http_conn:128k;
    limit_conn_zone \$binary_remote_addr zone=rfm_http_ip_conn:512k;
    limit_req_status 429;
    limit_conn_status 429;

    server {
        listen unix:$RUN/backend.sock ssl proxy_protocol$h2_arg;
        $h2_directive
        server_name ${CFG[DOMAIN]};
        set_real_ip_from unix:;
        real_ip_header proxy_protocol;
        if (\$rfm_valid_host = 0) { return 421; }
        if (\$host != "${CFG[DOMAIN]}") { return 421; }
        if (\$http_transfer_encoding != "") { return 413; }
        if (\$content_length !~ "^(0)?\$") { return 413; }
        limit_req zone=rfm_http_total$burst;
        $ip_req
        limit_conn rfm_http_conn ${CFG[HTTP_CONN_GLOBAL]};
        $ip_conn
        limit_rate $response_limit;
        add_header X-Content-Type-Options nosniff always;
        add_header Referrer-Policy no-referrer always;
        add_header Content-Security-Policy "default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" always;

        location = / { rewrite ^ /index.html last; }
        location = /index.html {
            limit_except GET { deny all; }
            alias $dir/page.html;
        }
        location / { return 404; }
    }

    server {
        listen unix:$RUN/health.sock ssl;
        access_log off;
        add_header X-RFM-Generation "${dir##*/}" always;
        location = / { rewrite ^ /index.html last; }
        location = /index.html { alias $dir/page.html; }
        location / { return 404; }
    }
}
EOF
}
