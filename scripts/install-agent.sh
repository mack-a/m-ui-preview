#!/usr/bin/env bash
# Published from the same tag as Admin. This entry point never manages existing services.
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
tag='v0.0.1'
[[ $tag != @* ]] || tag=dev
case "${1:-}" in
    --version)
        printf '%s\n' "$tag"
        exit ;;
    --uninstall)
        echo '卸载方式: 此命令已停用。请运行 mui，选择「卸载 Agent」。' >&2
        exit 2 ;;
    --diagnose)
        printf '\n%s\n' '---------- Agent 诊断 ----------'
        printf '脚本版本: %s\n' "$tag"
        systemctl show m-ui-agent.service -p ActiveState -p SubState -p Result |
            while IFS='=' read -r key value; do
                case "$key" in
                    ActiveState) printf '服务状态: %s\n' "$value" ;;
                    SubState) printf '运行状态: %s\n' "$value" ;;
                    Result) printf '执行结果: %s\n' "$value" ;;
                esac
            done
        exit ;;
    --upgrade)
        echo '升级方式: 请在面板节点详情中升级 Agent。' >&2
        exit 2 ;;
    -h|--help)
        printf '脚本版本: %s\n' "$tag"
        echo '运行 bash install-agent.sh --version 查看安装脚本版本。'
        echo '安装方式: 从 Admin 面板复制安装命令。'
        echo '参数顺序: 面板 HTTPS 地址、接入令牌、证书指纹（仅自签名）。'
        echo '兼容参数: --server、--enrollment-token、--agent-version 和 --tls-fingerprint。'
        exit ;;
esac

printf '\n%s\n' '---------- 安装 Agent ----------'
printf '脚本版本: %s\n' "$tag"
[[ $EUID == 0 && $(uname -s) == Linux && -d /run/systemd/system ]] || {
    echo '环境检查失败: 请在 Linux systemd 主机上以 root 身份运行。' >&2
    exit 1
}
# A previous incomplete operation must be reconciled by the trusted local manager.
root=/etc/m-ui
for path in "$root/mui-agent" /etc/systemd/system/m-ui-agent.service; do
    if [[ -e $path || -L $path ]]; then
        echo '安装状态: 检测到已安装 Agent。' >&2
        echo '重装方式: 先运行 mui 卸载 Agent，再从面板复制新的安装命令。' >&2
        exit 1
    fi
done

digest='64b3da1c111f0fb105c8adf7f29507d9f6b418d1532b542dfd01d69395b7e302'
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && $digest =~ ^[0-9a-f]{64}$ ]] || {
    echo '版本检查失败: 请使用面板生成的正式发布版本安装命令。' >&2
    exit 1
}
if [[ ${1:-} == https://* ]]; then
    # The panel pins this exact script by digest, so its release tag is authoritative.
    case $# in
        2) set -- --server "$1" --enrollment-token "$2" --agent-version "$tag" ;;
        3) set -- --server "$1" --enrollment-token "$2" --agent-version "$tag" --tls-fingerprint "$3" ;;
        *) echo '安装参数错误，请重新复制完整的安装命令。' >&2; exit 2 ;;
    esac
fi
work="$(mktemp -d /tmp/mui-agent.XXXXXXXX)"
trap 'rm -rf -- "$work"' EXIT
file="$work/install.sh"
printf '正在下载并验证: 管理脚本 %s\n' "$tag"
curl -qfsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 120 \
    "https://raw.githubusercontent.com/mack-a/m-ui-preview/$tag/scripts/install.sh" -o "$file"
printf '%s  %s\n' "$digest" "$file" | sha256sum -c - >/dev/null
bash "$file" --authorized-agent "$@"
