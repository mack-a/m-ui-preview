# m-ui

[简体中文](README.md) · English

Install Admin on the server that will host your control panel. Then use the panel to generate an Agent install command for each VPS you want to manage.

## Requirements

We recommend **Debian 13** for new deployments. Based on the package versions in each distribution’s default repositories, the recommended minimum for both Admin and Agent is **Debian 12** or **Ubuntu 22.04 LTS**.

| Operating system | Compatibility |
| --- | --- |
| Debian 13 | Admin and Agent have passed end-to-end tests on amd64 hosts. |
| Debian 12, Ubuntu 22.04 LTS, Ubuntu 24.04 LTS | The default repositories provide compatible dependency versions. We haven’t verified the full installation process on each release. |
| Debian 11, Ubuntu 20.04 LTS | Both ship with OpenSSL 1.1.1. The installer requires OpenSSL 3.0 or later. |

- **Both Admin and Agent support Linux amd64 (x86_64) and arm64 (aarch64)**. The installer automatically selects the package for your host. Installing Admin on ARM64 requires the installer and release assets from v0.0.4 or later.
- Each host needs systemd, Bash, Python 3.9 or later, curl with HTTP/2 support, and OpenSSL 3 or later.
- For Admin, use a public IPv4 address or point a domain name at the panel server.

## Install Admin

Run this command as root on the panel server to open the installer in English.

```bash
curl -qfsSLo /root/mui-install.sh https://raw.githubusercontent.com/mack-a/m-ui-preview/main/scripts/install.sh && bash /root/mui-install.sh --lang en
```

1. Choose **Install Admin**. Select **Domain name**, **Public IPv4**, or **10-year self-signed IP certificate**. For a domain, the installer checks every A and AAAA record the server resolves. If it cannot verify an address or a record points elsewhere, correct the DNS records and try again.
2. In your cloud firewall or security group, allow inbound TCP traffic on the panel port shown in the terminal. If the installer lists a certificate validation port (80 or 443), keep that port open for automatic renewal.
3. Open the **Setup link** from the terminal and create your administrator account and password. For a self-signed certificate, first compare the SHA-256 fingerprint in your browser with the one in the terminal. **Keep the setup link private.**

Public certificates use TCP 80 (HTTP-01) first. If the port is busy or the certificate authority cannot reach it, the installer explains the problem and offers TCP 443 (TLS-ALPN-01) when available. Enter `y` to switch or press Enter to stop. For other errors, follow the terminal instructions. To inspect recent Caddy logs, run `journalctl -u m-ui-caddy.service -n 80 --no-pager`.

### Return to the menu

Run `mui --lang en` to reopen the English menu. If another program already uses `mui`, run `bash /etc/m-ui/install.sh --lang en`. If Admin is installed but you have not created your account, choose **Continue setup** for a new link.

If certificate issuance fails or you interrupt the first installation, reopen the menu and choose how to proceed.

- Enter `y` to resume with the saved panel address and validation port.
- Enter `n` to remove the Caddy site configuration and firewall rules added by this attempt. Choose **Install Admin** to select a different certificate mode or domain. The installer will no longer prompt you to reuse the previous settings.
- Press Enter to keep the saved settings and return to the main menu.

The menu shows the management script version. You can also run `mui --version`. Admin and Agent versions can differ from the script version after separate upgrades.

## Install Agent

1. Open **Nodes** in the English panel and select **Add node**. Check the token lifetime and maximum uses, then select **Generate install command**.
2. Copy the entire command and run it as root on the target VPS. The command includes a private enrollment token. **Do not share it.**
3. Return to the panel, use the button to check the node status, and confirm that the node is **Online**.

The English panel adds `MUI_LANG=en` to the command. If you copied a command from the Chinese panel, type `MUI_LANG=en` followed by a space and paste the entire command on the same line. Keep the download URL, checksum, token, and any certificate fingerprint intact.

Starting with v0.0.3, each fresh Agent installation gets a random UUID. VPS instances with the same `/etc/machine-id` can enroll separately. The installer blocks duplicate installs. Restarts, upgrades and resuming an interrupted installation keep the same UUID. Install Agent separately on each VPS and avoid copying an existing Agent directory.

