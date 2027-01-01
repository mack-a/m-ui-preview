# m-ui 管理面板

[简体中文](README.md) · [English](README.en.md)<br>
[官网](https://www.v2ray-agent.com/) · [GitHub 预览版](https://github.com/mack-a/m-ui-preview)

## 简介

m-ui 用于集中管理 Xray 节点和用户订阅。Admin 安装在面板服务器，Agent 安装在需要管理的 VPS。

## 支持环境

- Debian 12/13、Ubuntu 22.04/24.04，需使用 systemd。
- Admin 和 Agent 支持 Linux amd64（x86_64）与 arm64（aarch64）。
- 需要 Bash、Python 3.9 或更高版本、支持 HTTP/2 的 curl 和 OpenSSL 3 或更高版本。
- 新部署建议使用 Debian 13。

## 安装

### Admin

在面板服务器上以 root 身份运行：

```bash
curl -qfsSLo /root/mui-install.sh https://raw.githubusercontent.com/mack-a/m-ui-preview/main/scripts/install.sh && bash /root/mui-install.sh
```

按提示完成安装和初始化。之后运行 `mui` 可重新打开管理菜单。

### Agent

在 Admin 面板的节点页生成安装命令，然后以 root 身份在目标 VPS 上运行完整命令。

## 卸载

- 仅卸载本机 Agent 和受管 Xray，保留同机 Admin 与 Caddy：`mui --uninstall-agent`
- 卸载本机全部 m-ui 服务和数据：`mui --uninstall`
- 交互选择卸载范围：运行 `mui`，选择“卸载”。

完整卸载会删除本机 m-ui 数据。需要保留的数据请先备份。
