#!/usr/bin/env bash

owned() {
    [[ -d $1 && ! -L $1 && -f $1/.rfm-owned && ! -L $1/.rfm-owned &&
       $(stat -c '%u' -- "$1" "$1/.rfm-owned" | paste -sd :) == 0:0 &&
       $(cat "$1/.rfm-owned") == "$APP" ]]
}

claim_directory() {
    local path=$1 mode=$2 stage
    if [[ -e $path || -L $path ]]; then
        owned "$path" || die "目录 $path 已被其他项目使用。"
        return
    fi
    stage=$(mktemp -d "$(dirname "$path")/.$APP.XXXXXXXX")
    printf '%s\n' "$APP" > "$stage/.rfm-owned"
    chmod "$mode" "$stage"
    mv -T -- "$stage" "$path"
}

safe_version() { [[ $1 =~ ^(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})$ ]]; }

release_stage() {
    local source=$1 version=$2 dir="$PROGRAM/releases/$2" item
    if [[ -d $dir ]]; then
        if ! diff -qr "$source/lib" "$dir/lib" >/dev/null ||
           ! diff -qr "$source/systemd" "$dir/systemd" >/dev/null ||
           ! diff -qr "$source/config" "$dir/config" >/dev/null ||
           ! diff -qr "$source/templates" "$dir/templates" >/dev/null ||
           ! cmp -s "$source/rfm.sh" "$dir/rfm.sh"; then
            die '相同版本号对应的文件不同，请递增 VERSION。'
        fi
        return
    fi
    local -a items=(VERSION rfm.sh install.sh uninstall.sh lib templates config systemd)
    RELEASE_TMP=$(mktemp -d "$PROGRAM/releases/.stage.XXXXXXXX")
    for item in "${items[@]}"; do
        [[ -e $source/$item && ! -L $source/$item ]] || die '源码缺少发布所需文件。'
    done
    [[ -z $(find "$source/lib" "$source/templates" "$source/config" "$source/systemd" -type l -print -quit) ]] ||
        die '拒绝包含符号链接的运行文件。'
    (
        cd "$source"
        cp -R -- "${items[@]}" "$RELEASE_TMP/"
    )
    while IFS= read -r -d '' item; do bash -n "$item" || die '发布脚本语法错误。'; done < <(
        find "$RELEASE_TMP" -type f -name '*.sh' -print0
    )
    python3 -I -B -c 'import ast, pathlib, sys; ast.parse(pathlib.Path(sys.argv[1]).read_bytes())' "$RELEASE_TMP/lib/helper.py"
    chmod -R u=rwX,go=rX "$RELEASE_TMP"
    chmod 0755 "$RELEASE_TMP" "$RELEASE_TMP/rfm.sh" "$RELEASE_TMP/install.sh" "$RELEASE_TMP/uninstall.sh"
    mv -T -- "$RELEASE_TMP" "$dir"
    RELEASE_TMP=
    say "已准备管理工具 $version"
}

install_link() {
    local path=$1 target=$2
    if [[ -L $path && $(readlink "$path") == "$target" ]]; then return; fi
    [[ ! -e $path && ! -L $path ]] || die "发现未受 RFM 管理的路径 $path。"
    ln -s -- "$target" "$path"
}