**Reinstalling after an uninstall creates a new node.** The new node does not inherit the old configuration or permissions. The previous record stays in the panel. If you are replacing a node, verify which record belongs to the old installation before disabling or removing it.

If enrollment fails, the installer shows the cause and any available Admin error code. If the token has expired, was revoked or has reached its usage limit, follow the prompt to generate a new command.

If enrollment stops or times out, check whether the panel already lists the node. Run `journalctl -u m-ui-agent.service -n 80 --no-pager` on the VPS for details. If only the first heartbeat is pending, keep the local identity and let Agent reconnect.

### Choose a language

Both scripts default to Simplified Chinese. Put `--lang en` before other arguments for English or `--lang zh` for Chinese. To use English for all subsequent commands in the current shell, run `export MUI_LANG=en`. An explicit `--lang` takes precedence.

```bash
bash install.sh --lang en --help
bash install-agent.sh --lang en --help
mui --lang en
```

## Disable or re-enable a node

Open the node details and go to **Settings** → **Node management**.

- **Disable node** stops new tasks and excludes the node from newly generated subscriptions. Group assignments, configuration, monitoring, and scheduled tasks are retained.
- After you select **Re-enable node**, review the configuration and permissions. Then start Xray manually under **Services**.

With updated Admin and Agent versions, an Agent installed by the script tries to stop managed Xray when it receives a disable notification. Stopping Xray interrupts existing connections. Losing connectivity alone does not stop Xray. An offline Agent must reconnect while the node is still disabled to receive the notification.

The panel cannot confirm that Xray has stopped. If the Agent is old, unreachable, or reports a failure, check the process on the VPS and stop managed Xray manually if necessary.

## Uninstall Agent and remove the node

**Uninstall Agent on the VPS before removing the node from the panel.** Uninstalling interrupts proxy connections and permanently deletes the local Agent, node identity, keys, database, managed certificates, and managed Xray. Back up anything you need first.

1. Open **Settings** → **Node management** in the node details. Choose **Uninstall Agent** or **Remove node** and verify the target host. For a batch removal, repeat the local steps on every target VPS.
2. As root, run `mui --lang en --uninstall-agent`. Review the scope and enter `y` to confirm or press Enter to cancel. This keeps Admin and Caddy on the same host. On older scripts, run `mui` and choose **Uninstall Agent**. If Admin is also installed, choose **Uninstall** → **Agent**. **Do not choose All.**
3. Wait for the terminal to confirm completion, then check that the panel shows **Offline**. Disabled nodes stay **Disabled**. An offline status alone cannot confirm removal.
4. Return to **Node management** and select **Remove node**. Check other nodes for outbound configurations that still refer to the removed node.

The uninstaller skips files that are already gone and continues removing the remaining managed files. It stops if a service definition was replaced or a service cannot be stopped.

Removing the panel record does not stop or uninstall software on the VPS. The panel clears group bindings and inbound user selections, archives monitoring and scheduled tasks, and retains users, groups, authorization snapshots, revocations, and audit history. To reconnect the VPS, enroll it as a new node.

## Uninstall all of m-ui on this host

Choose **Uninstall all of m-ui (including leftover files)** in the menu or run `mui --lang en --uninstall` as root. This works even if Admin or Agent never finished installing. If the shortcut is missing, the installed script is too old, or the installation record is damaged, download the current management script and run `bash /root/mui-install.sh --lang en --uninstall` to skip installation and recovery.

**Copy any backups you need outside the project directories first.** Check the host and service list. Enter `y` to confirm or press Enter to cancel. The installer stops and removes local m-ui services, including dedicated Caddy, managed Xray and the privileged helper. It removes the project's `mui` shortcut and permanently deletes `/etc/m-ui` and the legacy `/etc/mui` directory, including databases, backups, certificates, keys and installation progress.

Only system accounts, groups and firewall rules verified as created by the installer are removed. To keep Admin on the same host, use `mui --lang en --uninstall-agent`.
