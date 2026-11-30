#!/usr/bin/env bash
# Download and verify the versioned package before invoking the local installer.
set +x
set -euo pipefail
umask 077

readonly repository=yuxiri/reality-fallback-manager
readonly package=reality-fallback-manager
readonly default_version=0.1.0
readonly default_sha256=4aeff88676af21adddab823872cf224927ef82ec2d62fb9e7d390d34eb4b1de5

fail() {
    printf 'RFM: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Usage: bash bootstrap.sh [--version VERSION] [--sha256 HASH] [-- INSTALL OPTIONS]
With no install options, opens the normal interactive installer in a terminal.
Log in to GitHub CLI as a user with repository access before running the script.
EOF
}

version=$default_version
checksum=
while (($#)); do
    case $1 in
        -h|--help) usage; exit 0 ;;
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
if [[ $version == "$default_version" ]]; then
    [[ -z $checksum || ${checksum,,} == "$default_sha256" ]] || fail '指定摘要与此版本的已知摘要不一致。'
    checksum=$default_sha256
fi
[[ $checksum =~ ^[a-fA-F0-9]{64}$ ]] || fail '请为该版本提供从可信渠道取得的 SHA-256。'

for command_name in gh base64 sha256sum tar mktemp; do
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
asset="repos/$repository/contents/v$version/$package.tar.gz?ref=dist"
# Decode the API's JSON representation to keep binary bytes intact across gh versions.
gh api --hostname github.com --jq 'select(.encoding == "base64") | .content' "$asset" |
    base64 --decode > "$archive" ||
    fail '下载安装包失败。请检查 gh 登录和私有仓库访问权限。'
printf '%s  %s\n' "${checksum,,}" "$archive" | sha256sum --check --status ||
    fail '安装包 SHA-256 校验失败。'
tar -xzf "$archive" -C "$temporary"
root="$temporary/$package"
[[ -f $root/VERSION && -f $root/install.sh && $(< "$root/VERSION") == "$version" ]] ||
    fail '归档版本或安装入口无效。'

"${launcher[@]}" "$root/install.sh" "$@"