manager_install() {
    local unit current u user_entry
    current=$(readlink "$PROGRAM/current" || true)
    for unit in "${UNIT_NAMES[@]}"; do
        u="/etc/systemd/system/$unit"
        if [[ -e $u || -L $u ]]; then
            if ! [[ -n $current && -f $u && ! -L $u ]] || ! cmp -s "$u" "$current/systemd/$unit"; then
                die "已存在系统服务 $unit。"
            fi
        elif [[ $(systemctl show -p LoadState --value "$unit") != not-found ]]; then
            die "已存在供应商服务 $unit。"
        fi
    done
    if [[ -e $CLI || -L $CLI ]]; then
        [[ -L $CLI && $(readlink "$CLI") == "$PROGRAM/current/rfm.sh" ]] || die '管理命令 rfm 已被其他项目占用。'
    fi
    claim_directory "$PROGRAM" 0755
    claim_directory "$STATE" 0711
    claim_directory "$LOG" 0700
    install -d -m 0755 "$PROGRAM/releases"
    if [[ -z $current ]]; then
        release_stage "$BASE" "$VERSION"
        atomic_link "$PROGRAM/releases/$VERSION" "$PROGRAM/current"
    elif [[ $(cat "$PROGRAM/current/VERSION") != "$VERSION" ]]; then
        die '已有其他版本。使用已安装的 rfm install/configure，或执行 rfm update。'
    fi
    if [[ ! -f $STATE/worker-owned ]]; then
        if getent passwd "$WORKER" >/dev/null || getent group "$WORKER" >/dev/null; then
            die '发现已有同名系统账号 rfm-web。'
        fi
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$WORKER"
        getent passwd "$WORKER" | cut -d: -f3,4 > "$STATE/worker-owned"
    else
        user_entry=$(getent passwd "$WORKER" | cut -d: -f3,4)
        [[ $user_entry && "$user_entry" == "$(cat "$STATE/worker-owned")" ]] || die '项目系统账号发生变化。'
    fi
    chgrp "$WORKER" "$LOG"
    chmod 0710 "$LOG"
    install_link "$CLI" "$PROGRAM/current/rfm.sh"
    install_units "$PROGRAM/current"
    systemctl daemon-reload
}

install_units() {
    local release=$1 unit path
    for unit in "${UNIT_NAMES[@]}"; do
        path="/etc/systemd/system/$unit"
        if cmp -s "$release/systemd/$unit" "$path"; then continue; fi
        install -m 0644 -- "$release/systemd/$unit" "$path.rfm-new" || return 1
        mv -Tf -- "$path.rfm-new" "$path" || return 1
    done
}

