# m-ui Admin Panel

[简体中文](README.md) · [English](README.en.md)<br>
[Website](https://www.v2ray-agent.com/) · [GitHub preview](https://github.com/mack-a/m-ui-preview)

## Overview

m-ui centrally manages Xray nodes and user subscriptions. Install Admin on the panel server and Agent on each VPS you want to manage.

## Supported environments

- Debian 12/13 and Ubuntu 22.04/24.04 with systemd.
- Admin and Agent support Linux amd64 (x86_64) and arm64 (aarch64).
- Requires Bash, Python 3.9 or later, curl with HTTP/2 support, and OpenSSL 3 or later.
- Debian 13 is recommended for new deployments.

## Install

### Admin

Run as root on the panel server:

```bash
curl -qfsSLo /root/mui-install.sh https://raw.githubusercontent.com/mack-a/m-ui-preview/main/scripts/install.sh && bash /root/mui-install.sh --lang en
```

Follow the prompts to install and initialize Admin. Run `mui --lang en` to reopen the management menu.

### Agent

Generate an install command from the Nodes page in Admin, then run the complete command as root on the target VPS.

## Uninstall

- Remove only the local Agent and managed Xray, keeping Admin and Caddy: `mui --uninstall-agent`
- Remove all local m-ui services and data: `mui --lang en --uninstall`
- Choose which components to remove: run `mui --lang en` and select **Uninstall**.

Full uninstall deletes local m-ui data. Back up anything you need first.
