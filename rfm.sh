#!/usr/bin/env bash
set +x
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
BASE=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
readonly BASE
VERSION=$(cat "$BASE/VERSION")
readonly VERSION

# shellcheck source=lib/common.sh
source "$BASE/lib/common.sh"
# shellcheck source=lib/system.sh
source "$BASE/lib/system.sh"
# shellcheck source=lib/nginx.sh
source "$BASE/lib/nginx.sh"
# shellcheck source=lib/certificate.sh
source "$BASE/lib/certificate.sh"
# shellcheck source=lib/deployment.sh
source "$BASE/lib/deployment.sh"
# shellcheck source=lib/lifecycle.sh
source "$BASE/lib/lifecycle.sh"
# shellcheck source=lib/diagnostics.sh
source "$BASE/lib/diagnostics.sh"
# shellcheck source=lib/menu.sh
source "$BASE/lib/menu.sh"

usage() {
    cat <<'EOF'
REALITY Fallback Manager
  rfm                                                  Interactive menu
  rfm install [--config FILE] [OPTIONS]                Install or reconcile
  rfm configure [--config FILE] [OPTIONS]              Validate and reload
  rfm status | doctor | traffic [--logs [http|tcp]]     Local diagnostics
  rfm suggest                                          Xray / 3x-ui settings
  rfm test [--host HOST --port PORT --sni NAME] [--ca-file FILE] [--source IP]
  rfm cert status | renew | dry-run | sync
  rfm cert credentials --file FILE
  rfm backup create ARCHIVE
  rfm backup restore ARCHIVE [OPTIONS]
  rfm update --archive ARCHIVE --sha256 HASH [--version VERSION]
  rfm update --repo OWNER/REPO [--version VERSION]
  rfm update --rollback
  rfm uninstall --keep-data | --purge
  rfm --version | --help

OPTIONS: --domain NAME --mode local|central --listen IPS --port PORT
         --target-host HOST --allow CIDRS --page NAME --html FILE
         --cert-mode http-01|cloudflare|manual --cert-file FILE --key-file FILE
         --email EMAIL --staging 0|1 --credentials-file FILE --set KEY=VALUE
EOF
}

mutating() {
    need_root
    lock
    trap 'on_exit $?' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    recover_all
}

case ${1:-menu} in
    --version|version) say "$VERSION" ;;
    --help|-h|help) usage ;;
    menu)
        [[ -t 0 ]] || { usage; exit 0; }
        menu
        ;;
    install)
        shift
        if (($# == 0)) && [[ -t 0 && ! -f $ACTIVE/config ]]; then wizard local; exit; fi
        mutating
        read_flags "$@"
        deploy install
        ;;
    configure)
        shift
        (($#)) || die '请指定配置或选项。'
        mutating
        [[ -f $ACTIVE/config ]] || die '请先部署站点。'
        read_flags "$@"
        deploy configure
        ;;
    status) need_root; status_service ;;
    doctor) doctor_run ;;
    traffic)
        need_root
        shift
        case ${1:-} in
            '') traffic_report ;;
            --logs)
                [[ ${2:-http} == http || ${2:-http} == tcp ]] || die '日志类型应为 http 或 tcp。'
                tail -n 100 -- "$LOG/${2:-http}.log"
                ;;
            *) die '未知流量选项。' ;;
        esac
        ;;
    test) shift; test_target "$@" ;;
    suggest) need_root; config_load_active; integration_help ;;
    cert)
        case ${2:-} in
            status) need_root; cert_status ;;
            renew|dry-run|sync)
                mutating
                config_load_active
                cert_maintain "$2"
                ;;
            credentials)
                [[ $# == 4 && $3 == --file ]] || die '请使用 rfm cert credentials --file FILE。'
                mutating
                config_load_active
                cert_paths
                cert_credentials "$4"
                say '已更新 Cloudflare 凭据文件。'
                ;;
            *) die '证书操作可用 status、renew、dry-run、sync、credentials。' ;;
        esac
        ;;
    backup)
        (($# >= 3)) || die '请指定备份操作和归档路径。'
        mutating
        case $2 in
            create) (($# == 3)) || die 'create 只接受一个归档路径。'; backup_create "$3" ;;
            restore) archive=$3; shift 3; backup_restore "$archive" "$@" ;;
            *) die '备份操作应为 create 或 restore。' ;;
        esac
        ;;
    update) shift; mutating; update_manager "$@" ;;
    uninstall)
        (($# == 2)) || die '请选择 --keep-data 或 --purge。'
        mutating
        uninstall_manager "$2"
        ;;
    internal)
        need_root
        case ${2:-} in
            nginx-check) nginx_exec check "$ACTIVE/nginx.conf" ;;
            nginx-start) nginx_exec start "$ACTIVE/nginx.conf" ;;
            renew) mutating; config_load_active; cert_maintain renew ;;
            rotate) mutating; rotate_run ;;
            verify-release)
                safe_version "$VERSION"
                if [[ -f $ACTIVE/config ]]; then
                    config_load_active
                    validate_config
                    nginx_exec check "$ACTIVE/nginx.conf"
                fi
                ;;
            *) die '未知内部操作。' ;;
        esac
        ;;
    *) usage >&2; exit 2 ;;
esac