release_recover() {
    local previous
    [[ -f $PROGRAM/update-pending ]] || return 0
    read -r previous < "$PROGRAM/update-pending" || return 1
    [[ $previous == "$PROGRAM"/releases/* && -f $previous/rfm.sh ]] || return 1
    atomic_link "$previous" "$PROGRAM/current" || return 1
    install_units "$previous" || return 1
    systemctl daemon-reload || return 1
    if systemctl is-active --quiet "$UNIT"; then systemctl reload "$UNIT" || return 1; fi
    rm -f -- "$PROGRAM/update-pending" || return 1
    RELEASE_ARMED=0
    warn '已恢复上一管理工具版本。'
}

update_manager() {
    owned "$PROGRAM" || die '请先安装管理工具。'
    local archive= digest= repo= requested= candidate= version= previous= url= file= listing= rollback=0
    while (($#)); do
        if [[ $1 == --rollback ]]; then rollback=1; shift; continue; fi
        (($# >= 2)) || die '更新选项缺少值。'
        case $1 in
            --archive) archive=$2 ;;
            --sha256) digest=$2 ;;
            --repo) repo=$2 ;;
            --version) requested=${2#v} ;;
            *) die '未知更新选项。' ;;
        esac
        shift 2
    done
    previous=$(readlink "$PROGRAM/current")
    if (( rollback )); then
        [[ -z $archive$digest$repo$requested ]] || die '--rollback 应单独使用。'
        candidate=$(readlink "$PROGRAM/previous") || die '没有可回滚的软件版本。'
    else
        BOOTSTRAP_TMP=$(mktemp -d)
        if [[ -n $requested ]]; then safe_version "$requested" || die '版本号必须为 MAJOR.MINOR.PATCH。'; fi
        if [[ -n $repo ]]; then
            [[ -z $archive$digest && $repo =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+$ ]] || die '请指定一个 GitHub owner/repo。'
            local -a curl_opts=(-fLsS --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 90)
            url="https://github.com/$repo/releases/latest/download"
            if [[ -n $requested ]]; then url="https://github.com/$repo/releases/download/v$requested"; fi
            file="$APP.tar.gz"
            archive="$BOOTSTRAP_TMP/$file"
            curl "${curl_opts[@]}" --max-filesize 16777216 "$url/$file" -o "$archive"
            listing=$(curl "${curl_opts[@]}" --max-filesize 4096 "$url/$file.sha256")
            read -r digest _ <<< "$listing"
        fi
        [[ -f $archive && $digest =~ ^[a-fA-F0-9]{64}$ ]] || die '更新需要 --repo 或 --archive 和 --sha256。'
        # Copy once before hashing, so a caller cannot swap or edit the validated input.
        local archive_copy="$BOOTSTRAP_TMP/archive.input"
        cp -- "$archive" "$archive_copy"
        [[ $(sha256sum < "$archive_copy" | cut -d' ' -f1) == "${digest,,}" ]] || die 'SHA-256 不匹配。'
        helper unpack "$archive_copy" "$BOOTSTRAP_TMP" release
        version=$(cat "$BOOTSTRAP_TMP/$APP/VERSION")
        safe_version "$version" || die '归档 VERSION 无效。'
        [[ -z $requested || $requested == "$version" ]] || die '归档版本与指定版本不同。'
        release_stage "$BOOTSTRAP_TMP/$APP" "$version"
        candidate="$PROGRAM/releases/$version"
    fi
    [[ $candidate == "$PROGRAM"/releases/* && -x $candidate/rfm.sh ]] || die '目标版本不完整。'
    if [[ $candidate == "$previous" ]]; then say "已是当前版本 $VERSION"; return; fi
    local unit
    for unit in "${UNIT_NAMES[@]}"; do
        if ! [[ -f /etc/systemd/system/$unit && ! -L /etc/systemd/system/$unit ]] ||
           ! cmp -s "$previous/systemd/$unit" "/etc/systemd/system/$unit"; then
            die "服务文件 $unit 已被修改。"
        fi
        [[ -f $candidate/systemd/$unit ]] || die "候选版本缺少服务 $unit。"
    done
    "$candidate/rfm.sh" internal verify-release
    printf '%s\n' "$previous" > "$PROGRAM/update-pending.next"
    mv -Tf "$PROGRAM/update-pending.next" "$PROGRAM/update-pending"
    RELEASE_ARMED=1
    atomic_link "$candidate" "$PROGRAM/current"
    install_units "$candidate"
    systemctl daemon-reload
    if systemctl is-active --quiet "$UNIT"; then
        systemctl reload "$UNIT"
        wait_generation "$(readlink "$ACTIVE")"
    fi
    atomic_link "$previous" "$PROGRAM/previous"
    rm -f -- "$PROGRAM/update-pending"
    RELEASE_ARMED=0
    say "管理工具版本 $(cat "$candidate/VERSION")"
}

uninstall_manager() {
    local mode=$1 unit path current_user
    if ! owned "$PROGRAM" || ! owned "$STATE" || ! owned "$LOG"; then die '找不到完整的 RFM 管理目录。'; fi
    [[ $mode == --keep-data || $mode == --purge ]] || die '请选择 --keep-data 或 --purge。'
    for unit in "${UNIT_NAMES[@]}"; do
        path="/etc/systemd/system/$unit"
        if ! [[ -f $path && ! -L $path ]] || ! cmp -s "$path" "$PROGRAM/current/systemd/$unit"; then
            die "服务路径 $path 已更改。"
        fi
    done
    systemctl disable --now "$APP-renew.timer" "$APP-rotate.timer" "$UNIT" >/dev/null
    systemctl stop "$APP-renew.service" "$APP-rotate.service"
    for unit in "${UNIT_NAMES[@]}"; do rm -f -- "/etc/systemd/system/$unit"; done
    systemctl daemon-reload
    if [[ -L $CLI && $(readlink "$CLI") == "$PROGRAM/current/rfm.sh" ]]; then rm -f -- "$CLI"; fi
    current_user=$(getent passwd "$WORKER" | cut -d: -f3,4)
    if [[ -n $current_user && -f $STATE/worker-owned && $current_user == "$(cat "$STATE/worker-owned")" ]]; then
        userdel "$WORKER"
        rm -f -- "$STATE/worker-owned"
    fi
    rm -rf -- "$PROGRAM"
    if [[ $mode == --purge ]]; then
        rm -rf -- "$STATE" "$LOG"
    else
        chgrp root "$LOG"
        chmod 0700 "$LOG"
        say "已保留证书和站点数据 · $STATE · $LOG"
    fi
    say 'RFM 服务和管理工具已卸载。'
}
