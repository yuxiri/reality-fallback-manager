#!/usr/bin/env bash
# Download and verify the versioned package before invoking the local installer.
set +x
set -euo pipefail
umask 077

readonly repository=yuxiri/reality-fallback-manager
readonly package=reality-fallback-manager
readonly default_version=0.1.5
readonly default_sha256=87ac5a0e20550a9f52e191fea6822abcc3d05e4e27a7c8e6e417d56c32f56cfc

fail() {
    printf 'RFM: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: bash bootstrap.sh [--version VERSION] [--sha256 HASH] [--update | -- INSTALL OPTIONS]
With no install options, opens the normal interactive installer in a terminal.
Downloads the public installation archive over HTTPS.
EOF
}

version=$default_version
checksum=
update=0
while (($#)); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        --update) update=1; shift ;;
        --version|--sha256)
            (($# >= 2)) || fail "$1 需要一个值。"
            if [[ $1 == --version ]]; then version=${2#v}; else checksum=$2; fi
            shift 2
            ;;
        --) shift; break ;;
        *) fail '请在 -- 后传入 install.sh 的参数。' ;;
    esac
done

[[ $version =~ ^(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})\.(0|[1-9][0-9]{0,4})$ ]] ||
    fail '版本号格式应为 MAJOR.MINOR.PATCH。'
known_checksum=
case $version in
    "$default_version") known_checksum=$default_sha256 ;;
    0.1.0) known_checksum=4aeff88676af21adddab823872cf224927ef82ec2d62fb9e7d390d34eb4b1de5 ;;
    0.1.1) known_checksum=2232db042355ffefae01df76bd224b4cfb24d6cea2fb8f962af00df94ff37372 ;;
    0.1.2) known_checksum=8951c204d3d26fe801d044b1ec438c631e55e967f50142a55be7d0dc5eef2ad1 ;;
    0.1.3) known_checksum=8b013bffac8d25f0ef1f7b95962a60b588a9318393d63f393fbf331e65ddd969 ;;
    0.1.4) known_checksum=812f751dec7d23372708f53f4f007a427b58873366a65e1fee0c7237216430b8 ;;
esac
if [[ -n $known_checksum ]]; then
    [[ -z $checksum || ${checksum,,} == "$known_checksum" ]] || fail '指定摘要与此版本的已知摘要不一致。'
    checksum=$known_checksum
fi
[[ $checksum =~ ^[a-fA-F0-9]{64}$ ]] || fail '请为该版本提供从可信渠道取得的 SHA-256。'
if (( update )); then
    (($# == 0)) || fail '--update 不接收安装选项。'
    [[ -x /usr/local/sbin/rfm ]] || fail '未安装 RFM，请直接执行安装命令。'
fi

for command_name in curl sha256sum tar mktemp; do
    command -v "$command_name" >/dev/null || fail "缺少命令 $command_name。"
done
launcher=(bash)
if (( EUID != 0 )); then
    command -v sudo >/dev/null || fail '安装需 root 权限，请准备 sudo。'
    launcher=(sudo bash)
fi

temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

archive="$temporary/$package.tar.gz"
asset_path="v$version/$package.tar.gz"
curl_options=(-fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10
    --max-time 120 --max-filesize 16777216 --output "$archive")
if ! curl "${curl_options[@]}" "https://raw.githubusercontent.com/$repository/dist/$asset_path" 2>/dev/null; then
    curl "${curl_options[@]}" -H 'Accept: application/vnd.github.raw+json' \
        "https://api.github.com/repos/$repository/contents/$asset_path?ref=dist" ||
        fail '下载安装包失败。请检查网络及版本号。'
fi
printf '%s  %s\n' "${checksum,,}" "$archive" | sha256sum --check --status ||
    fail '安装包 SHA-256 校验失败。'
if (( update )); then
    "${launcher[@]}" /usr/local/sbin/rfm update --archive "$archive" --sha256 "$checksum" --version "$version"
    exit
fi
tar -xzf "$archive" -C "$temporary"
root="$temporary/$package"
[[ -f $root/VERSION && -f $root/install.sh && $(< "$root/VERSION") == "$version" ]] ||
    fail '归档版本或安装入口无效。'

"${launcher[@]}" "$root/install.sh" "$@"
