#!/usr/bin/env bash

# Fixed project-owned paths. Read the active release through the launcher.
readonly APP=reality-fallback-manager WORKER=rfm-web
readonly PROGRAM="/opt/$APP" STATE="/var/lib/$APP" LOG="/var/log/$APP" RUN="/run/$APP"
readonly GEN="$STATE/generations" ACTIVE="$STATE/active" ACME="$STATE/acme"
readonly UNIT="$APP.service" CLI=/usr/local/sbin/rfm
readonly -a UNIT_NAMES=("$UNIT" "$APP-renew.service" "$APP-renew.timer" "$APP-rotate.service" "$APP-rotate.timer")
declare -Ag CFG=() OLD=() OVERRIDE=()
declare -a LISTENERS=() ALLOWLIST=()
CANDIDATE= BOOTSTRAP_TMP= RELEASE_TMP= TRANSACTION_ARMED=0 RELEASE_ARMED=0
CONFIG_FILE= CREDENTIAL_FILE= HTML_FILE= RESTORED_PAGE=

say() { printf '%s\n' "$*"; }
warn() { printf 'RFM: %s\n' "$*" >&2; }
die() { warn "$*"; exit 1; }
need_root() { (( EUID == 0 )) || die '请使用 sudo 或 root 运行。'; }
helper() { python3 -I "$BASE/lib/helper.py" "$@"; }

lock() {
    exec 9>"/run/lock/$APP.lock"
    flock -w 45 9 || die '其他 RFM 操作正在进行，请稍后重试。'
}

atomic_link() {
    local destination=$1 link=$2 temp="$2.next"
    rm -f -- "$temp"
    ln -s -- "$destination" "$temp"
    mv -Tf -- "$temp" "$link"
}

read_config() {
    local file=$1 line key value
    [[ -f $file && -r $file ]] || die '配置文件无法读取。'
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
        [[ $line =~ ^([A-Z][A-Za-z0-9_]*)=(.*)$ ]] || die '配置语法错误。请使用 KEY=VALUE。'
        key=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
        [[ -v 'CFG[$key]' || $file == "$BASE/config/default.conf" ]] || die '存在未识别的配置键。'
        CFG[$key]=$value
    done < "$file"
}

config_write() {
    local file=$1 key
    : > "$file"
    for key in "${!CFG[@]}"; do
        printf '%s=%s\n' "$key" "${CFG[$key]}"
    done | LC_ALL=C sort > "$file"
}

set_option() {
    local pair=$1 key
    [[ $pair =~ ^([A-Z][A-Za-z0-9_]*)=(.*)$ ]] || die '--set 参数应采用 KEY=VALUE。'
    key=${BASH_REMATCH[1]}
    OVERRIDE[$key]=${BASH_REMATCH[2]}
}

apply_options() {
    local key
    for key in "${!OVERRIDE[@]}"; do
        [[ -v 'CFG[$key]' ]] || die '存在未识别的参数。'
        CFG[$key]=${OVERRIDE[$key]}
    done
}

config_load_active() {
    [[ -f $ACTIVE/config ]] || die '请先部署站点。'
    read_config "$BASE/config/default.conf"
    read_config "$ACTIVE/config"
}

load_layers() {
    local operation=$1 key
    read_config "$BASE/config/default.conf"
    if [[ -f $ACTIVE/config ]]; then
        read_config "$ACTIVE/config"
        for key in "${!CFG[@]}"; do OLD[$key]=${CFG[$key]}; done
    fi
    if [[ $operation == restore || $operation == fresh ]]; then
        read_config "$BASE/config/default.conf"
    fi
    if [[ -n $CONFIG_FILE ]]; then read_config "$CONFIG_FILE"; fi
    apply_options
    if [[ -n $HTML_FILE ]]; then CFG[PAGE]=custom; fi
}

read_flags() {
    local name
    while (($#)); do
        name=$1
        (($# >= 2)) || die '参数缺少值。'
        case $name in
            --config) CONFIG_FILE=$2 ;;
            --credentials-file) CREDENTIAL_FILE=$2 ;;
            --html) HTML_FILE=$2 ;;
            --set) set_option "$2" ;;
            --domain|--mode|--listen|--port|--target-host|--allow|--page|--cert-mode|--cert-file|--key-file|--email|--staging)
                name=${name#--}
                name=${name//-/_}
                set_option "${name^^}=$2"
                ;;
            *) die '未知选项，请查看 rfm help。' ;;
        esac
        shift 2
    done
}

validate_config() {
    local material canonical key
    material=$(mktemp)
    config_write "$material"
    if ! canonical=$(helper validate "$material"); then
        rm -f -- "$material"
        die '配置未通过验证。'
    fi
    rm -f -- "$material"
    while IFS='=' read -r key value; do CFG[$key]=$value; done <<< "$canonical"
    IFS=, read -r -a LISTENERS <<< "${CFG[LISTEN]}"
    IFS=, read -r -a ALLOWLIST <<< "${CFG[ALLOW]}"
}

recover_all() {
    package_mask_cleanup
    release_recover
    deployment_recover
}

on_exit() {
    local result=$1
    trap - EXIT HUP INT TERM
    set +e
    package_mask_cleanup || result=1
    if (( TRANSACTION_ARMED )); then deployment_recover || result=1; fi
    if (( RELEASE_ARMED )); then release_recover || result=1; fi
    if [[ -n $BOOTSTRAP_TMP ]]; then rm -rf -- "$BOOTSTRAP_TMP"; fi
    if [[ -n $RELEASE_TMP ]]; then rm -rf -- "$RELEASE_TMP"; fi
    if [[ -n $CERT_TMP ]]; then rm -rf -- "$CERT_TMP"; fi
    if [[ -n $CANDIDATE && ! -f $STATE/pending && $(readlink "$ACTIVE") != "$CANDIDATE" ]]; then
        rm -rf -- "$CANDIDATE"
    fi
    exit "$result"
}
