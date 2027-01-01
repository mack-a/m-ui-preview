#!/usr/bin/env bash
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
exec python3 -I -c 'import os; manager_body=os.fdopen(3,"rb").read(); exec(compile(manager_body, "install.sh", "exec"))' "$@" 3<<'MUI_MANAGER'
# A self-contained release artifact. The embedded manager uses only Python's
# standard library. Keep stdin for the operator, including destructive prompts.
import argparse
import base64
import contextlib
import errno
import fcntl
import grp
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import platform
import pwd
import re
import secrets
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.parse
import uuid


def language_args(argv):
    # Only consume a leading option. Never scan enrollment credentials for flags.
    lang = os.environ.get("MUI_LANG") or "zh"
    if argv[:1] == ["--lang"]:
        lang = argv[1] if len(argv) > 1 else ""
        argv = argv[2:]
    elif argv and argv[0].startswith("--lang="):
        lang = argv[0].split("=", 1)[1]
        argv = argv[1:]
    if lang not in ("zh", "en"):
        print("Usage: --lang en | --lang zh", file=sys.stderr)
        sys.exit(2)
    return lang == "en", argv


ENGLISH, ARGS = language_args(sys.argv[1:]) if __name__ == "__main__" else (False, [])


def tr(zh, en, *values):
    message = en if ENGLISH else zh
    return message.format(*values) if values else message


TAG = "v0.0.4"
if TAG.startswith("@"):
    TAG = "dev"
REPO = "mack-a/m-ui-preview"
RELEASE_KEY = "MCowBQYDK2VwAyEAMgnZKpj27XkoDAElNvA1wHUGdJIL6Ycz6lAfeVgAkPo="
HELPER_KEY = "MCowBQYDK2VwAyEAPC0ifCxbPLVqbbVtmh/cHKa2wH56AGXJcU3CSlZ3H2Q="
ROOT = Path("/etc/m-ui")
LEGACY_ROOT = Path("/etc/mui")
RUN = ROOT / "run"
STATE = ROOT / "installation.json"
PENDING = RUN / "installing.json"
MANAGER = ROOT / "install.sh"
LINK = Path("/usr/local/bin/mui")
SYSTEM = Path("/etc/systemd/system")
MOUNTINFO = Path("/proc/self/mountinfo")
ADMIN, CADDY, AGENT, XRAY = [ROOT / ("mui-" + n) for n in ("admin", "caddy", "agent", "xray")]
TLS_STATE = CADDY / "state"
HELPER = ROOT / "bin/m-ui-privileged"
CFILE = CADDY / "Caddyfile"
CBIN = CADDY / "bin/caddy"
CERT = CADDY / "tls/server.crt"
KEY = CADDY / "tls/server.key"
SIDE = {"admin": ADMIN, "agent": AGENT, "caddy": CADDY, "xray": XRAY}
UNITS = {"admin": "m-ui", "caddy": "m-ui-caddy", "agent": "m-ui-agent",
         "helper": "m-ui-privileged", "xray": "xray"}
LABEL = {"admin": "Admin", "agent": "Agent", "caddy": "Caddy", "xray": "Xray", "helper": tr("特权助手", "Privileged helper")}
URL_FLAGS = ["curl", "-qfsSL", "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "10"]
DUPLICATE = tr(
    "检测到已安装 Agent。如需重装，请先运行 mui 卸载 Agent，再从面板复制新的安装命令。",
    "Agent is already installed. To reinstall, run mui --lang en to uninstall Agent first, then copy a new install command from the panel.")


def color(text,code):
    if sys.stdout.isatty() and "NO_COLOR" not in os.environ and os.environ.get("TERM")!="dumb":
        return f"\033[{code}m{text}\033[0m"
    return text


def heading(title):
    print("\n"+color(f"---------- {title} ----------","1;36"))


def field(label,value):
    print(color(label+":","36"),value,flush=True)


def ask(label):
    return input(color(label+":","1;33")+" ")


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def run(*args, check=True, **kwargs):
    return subprocess.run([str(a) for a in args], check=check, stdout=subprocess.PIPE, **kwargs)


def output(*args):
    return run(*args).stdout.decode().strip()


def exists(path):
    return os.path.lexists(path)


def owned(path, directory=False):
    info = path.lstat()
    kind = stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode) and info.st_nlink == 1
    require(kind and info.st_uid == 0 and not info.st_mode & 0o022, tr("路径归属或权限异常: {}", "Unexpected ownership or permissions on {}", path))


def directory(path, mode=0o755, user=0, group=0):
    require(not path.is_symlink(), tr("拒绝符号链接: {}", "Refusing to follow the symbolic link {}", path))
    if not path.exists():
        path.mkdir(mode=mode)
    if isinstance(user, str):
        user = pwd.getpwnam(user).pw_uid
    if isinstance(group, str):
        group = grp.getgrnam(group).gr_gid
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid in (0,user), tr("目录归属异常: {}", "Unexpected directory owner for {}", path))
    os.chown(path, user, group)
    path.chmod(mode)


def sync_dir(path):
    fd = os.open(path, os.O_DIRECTORY | os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write(path, data, mode=0o600, user=0, group=0):
    if isinstance(data, str):
        data = data.encode()
    if isinstance(user, str):
        user = pwd.getpwnam(user).pw_uid
    if isinstance(group, str):
        group = grp.getgrnam(group).gr_gid
    require(not path.is_symlink(), tr("拒绝符号链接: {}", "Refusing to follow the symbolic link {}", path))
    tmp = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
    try:
        with tmp:
            tmp.write(data)
            tmp.flush()
            os.fchown(tmp.fileno(), user, group)
            os.fchmod(tmp.fileno(), mode)
            os.fsync(tmp.fileno())
        os.replace(tmp.name, path)
        sync_dir(path.parent)
    finally:
        Path(tmp.name).unlink(missing_ok=True)


def save(path, obj):
    write(path, json.dumps(obj, sort_keys=True, ensure_ascii=False)+"\n")


def unique(pairs):
    result = {}
    for k, v in pairs:
        require(k not in result, tr("清单字段重复", "Duplicate field in the manifest"))
        result[k] = v
    return result


def read_json(path):
    owned(path)
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def version(tag):
    require(re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag or ""), tr("版本号无效", "Invalid version number"))
    return tuple(map(int,tag[1:].split(".")))


def fetch(url, path, limit=134217728):
    run(*URL_FLAGS, "--max-time", 180, "--max-filesize", limit, "-o", path, url)
    require(0 < path.stat().st_size <= limit, tr("下载大小异常: {}", "Unexpected download size for {}", path.name))
    return path.read_bytes()


def verify(key, message, signature, tmp):
    # Write the exact byte sequence signed by cmd/release-manifest, including
    # the final LF. Shell command substitution would strip it.
    write(tmp / "pub", f"-----BEGIN PUBLIC KEY-----\n{key}\n-----END PUBLIC KEY-----\n")
    write(tmp / "record", message)
    write(tmp / "sig", base64.b64decode(signature.strip(), validate=True))
    run("openssl", "pkeyutl", "-verify", "-pubin", "-inkey", tmp/"pub", "-rawin",
        "-in", tmp/"record", "-sigfile", tmp/"sig")


def signed_json(tag, name, tmp):
    version(tag)
    base = f"https://github.com/{REPO}/releases/download/{tag}/{name}"
    body = fetch(base, tmp/name, 65536)
    verify(RELEASE_KEY, body, fetch(base+".sig", tmp/(name+".sig"), 1024), tmp)
    obj = json.loads(body, object_pairs_hook=unique)
    require(obj["repository"] == REPO and obj["releaseTag"] == tag and obj["schemaVersion"] == 1, tr("发布标识不匹配", "Release identity mismatch"))
    return obj


def release_asset(manifest, component, arch, tmp):
    prefix = "m-ui_linux_" if component == "m-ui-admin" else "m-ui-agent_linux_"
    name = prefix + arch + ("" if component == "m-ui-admin" else ".tar.gz")
    assets = manifest["assets"]
    matches = [a for a in assets if a["name"] == name]
    require(1 <= len(assets) <= 16 and len(set(a["name"] for a in assets)) == len(assets)
            and len(matches)==1, tr("发布清单缺失或重复: {}", "Missing or duplicate manifest entry for {}", name))
    asset = matches[0]
    require(asset["component"] == component and asset["architecture"] == arch and asset["os"] == "linux"
            and 0 < asset["size"] <= 134217728, tr("发布信息不匹配: {}", "Release metadata mismatch for {}", name))
    tag = manifest["releaseTag"]
    data = fetch(f"https://github.com/{REPO}/releases/download/{tag}/{name}", tmp/name)
    require(len(data)==asset["size"] and sha(data)==asset["sha256"], tr("校验失败: {}", "Verification failed for {}", name))
    return tmp/name


def unpack(package, names, tmp):
    # Never materialize arbitrary archive paths, links or special entries.
    with tarfile.open(package, "r:gz") as archive:
        seen = set()
        for item in archive:
            if item.name not in names:
                continue
            require(item.name not in seen and item.isfile() and 0 < item.size <= 268435456, tr("归档条目异常", "Invalid archive entry"))
            seen.add(item.name)
            with archive.extractfile(item) as stream:
                write(tmp/item.name, stream.read(), 0o755)
        require(seen == set(names), tr("安装包缺少程序或签名", "The package is missing a program or signature"))


def stage_release(tmp, tag, role, arch):
    index = signed_json(tag, "m-ui-install.json", tmp)
    manager = fetch(f"https://raw.githubusercontent.com/{REPO}/{tag}/scripts/install.sh", tmp/"install.sh", 2097152)
    require(sha(manager)==index["managerSHA256"], tr("管理脚本摘要不匹配", "Management script checksum mismatch"))
    manifest = signed_json(tag,"m-ui-release.json",tmp)
    require(manifest["channel"] == "stable" and manifest["signingKeyId"] == sha(base64.b64decode(RELEASE_KEY))
            and manifest["helperSigningKeyId"] == sha(base64.b64decode(HELPER_KEY)), tr("发布签名标识错误", "Invalid release signing key identifier"))
    if role=="admin":
        release_asset(manifest,"m-ui-admin",arch,tmp).rename(tmp/"m-ui")
    package = release_asset(manifest,"m-ui-agent",arch,tmp)
    names = ["m-ui-privileged","m-ui-privileged.sig"]
    if role=="agent":
        names.append("m-ui-agent")
    unpack(package,names,tmp)
    digest = sha((tmp/"m-ui-privileged").read_bytes())
    record = ("m-ui-privileged-signature-v1\ncomponent=m-ui-privileged\nos=linux\n"
              f"architecture={arch}\nversion={tag}\nsha256={digest}\n")
    verify(HELPER_KEY,record.encode(),(tmp/"m-ui-privileged.sig").read_bytes(),tmp)
    return index


def latest():
    data = json.loads(output(*URL_FLAGS,"--max-time",20,f"https://api.github.com/repos/{REPO}/releases/latest"))
    require(not data["draft"] and not data["prerelease"],tr("缺少正式发布版本", "No stable release found"))
    version(data["tag_name"])
    return data["tag_name"]


def caddy_asset(index, arch):
    # Older signed indexes only carry the amd64 package.
    assets = index.get("caddyByArch", {"amd64": index.get("caddy")})
    item = assets.get(arch) if isinstance(assets, dict) else None
    require(isinstance(item, dict), tr("缺少 Linux {} 的 Caddy 安装包", "Missing Caddy package for Linux {}", arch))
    tag = item["version"]
    version(tag)
    require(item["name"]==f"caddy_{tag[1:]}_linux_{arch}.tar.gz",
            tr("Caddy 版本或架构不匹配", "Caddy version or architecture mismatch"))
    return item


def stage_caddy(tmp, index, arch):
    item = caddy_asset(index, arch)
    tag, name = item["version"], item["name"]
    package = tmp/name
    data = fetch(f"https://github.com/caddyserver/caddy/releases/download/{tag}/{name}",package)
    require(sha(data)==item["sha256"], tr("Caddy 摘要不匹配", "Caddy checksum mismatch"))
    unpack(package,["caddy"],tmp)
    require(output(tmp/"caddy","version").split()[0]==tag, tr("Caddy 版本校验失败", "Caddy version check failed"))
    return tag


def unit(role):
    return UNITS[role]+".service"


def unitfile(role):
    return SYSTEM/unit(role)


def system(action,role,**kw):
    return run("systemctl",action,unit(role),**kw)


def active(role):
    return system("is-active",role,check=False,stderr=subprocess.DEVNULL).returncode==0


def stopped(role):
    result=run("systemctl","show",unit(role),"-p","ActiveState","--value",check=False)
    return result.stdout.strip() in (b"inactive",b"failed")


def check_unit(role, state, missing_ok=False):
    file=unitfile(role)
    if missing_ok and not exists(file):
        # A deleted fragment may still be loaded or have exposed a vendor unit.
        load_state=run("systemctl","show",unit(role),"-p","LoadState","--value",check=False)
        if load_state.stdout.strip()==b"not-found":
            return
    else:
        owned(file)
        require(sha(file.read_bytes())==state["units"][role], tr("服务定义已更改: {}", "Service definition has changed in {}", file))
    path=output("systemctl","show",unit(role),"-p","FragmentPath","--value")
    require(path==str(file) and not output("systemctl","show",unit(role),"-p","DropInPaths","--value"),
            tr("服务引用了外部配置: {}", "Service uses external configuration in {}", file))


def new_state():
    return {"roles":{}, "users":{}, "units":{}, "ports":{}, "shared":{}, "schema":1}


def load():
    if exists(ROOT):
        owned(ROOT,True)
    if exists(RUN):
        owned(RUN,True)
    if not exists(STATE):
        return new_state()
    state=read_json(STATE)
    require(state["schema"] in (1,2) and set(state["roles"]) <= {"admin","agent"}, tr("不支持的安装记录", "Unsupported installation record"))
    if state["schema"]==2:
        require(isinstance(state.get("reused"),dict) and set(state["reused"]) <= set(state["users"])
                and all(k in ("user","group") for k in state["reused"].values()),tr("复用账户记录异常", "Invalid record of reused accounts"))
    return state


@contextlib.contextmanager
def operation_lock():
    for path in [ROOT,RUN]:
        if not exists(path):
            path.mkdir(mode=0o755,exist_ok=True)
            path.chmod(0o755)
        owned(path,True)
    lock=RUN/"update.lock"
    fd=os.open(lock,os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK,0o600)
    try:
        owned(lock)
        require(stat.S_IMODE(os.fstat(fd).st_mode)==0o600,tr("操作锁权限异常", "Invalid permissions on the operation lock"))
        fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


@contextlib.contextmanager
def exclusive(snapshot, resume=False):
    with operation_lock():
        require(load()==snapshot,tr("安装范围已改变，请重新确认", "The installation scope has changed. Confirm it again."))
        require(resume==exists(PENDING),tr("操作进度已变化，请重新运行 mui", "Progress has changed. Run mui --lang en again."))
        for path in (RUN/"installer.lock",RUN/"admin-update.json",RUN/"agent-update.json",
                     ADMIN/"bin/m-ui.previous",AGENT/"bin/m-ui-agent.previous"):
            require(not exists(path),tr("升级事务未结束: {}", "An upgrade is still pending at {}", path))
        yield


def accounts(role):
    return ["admin","caddy"] if role=="admin" else ["xray","agent"]


def owned_dirs(role):
    return [ADMIN,CADDY,TLS_STATE] if role=="admin" else [AGENT,XRAY,ROOT/"acme"]


def lookup(source, name):
    try:
        return source(name)
    except KeyError:
        return None


def system_uid_max():
    path=Path("/etc/login.defs")
    settings=dict(re.findall(r"^(UID_MIN|SYS_UID_MAX)\s+(\d+)\b",path.read_text(),re.M)) if path.exists() else {}
    return int(settings.get("SYS_UID_MAX",int(settings.get("UID_MIN",1000))-1))


def existing_account(part):
    name="mui-"+part
    user=lookup(pwd.getpwnam,name)
    group=lookup(grp.getgrnam,name)
    if not group:
        require(not user,tr("{} 缺少同名主组，不能复用", "Cannot reuse {} without a primary group of the same name", name))
        return [None,None]
    gid=group.gr_gid
    users=pwd.getpwall()
    require(gid>0 and not any(g.gr_gid==gid and g.gr_name!=name for g in grp.getgrall()),
            tr("{} 的 GID 不独立，不能复用", "Cannot reuse {} because its group ID is shared", name))
    members={name} if user else set()
    # Agent may already be a supplementary member of the Xray service group.
    if part=="xray" and lookup(pwd.getpwnam,"mui-agent"):
        members.add("mui-agent")
    require(set(group.gr_mem)<=members and not any(u.pw_gid==gid and u.pw_name!=name for u in users),
            tr("{} 组有其他成员，不能复用", "Cannot reuse the group {} because it has other members", name))
    if not user:
        return [None,gid]
    uid=user.pw_uid
    require(0<uid<=system_uid_max() and not any(u.pw_uid==uid and u.pw_name!=name for u in users),
            tr("{} 不是独立的系统用户，不能复用", "Cannot reuse {} because it is not a dedicated system user", name))
    require(user.pw_gid==gid and user.pw_shell in ("/usr/sbin/nologin","/sbin/nologin","/bin/nologin","/usr/bin/nologin"),
            tr(
                "{} 主组不匹配或登录 shell 不是 nologin，不能复用",
                "Cannot reuse {} because the primary group differs or the login shell is not nologin", name))
    allowed={gid}
    if part=="agent":
        xray=lookup(grp.getgrnam,"mui-xray")
        if xray:
            allowed.add(xray.gr_gid)
    require(set(os.getgrouplist(name,gid))<=allowed,tr("{} 有额外组权限，不能复用", "Cannot reuse {} because it has extra group privileges", name))
    return [uid,gid]


def preflight_new(state, role):
    require(role not in state["roles"],DUPLICATE if role=="agent" else tr("Admin 已安装", "Admin is already installed"))
    for path in owned_dirs(role):
        require(not exists(path),tr("已有安装或非托管路径: {}", "Found an existing installation or unmanaged path at {}", path))
    for part in accounts(role)+([] if state["roles"] else ["helper"]):
        require(not exists(unitfile(part)) and output("systemctl","show",unit(part),"-p","LoadState","--value")=="not-found",
                tr("已有同名服务: {}", "A service named {} already exists", unit(part)))
    if not state["roles"]:
        require(not exists(HELPER),tr("助手归属不明", "Cannot verify ownership of the helper"))
        if exists(MANAGER):
            verify_manager(state)
        if exists(HELPER.parent):
            owned(HELPER.parent,True)
    else:
        verify_shared(state)
        check_unit("helper",state)
    return {part:existing_account(part) for part in accounts(role)}


def project_dirs():
    return [root/("mui-"+part) for root in (ROOT,LEGACY_ROOT)
            for part in ("admin","caddy","agent","xray")]+[root/"acme" for root in (ROOT,LEGACY_ROOT)]


def project_helpers():
    return [root/"bin/m-ui-privileged" for root in (ROOT,LEGACY_ROOT)]


def project_managers():
    return [MANAGER,LEGACY_ROOT/"install.sh"]


def project_unit_files(full=False):
    # Match the service's own executable or configuration, never a partial
    # directory name, a description, or an argument to a backup command.
    markers=[str(LEGACY_ROOT)]+([str(ROOT)] if full else [str(path) for path in project_dirs()+project_helpers()])
    project_path=re.compile(r"""^\s*(?:ExecStart|WorkingDirectory|EnvironmentFile)\s*=\s*[-+!:@|]*["']?(?:"""
                            +"|".join(re.escape(path) for path in markers)+r""")(?=/|\s|["']|$)""")
    matches=[]
    dirs=[SYSTEM,Path("/run/systemd/system"),Path("/usr/local/lib/systemd/system"),
          Path("/usr/lib/systemd/system"),Path("/lib/systemd/system")]
    seen=set()
    for directory_path in dirs:
        if not directory_path.is_dir():
            continue
        for file in sorted(directory_path.glob("*.service")):
            if file.name.startswith("-") or file.is_symlink() or not file.is_file():
                continue
            resolved=file.resolve()
            if resolved in seen:
                continue
            seen.add(resolved)
            try:
                text=file.read_text()
            except (OSError,UnicodeError):
                continue
            if any(project_path.match(line) for line in text.splitlines()):
                matches.append(file)
    return matches


def legacy_project_residue(state):
    if state["roles"]:
        return False
    return bool(project_unit_files() or any(exists(path) for path in project_dirs()+project_helpers())
                or exists(LEGACY_ROOT))


def halt_unit_files(files):
    for file in files:
        name=file.name
        if not exists(file):
            state=run("systemctl","show",name,"-p","ActiveState","--value",check=False)
            if state.stdout.strip() in (b"inactive",b"failed"):
                continue
        run("systemctl","stop",name)
        result=run("systemctl","show",name,"-p","ActiveState","--value",check=False)
        require(result.stdout.strip() in (b"inactive",b"failed"),
                tr("服务未能停止，取消清理: {}", "Cleanup canceled because the service {} did not stop", name))
    for file in files:
        if exists(file):
            run("systemctl","disable",file.name)


def clean_legacy_project(state,confirmed_units):
    with exclusive(state):
        require(not load()["roles"],tr(
            "已检测到安装记录，请返回主菜单使用卸载功能",
            "An installation record exists. Choose Uninstall from the main menu."))
        units=project_unit_files()
        require(units==confirmed_units,tr("待清理服务已变化，请重新确认", "The services selected for cleanup have changed. Confirm them again."))
        dirs=[path for path in project_dirs() if path.is_relative_to(ROOT) and exists(path)]
        helpers=[path for path in project_helpers() if path.is_relative_to(ROOT) and exists(path)]
        managers=[path for path in project_managers() if path.is_relative_to(ROOT) and exists(path)]
        roots=[path for path in (ROOT,LEGACY_ROOT) if exists(path)]
        for path in roots:
            owned(path,True)
        if exists(LEGACY_ROOT):
            require(not os.path.ismount(LEGACY_ROOT),tr("拒绝删除挂载点: {}", "Refusing to remove the mount point {}", LEGACY_ROOT))
        if helpers:
            owned(HELPER.parent,True)
        for file in units+helpers+managers:
            owned(file)
        for path in dirs:
            owned(path,True)
            require(not os.path.ismount(path),tr("拒绝删除挂载点: {}", "Refusing to remove the mount point {}", path))
        link=LINK.is_symlink() and LINK.readlink() in (MANAGER,LEGACY_ROOT/"install.sh")
        halt_unit_files(units)
        for file in units:
            file.unlink(missing_ok=True)
        for path in dirs:
            clear_tree(path)
        for file in helpers+managers:
            file.unlink(missing_ok=True)
        if exists(LEGACY_ROOT):
            clear_tree(LEGACY_ROOT)
        if link:
            LINK.unlink()
        for root in (LEGACY_ROOT,ROOT):
            try:
                root.rmdir()
            except OSError:
                pass
        run("systemctl","daemon-reload")
        finish(state)
    field(tr("清理结果", "Cleanup result"),tr(
        "无安装记录的项目遗留已按卸载流程清理",
        "Removed files and services left behind by an unrecorded installation."))


def handle_legacy_project_residue(state):
    if not legacy_project_residue(state):
        return False
    units=project_unit_files()
    dirs=[path for path in project_dirs() if exists(path)]
    heading(tr("历史安装遗留", "Previous installation detected"))
    paths=dirs+[LEGACY_ROOT] if exists(LEGACY_ROOT) else dirs
    paths.extend(path for path in project_helpers() if exists(path))
    field(tr("发现路径", "Paths found"),tr("、", ", ").join(str(path) for path in paths) or tr("无", "None"))
    field(tr("发现服务", "Services found"),tr("、", ", ").join(file.name for file in units) or tr("无", "None"))
    field(tr("清理范围", "Cleanup scope"),tr(
        "按卸载流程停止并移除匹配服务，删除 /etc/m-ui 的项目目录和整个旧版 /etc/mui 目录",
        "Stop and remove matching services, delete project directories under /etc/m-ui and remove the entire legacy /etc/mui directory."))
    field(tr("影响", "Impact"),tr(
        "对应数据库、密钥、配置、证书和身份数据可能一并删除",
        "This may also delete databases, keys, configuration, certificates and identity data."))
    field(tr("保留项", "Kept"),tr(
        "无安装记录时无法确认 mui-* 账号与防火墙规则归属，因此保留",
        "Without an installation record, ownership of mui-* accounts and firewall rules is unclear. They will be kept."))
    if yes(tr("确认清理这些遗留项？", "Remove these files and services?")):
        clean_legacy_project(state,units)
        return False
    else:
        field(tr("清理结果", "Cleanup result"),tr("已保留遗留项，返回主菜单", "Kept the existing files and services. Returning to the main menu."))
        return True


def verify_manager(state):
    owned(MANAGER)
    require(sha(MANAGER.read_bytes())==state["shared"].get(MANAGER.name),tr(
        "管理脚本归属不明或已更改: {}",
        "The management script has changed or its ownership is unknown at {}", MANAGER))


def verify_shared(state,missing_ok=False):
    if not missing_ok or exists(MANAGER):
        verify_manager(state)
    if not missing_ok or exists(HELPER):
        owned(HELPER)
        require(sha(HELPER.read_bytes())==state["shared"][HELPER.name],tr("共享程序已更改: {}", "Shared binary has changed at {}", HELPER))


def account(state, part, job):
    name="mui-"+part
    if part in state.get("reused",{}):
        require(existing_account(part)==state["users"][part],tr("{} 复用身份已变化", "The reused identity for {} has changed", name))
    if part not in state["users"]:
        uid,gid=job.get("accounts",{}).get(part,[None,None])
        created=job.get("createdGroups",{}).get(part)
        require(existing_account(part)==[uid,created or gid],tr("{} 用户或组已变化，停止安装", "Installation stopped because the user or group {} changed", name))
        if gid is None and created is None:
            run("groupadd","--system",name)
            created=grp.getgrnam(name).gr_gid
            job.setdefault("createdGroups",{})[part]=created
            save(PENDING,job)
        if uid is None:
            run("useradd","--system","--no-create-home","--gid",name,"--home-dir",SIDE[part],
                "--shell","/usr/sbin/nologin",*(["--groups","mui-xray"] if part=="agent" else []),name)
        user=pwd.getpwnam(name)
        require(user.pw_gid==(created or gid) and uid in (None,user.pw_uid),tr("{} 账户已变化", "Account {} has changed", name))
        if gid is not None:
            # Older managers must not treat a borrowed identity as their own.
            state["schema"]=2
            state.setdefault("reused",{})[part]="user" if uid is not None else "group"
        state["users"][part]=[user.pw_uid,user.pw_gid]
        save(STATE,state)
    verify_user(state,part)


def verify_user(state,part):
    u=pwd.getpwnam("mui-"+part)
    g=grp.getgrnam("mui-"+part)
    require([u.pw_uid,g.gr_gid]==state["users"][part] and u.pw_gid==g.gr_gid and
            u.pw_uid>0 and g.gr_gid>0 and u.pw_shell.endswith("/nologin"),
            tr("服务账户归属不明: mui-{}", "Cannot verify ownership of service account mui-{}", part))


def layout(role):
    if role=="admin":
        directory(ADMIN,0o750,0,"mui-admin")
        directory(ADMIN/"bin")
        for name in ("data","logs","backups","resources","core"):
            directory(ADMIN/name,0o700,"mui-admin","mui-admin")
        for name in ("config","secrets"):
            directory(ADMIN/name,0o750,0,"mui-admin")
        key=ADMIN/"secrets/subscription-keys.json"
        if not exists(key):
            require(not exists(ADMIN/"data/m-ui.db"),tr(
                "数据库存在，不能重新生成订阅密钥",
                "A database already exists. Cannot regenerate the subscription key."))
            value=base64.b64encode(secrets.token_bytes(32)).decode()
            write(key,json.dumps({"activeKeyId":"v1","keys":{"v1":value}}),0o640,0,"mui-admin")
    else:
        directory(AGENT,0o710,0,"mui-xray")
        directory(AGENT/"bin")
        for name in ("config","data","logs","realm"):
            directory(AGENT/name,0o700,"mui-agent","mui-agent")
        directory(AGENT/"certificates",0o750,"mui-agent","mui-xray")
        directory(XRAY)
        directory(XRAY/"bin")
        for path in (XRAY/"config",XRAY/"config/conf.d"):
            if not exists(path):
                directory(path,0o750,"mui-agent","mui-xray")
        directory(XRAY/"logs",0o2770,"mui-xray","mui-xray")
        directory(XRAY/"data",0o700,"mui-xray","mui-xray")
        directory(ROOT/"acme",0o750,0,"mui-agent")


def service(state,part):
    name="mui-"+part
    user=group=name
    wants="network-online.target"
    extra=""
    if part=="helper":
        user=group="root"
        cmd=HELPER
        roles=",".join(k for k in ("admin","agent") if k in state["roles"])
        writable=[RUN]+[SIDE[k]/"bin" for k in state["roles"]]
        extra=f"Type=notify\nNotifyAccess=main\nEnvironment=M_UI_HELPER_ROLES={roles}\nCapabilityBoundingSet=CAP_CHOWN"
        if "agent" in state["roles"]:
            writable.append(XRAY/"bin")
            # Check the staged binary as mui-xray. The helper also needs
            # group read access to enumerate the 0750 config directory.
            extra+=" CAP_SETUID CAP_SETGID\nSupplementaryGroups=mui-xray"
    elif part=="caddy":
        cmd=f"{CBIN} run --config {CFILE} --adapter caddyfile"
        writable=[TLS_STATE]
        extra=(f"Environment=XDG_DATA_HOME={TLS_STATE}/data\n"
               f"Environment=XDG_CONFIG_HOME={TLS_STATE}/config")
        if state["site"]["challenge"]:
            extra+="\nAmbientCapabilities=CAP_NET_BIND_SERVICE\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE"
    elif part=="xray":
        cmd=f"{XRAY}/bin/xray run -confdir {XRAY}/config/conf.d"
        writable=[XRAY/"logs",XRAY/"data"]
        extra="AmbientCapabilities=CAP_NET_BIND_SERVICE\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE\nLimitNOFILE=1048576"
    else:
        wants+=" m-ui-privileged.service"
        root=SIDE[part]
        cmd=root/"bin"/UNITS[part]
        extra=f"EnvironmentFile={root}/{'m-ui' if part=='admin' else 'agent'}.env\nWorkingDirectory={root}"
        if part=="admin":
            writable=[root/d for d in ("data","logs","core","resources","backups")]
        else:
            extra+="\nRestartPreventExitStatus=78\nAmbientCapabilities=CAP_NET_BIND_SERVICE\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE"
            if state.get("reused",{}).get("agent")=="user":
                extra+="\nSupplementaryGroups=mui-xray"
            # The Agent creates .conf.d.stage-* and .conf.d.previous-* beside
            # conf.d. Keep conf.d itself off the mount list so it can be renamed.
            writable=[root/d for d in ("config","data","certificates","logs","realm")]+[XRAY/"config",XRAY/"logs"]
    return f"""[Unit]
Description=m-ui managed {part}
Wants={wants}
After={wants}

[Service]
User={user}
Group={group}
ExecStart={cmd}
{extra}
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict
ReadWritePaths={' '.join(str(p) for p in writable)}
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6

[Install]
WantedBy=multi-user.target
"""


def put_unit(state,part):
    body=service(state,part)
    write(unitfile(part),body,0o644)
    state["units"][part]=sha(body.encode())


def ensure_link(state):
    LINK.parent.mkdir(parents=True,exist_ok=True)
    owned(LINK.parent,True)
    if not exists(LINK):
        LINK.symlink_to(MANAGER)
    if LINK.is_symlink() and LINK.readlink()==MANAGER:
        state["shared"]["link"]=True
    else:
        state["shared"].pop("link",None)
        field(tr("提示", "Note"),tr("{} 已被占用，保留原文件。", "{} is already in use. Keeping the existing file.", LINK))
        field(tr("管理脚本", "Management script"),MANAGER)


def bootstrap_script(body):
    # Cache exactly the code we are running, even with bash <(curl ...).
    # Keep stdin available for the menu on subsequent invocations as well.
    return b"""#!/usr/bin/env bash
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077
exec python3 -I -c 'import os; manager_body=os.fdopen(3,"rb").read(); exec(compile(manager_body, "install.sh", "exec"))' "$@" 3<<'MUI_MANAGER'
""" + body + b"MUI_MANAGER\n"


def prepare_shortcut(state,body):
    # Once a role is installed, only set_shared may update the signed manager.
    pending=exists(PENDING)
    with exclusive(state,pending):
        shared=state["shared"]
        before=shared.copy()
        if not pending and not state["roles"]:
            if exists(MANAGER):
                verify_manager(state)
            data=bootstrap_script(body)
            digest=sha(data)
            if not exists(MANAGER) or digest!=shared[MANAGER.name]:
                write(MANAGER,data,0o755)
                shared[MANAGER.name]=digest
        elif pending:
            # A transaction may have replaced or removed the manager already.
            if not exists(MANAGER):
                return
            owned(MANAGER)
            if sha(MANAGER.read_bytes())!=shared.get(MANAGER.name):
                return
        elif not exists(MANAGER):
            # A standalone installer can still uninstall a damaged installation.
            return
        else:
            verify_manager(state)
        ensure_link(state)
        if before!=shared:
            save(STATE,state)
    if shared.get("link"):
        field(tr("快捷命令", "Shortcut"),tr("mui（随时运行，打开管理菜单）", "Run mui --lang en to reopen the menu at any time."))


def set_shared(state,tag,tmp):
    directory(HELPER.parent)
    current=state["shared"].get("version")
    if not current or version(current)<version(tag):
        for src,path in [(tmp/"m-ui-privileged",HELPER),(tmp/"install.sh",MANAGER)]:
            data=src.read_bytes()
            write(path,data,0o755)
            state["shared"][path.name]=sha(data)
        state["shared"]["version"]=tag
    elif version(tag)[0]!=version(current)[0]:
        raise RuntimeError(tr("共享助手主版本不兼容", "Incompatible major version of the shared helper"))
    ensure_link(state)
    put_unit(state,"helper")


def running_version(part,state):
    if part=="caddy":
        return state["site"]["version"]
    binary=SIDE[part]/"bin"/UNITS[part]
    if binary.is_file() and not binary.is_symlink():
        marker=re.search(rb"m-ui-build-version:(v[0-9]+\.[0-9]+\.[0-9]+);",binary.read_bytes())
        if marker:
            return marker[1].decode()
    return state["roles"].get(part,tr("未知", "Unknown"))


def installed(state):
    return [k for k in ("admin","caddy","agent") if ("admin" if k=="caddy" else k) in state["roles"]]


def init_socket(cmd):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(5)
        s.connect(str(ADMIN/"data/m-ui.db.init.sock"))
        s.sendall((cmd+"\n").encode())
        value=s.makefile("rb").readline(100).decode().strip()
    require(value in ("pending","completed") if cmd=="status" else re.fullmatch("[0-9a-f]{64}",value),
            tr("无法确认初始化状态", "Cannot determine setup status"))
    return value


def entry(state):
    if state["shared"].get("link") and LINK.is_symlink() and LINK.readlink()==MANAGER:
        return "mui"
    return str(MANAGER)


def show_init(state):
    require(active("admin") and active("caddy"),tr("请先启动 Admin 和 Caddy", "Start Admin and Caddy first"))
    site=read_site(state)
    check_https(site)
    heading(tr("管理员初始化", "Administrator setup"))
    field(tr("初始化链接", "Setup link"),site["url"]+"/init#"+init_socket("issue"))
    field(tr("下一步", "Next step"),tr(
        "在浏览器中打开初始化链接，设置管理员账号。请勿转发此链接。",
        "Open the setup link in your browser and create an administrator account. Keep this link private."))


def yes(prompt):
    try:
        return ask(prompt.removesuffix("？")+" [y/N]") in ("y","Y")
    except EOFError:
        return False


def public_ip(value,version=4):
    try:
        ip=ipaddress.ip_address(value)
        return ip.version==version and ip.is_global and not ip.is_multicast and not ip.is_reserved
    except ValueError:
        return False


def probe_ip(version):
    for host in ("api.ipify.org" if version==4 else "api6.ipify.org","ifconfig.me/ip"):
        probe=run(*URL_FLAGS,f"-{version}","--noproxy","*","--max-time",6,"--max-filesize",128,"https://"+host,
                  check=False,stderr=subprocess.DEVNULL)
        value=probe.stdout.decode("ascii","replace").strip()
        if not probe.returncode and public_ip(value,version):
            return str(ipaddress.ip_address(value))


def interface_ips(version):
    if not shutil.which("ip"):
        return []
    result=run("ip",f"-{version}","-o","addr","show","scope","global",check=False,stderr=subprocess.DEVNULL)
    return [str(ipaddress.ip_address(ip)) for ip in re.findall(r"\binet6? ([0-9a-fA-F:.]+)/",result.stdout.decode(errors="replace"))
            if public_ip(ip,version)]


def detect_ip():
    ip=probe_ip(4) or next(iter(interface_ips(4)),None)
    require(ip,tr(
        "未探测到公网 IPv4，请检查网络后重试",
        "No public IPv4 address detected. Check your network and retry."))
    return ip


def check_domain_dns(host):
    try:
        records=socket.getaddrinfo(host,None,type=socket.SOCK_STREAM)
    except socket.gaierror as err:
        raise RuntimeError(tr(
            "{} DNS 解析失败，请检查 A 和 AAAA 记录：{}",
            "DNS lookup failed for {}. Check the A and AAAA records. Error: {}", host, err)) from err
    addresses={ipaddress.ip_address(record[4][0]) for record in records}
    require(addresses,tr("{} 没有可用的 A 或 AAAA 记录", "No usable A or AAAA records for {}", host))
    resolved=set(map(str,addresses))
    field(tr("DNS 解析结果", "DNS results"),tr("、", ", ").join(sorted(resolved)))
    local=set()
    for version in sorted({ip.version for ip in addresses}):
        # A NAT host may only have private addresses on its interfaces.
        ips=interface_ips(version)
        if ips:
            local.update(ips)
        else:
            ip=probe_ip(version)
            if ip:
                local.add(ip)
    field(tr("本机公网地址", "Public addresses on this host"),tr("、", ", ").join(sorted(local)) or tr("未探测到", "None detected"))
    require(local,tr(
        "无法确认本机公网地址，请检查网络后重试",
        "Cannot verify this host's public addresses. Check your network and retry."))
    mismatch=tr("、", ", ").join(sorted(resolved-local))
    require(not mismatch,tr(
        "{} 的 DNS 解析与本机公网地址不匹配（{}），请修正 A 或 AAAA 记录后重试",
        "DNS records for {} point to addresses that do not match this host ({}). Correct the A or AAAA records and retry.", host, mismatch))


def valid_host(host):
    if public_ip(host):
        return True
    return bool(len(host)<=253 and re.fullmatch(
        r"([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?",host))


def parse_origin(raw):
    u=urllib.parse.urlsplit(raw)
    require(u.scheme=="https" and u.port and valid_host(u.hostname or "") and
            raw==f"https://{u.hostname}:{u.port}",tr("请输入完整的 HTTPS 公网地址和端口", "Enter the full public HTTPS URL including the port"))
    return u.hostname,u.port


def free(port,loopback=False):
    addresses=((socket.AF_INET,"127.0.0.1"),) if loopback else ((socket.AF_INET,"0.0.0.0"),(socket.AF_INET6,"::"))
    for family,addr in addresses:
        if family==socket.AF_INET6 and not socket.has_ipv6:
            continue
        try:
            with socket.socket(family) as sock:
                # Match Go TCP listeners when recently closed connections are in TIME_WAIT.
                sock.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
                sock.bind((addr,port))
                sock.listen(1)
        except OSError as e:
            if e.errno==errno.EADDRINUSE:
                return False
            if family!=socket.AF_INET6 or e.errno not in (errno.EAFNOSUPPORT,errno.EADDRNOTAVAIL):
                raise RuntimeError(tr("无法检查 TCP 端口 {}:{}: {}", "Cannot check TCP port {}:{} ({})", addr, port, e)) from e
    return True


def cloud(port,challenge):
    heading(tr("云安全组", "Cloud security group"))
    print(tr("请放行以下 TCP 端口:", "Allow inbound traffic on the following TCP ports."))
    field(tr("面板端口", "Panel port"),port)
    if challenge:
        field(tr("证书验证端口", "Certificate validation port"),tr("{}（自动续期需要，请保持开放）", "{} (keep open for automatic renewal)", challenge))
    ask(tr("放行后按回车继续", "Press Enter after opening the ports"))


def confirm_443():
    question = tr("是否改用 TCP 443（TLS-ALPN-01）申请证书？",
                  "Switch to TCP 443 (TLS-ALPN-01) to request the certificate?")
    require(yes(question), tr("未切换到 TCP 443，请检查 TCP 80 后重试",
                              "TCP 443 was not selected. Check TCP 80 and retry."))


def choose_site():
    heading(tr("HTTPS 模式", "HTTPS mode"))
    print(tr(
        "1. 域名\n2. 公网 IPv4\n3. 十年自签 IP",
        "1. Domain name\n2. Public IPv4\n3. 10-year self-signed IP certificate"))
    mode={"1":"domain","2":"ip","3":"self"}.get(ask(tr("请选择", "Choose an option")))
    require(mode,tr("未选择证书模式", "No certificate mode selected"))
    if mode=="domain":
        host=ask(tr("面板域名", "Panel domain name")).strip().lower()
        require(valid_host(host) and not public_ip(host),tr("域名格式无效", "Invalid domain name"))
        check_domain_dns(host)
        require(yes(tr(
            "确认以上地址均能接收公网验证请求？",
            "Can all the addresses above receive validation requests from the internet?")),tr("请检查公网访问条件", "Check public access to the server"))
    else:
        host=detect_ip()
        field(tr("探测到的公网 IPv4", "Detected public IPv4"),host)
    port=next((n for n in (20000+secrets.randbelow(40001) for _ in range(256)) if n!=20998 and free(n)),None)
    require(port,tr("找不到可用的业务端口", "No available panel port found"))
    challenge=0
    if mode!="self":
        challenge=next((n for n in (80,443) if free(n)),0)
        if challenge==443:
            field(tr("验证端口", "Validation port"),tr(
                "本机 TCP 80 已被占用，无法使用 HTTP-01",
                "Another process is using TCP 80. HTTP-01 is unavailable."))
            confirm_443()
        elif not challenge:
            require(mode=="ip" and yes(tr(
                "80 和 443 均被占用，是否使用 10 年自签 IP 证书继续安装？",
                "TCP 80 and 443 are both in use. Continue with a 10-year self-signed IP certificate?")),tr(
                "TCP 80 和 443 均被占用，请先处理验证端口",
                "TCP 80 and 443 are both in use. Free a validation port first."))
            mode="self"
    cloud(port,challenge)
    return {"url":f"https://{host}:{port}", "mode":mode, "challenge":challenge}


def render(site):
    host,_=parse_origin(site["url"])
    challenge=site["challenge"]
    ip=public_ip(host)
    require((ip and site["mode"] in ("ip","self")) or (not ip and site["mode"]=="domain"),tr("站点证书模式异常", "Invalid certificate mode for this site"))
    if site["mode"]=="self":
        require(challenge==0,tr("自签名模式不需要验证端口", "Self-signed certificates do not need a validation port"))
        tls=f'tls "{CERT}" "{KEY}"'
    else:
        require(challenge in (80,443),tr("不支持的证书验证方式", "Unsupported certificate validation method"))
        disabled="disable_tlsalpn_challenge" if challenge==80 else "disable_http_challenge"
        profile="profile shortlived" if ip else ""
        tls="""tls {
        issuer acme {
            dir https://acme-v02.api.letsencrypt.org/directory
            %s
            %s
        }
    }"""%(profile,disabled)
    sni="default_sni "+host if ip else ""
    return """{
    admin off
    auto_https disable_redirects
    %s
    servers {
        protocols h1 h2
    }
}
%s {
    %s
    @agent protocol grpc
    handle /healthz* {
        respond 404
    }
    handle @agent {
        reverse_proxy h2c://127.0.0.1:20998
    }
    handle {
        reverse_proxy 127.0.0.1:18184
    }
}
"""%(sni,site["url"],tls)


def fingerprint():
    owned(CERT)
    return sha(run("openssl","x509","-in",CERT,"-outform","DER").stdout)


def validate_caddy(binary=CBIN):
    run("runuser","-u","mui-caddy","--","env","XDG_DATA_HOME="+str(TLS_STATE/"data"),
        "XDG_CONFIG_HOME="+str(TLS_STATE/"config"),binary,"validate","--config",CFILE,"--adapter","caddyfile")


def record_site(state):
    site=state["site"]
    site["configSHA256"]=sha(CFILE.read_bytes())
    site["binarySHA256"]=sha(CBIN.read_bytes())
    save(CADDY/"install.json",{"site":site,"ports":state["ports"],"unit":str(unitfile("caddy"))})
    save(STATE,state)


def read_site(state):
    check_unit("caddy",state)
    owned(CADDY,True)
    owned(CFILE)
    owned(CBIN)
    metadata=read_json(CADDY/"install.json")
    site=state["site"].copy()
    require(metadata["site"]==site and metadata["ports"]==state["ports"] and
            sha(CBIN.read_bytes())==site["binarySHA256"],tr("Caddy 归属或版本不匹配", "Caddy ownership or version mismatch"))
    body=CFILE.read_text()
    origins=re.findall(r"^(https://[^\s]+) \{$",body,re.M)
    require(origins==[site["url"]],tr("Caddy 站点不唯一或公网地址已改变", "Found multiple Caddy sites or a changed public URL"))
    site["url"]=origins[0]
    site["mode"]="self" if 'tls "' in body else ("ip" if "profile shortlived" in body else "domain")
    site["challenge"]=80 if "disable_tlsalpn_challenge" in body else (443 if "disable_http_challenge" in body else 0)
    require(site==metadata["site"] and body==render(site) and sha(body.encode())==site["configSHA256"],
            tr("Caddy 配置或转发规则已改变", "Caddy configuration or forwarding rules have changed"))
    if site["mode"]=="self":
        owned(KEY)
        require(site["pin"]==fingerprint(),tr("自签名指纹已改变", "Self-signed certificate fingerprint has changed"))
    validate_caddy()
    return site


def firewall(state,port,remove=False):
    key=str(port)
    ports=state["ports"]
    token=key+"/tcp"
    if remove:
        kind=ports.get(key)
        if not kind:
            return
    else:
        if key in ports:
            return
        kind=None
        if shutil.which("firewall-cmd") and run("firewall-cmd","--state",check=False).returncode==0:
            check="--query-port="+token
            if any(run("firewall-cmd",*opts,check,check=False).returncode==0 for opts in ([],["--permanent"])):
                return
            kind="firewalld"
        elif shutil.which("ufw"):
            rules=output("ufw","status")
            if "Status: active" not in rules or re.search(r"^"+str(port)+r"(?:/tcp)?\s",rules,re.M):
                return
            kind="ufw"
        else:
            return
    if kind=="firewalld":
        action=("--remove-port=" if remove else "--add-port=")+token
        run("firewall-cmd",action)
        try:
            run("firewall-cmd","--permanent",action)
        except subprocess.CalledProcessError:
            run("firewall-cmd",("--add-port=" if remove else "--remove-port=")+token,check=False)
            raise
    elif kind=="ufw":
        run("ufw",*(["--force","delete"] if remove else []),"allow",token,"comment","m-ui-caddy")
    if remove:
        ports.pop(key)
    else:
        ports[key]=kind
    save(STATE,state)


def check_https(site,backend=True):
    host,port=parse_origin(site["url"])
    flags=["curl","-qfsS","--max-time","5","--noproxy","*","--resolve",f"{host}:{port}:127.0.0.1"]
    if site["mode"]=="self":
        flags.extend(["--cacert",CERT])
    if not backend:
        flags.remove("-qfsS")
        flags.insert(1,"-qsS")
    run(*flags,site["url"]+"/", "-o","/dev/null",stderr=subprocess.PIPE)
    if backend:
        response=run(*flags,"--http2","-H","content-type: application/grpc","-H","te: trailers",
                     "--data-binary","@-","-D","-","-o","/dev/null",site["url"]+"/mui.DeployProbe/Check",
                     input=bytes(5),stderr=subprocess.PIPE)
        require(re.search(rb"grpc-status:\s*12\b",response.stdout,re.I),tr("gRPC 转发异常", "gRPC forwarding check failed"))


def check_started_caddy(site,backend):
    # A simple systemd unit can be active before Caddy binds the HTTPS port.
    deadline=time.monotonic()+15
    while True:
        try:
            check_https(site,backend)
            return
        except subprocess.CalledProcessError as err:
            if err.returncode!=7 or not active("caddy") or time.monotonic()>=deadline:
                raise
            time.sleep(0.25)


def certificate_error(logs,host,port):
    """Return the issuance error and whether it points to the challenge port."""
    method="http-01" if port==80 else "tls-alpn-01"
    for line in logs.splitlines():
        try:
            event=json.loads(line)
        except ValueError:
            event={}
        if not isinstance(event,dict) or event.get("identifier",host)!=host or event.get("challenge_type",method)!=method:
            continue
        problem=event.get("problem") or {}
        if isinstance(problem,dict):
            problem=" ".join(str(problem.get(k) or "") for k in ("type","detail")).strip()
        detail=" ".join(str(v) for v in (event.get("msg"),problem,event.get("error")) if v) or line
        if re.search(r"acme:error:",detail,re.I):
            return detail,bool(re.search(r"acme:error:connection\b",detail,re.I))
        if re.search(rf":{port}:\s*bind: address already in use",detail,re.I):
            return detail,True
        if method in line.lower() and re.search(r"timeout during connect|connection refused",detail,re.I):
            return detail,True
        if (re.search(r"challenge failed|authorization failed|could not get certificate from issuer",detail,re.I)
                or (event.get("level")=="error" and event.get("logger") in ("tls.obtain","tls.issuance.acme"))):
            return detail,False
    return "",False


def caddy_log_hint():
    field(tr("查看更多日志", "View more logs"),f"journalctl -u {unit('caddy')} -n 80 --no-pager")


def wait_https(site):
    host,_=parse_origin(site["url"])
    port=site["challenge"]
    method={
        80: tr("TCP 80（HTTP-01）", "TCP 80 (HTTP-01)"),
        443: tr("TCP 443（TLS-ALPN-01）", "TCP 443 (TLS-ALPN-01)"),
        0: tr("自签名证书", "Self-signed certificate"),
    }[port]
    field(tr("正在检查", "Checking"),tr(
        "{} 的 HTTPS 证书，{}，最长等待 180 秒",
        "HTTPS certificate for {} using {} (up to 180 seconds)", host, method))
    start=time.monotonic()
    progress=15
    invocation=None
    while True:
        try:
            check_https(site,False)
            return True
        except subprocess.CalledProcessError as e:
            probe=(e.stderr or b"").decode(errors="replace").strip() or tr("curl 退出码 {}", "curl exit code {}", e.returncode)
            untrusted=e.returncode==60
        detail,unreachable="",False
        try:
            if port and invocation is None:
                # Never reuse a previous attempt's failure, even on a rapid restart.
                invocation=output("systemctl","show",unit("caddy"),"-p","InvocationID","--value")
                if not invocation:
                    field(tr("提示", "Note"),tr(
                        "无法定位本次 Caddy 日志，将继续检查 HTTPS",
                        "Could not locate the current Caddy logs. Continuing HTTPS checks."))
            if invocation:
                logs=output("journalctl","_SYSTEMD_INVOCATION_ID="+invocation,"--no-pager","-n","80","-o","cat")
                detail,unreachable=certificate_error(logs,host,port)
        except (OSError,subprocess.CalledProcessError) as err:
            field(tr("提示", "Note"),tr(
                "无法读取本次 Caddy 日志，将继续检查 HTTPS（{}）",
                "Could not read the current Caddy logs. Continuing HTTPS checks ({})", err))
            invocation=""
        elapsed=int(time.monotonic()-start)
        if untrusted or not active("caddy"):
            reason=tr("HTTPS 证书不受信任", "Untrusted HTTPS certificate") if untrusted else tr("Caddy 启动失败", "Caddy failed to start")
            unreachable=False
        elif detail:
            reason=tr("验证端口无法绑定或从公网访问", "Cannot bind the validation port or reach it from the internet") if unreachable else tr("证书申请失败", "Certificate request failed")
        elif elapsed>=180:
            reason=tr(
                "HTTPS 验证超时，请检查云安全组和专用 Caddy 日志",
                "HTTPS validation timed out. Check the cloud security group and the dedicated Caddy logs.")
        else:
            if elapsed>=progress:
                field(tr("等待证书", "Waiting for certificate"),tr("{}，已等待 {} 秒", "{} ({} seconds elapsed)", method, elapsed))
                progress=elapsed+15
            time.sleep(2)
            continue
        field(tr("证书验证失败", "Certificate validation failed"),tr("{}，{}，{}", "{} via {} ({})", host, method, reason))
        # CA error details may include text supplied by a remote HTTP server.
        message="".join(c if c.isprintable() else " " for c in (detail or probe)[:600])
        field(tr("Caddy 日志", "Caddy logs") if detail else tr("HTTPS 探测", "HTTPS probe"),message)
        caddy_log_hint()
        if unreachable:
            field(tr("请检查", "Check"),tr(
                "云安全组、防火墙和端口转发是否允许公网访问 TCP {}",
                "Allow public access to TCP {} in your cloud security group, firewall and port forwarding rules.", port))
            return False
        raise RuntimeError(reason)


def start_site(state,job):
    site=state["site"]
    host,port=parse_origin(site["url"])
    firewall(state,port)
    while True:
        challenge=site["challenge"]
        if challenge:
            firewall(state,challenge)
        else:
            directory(CERT.parent,0o750,0,"mui-caddy")
            require(exists(CERT)==exists(KEY),tr("自签名证书文件不完整", "Missing self-signed certificate or private key"))
            if not exists(CERT):
                run("openssl","req","-x509","-newkey","ec","-pkeyopt","ec_paramgen_curve:prime256v1",
                    "-nodes","-sha256","-days","3650","-subj","/CN="+host,"-addext","subjectAltName=IP:"+host,
                    "-addext","basicConstraints=critical,CA:FALSE","-addext","extendedKeyUsage=serverAuth",
                    "-keyout",KEY,"-out",CERT)
                for path in (KEY,CERT):
                    os.chown(path,0,grp.getgrnam("mui-caddy").gr_gid)
                    path.chmod(0o640)
            site["pin"]=fingerprint()
        write(CFILE,render(site),0o640,0,"mui-caddy")
        put_unit(state,"caddy")
        validate_caddy()
        record_site(state)
        job["phase"]="certificate"
        save(PENDING,job)
        run("systemctl","daemon-reload")
        ready=False
        try:
            system("restart","caddy")
            ready=wait_https(site)
        except subprocess.CalledProcessError:
            caddy_log_hint()
            raise
        finally:
            if not ready:
                system("stop","caddy")
                if challenge:
                    firewall(state,challenge,True)
        if ready:
            system("enable","caddy")
            break
        if challenge==80 and free(443):
            confirm_443()
            if site["mode"]=="domain":
                check_domain_dns(host)
            cloud(port,443)
            site["challenge"]=443
        elif site["mode"]=="ip" and yes(tr(
            "公网 IP 证书验证端口不可用，是否改用 10 年自签 IP 证书？",
            "The public IP validation port is unavailable. Switch to a 10-year self-signed IP certificate?")):
            site.update(challenge=0,mode="self")
        elif challenge==80:
            raise RuntimeError(tr(
                "TCP 443 已被占用，请修复 TCP 80 的公网访问后继续安装",
                "TCP 443 is in use. Restore public access to TCP 80 before resuming installation."))
        else:
            raise RuntimeError(tr(
                "证书验证失败，请修复网络或 DNS 后继续安装",
                "Certificate validation failed. Fix your network or DNS before resuming installation."))


def admin_environment(site):
    host,_=parse_origin(site["url"])
    lines=["M_UI_MANAGED=1",f"M_UI_ROOT={ADMIN}","M_UI_ADDR=127.0.0.1:18184",
           "M_UI_AGENT_GRPC_ADDR=127.0.0.1:20998","M_UI_AGENT_SERVER_URL="+site["url"],
           f"M_UI_SUBSCRIPTION_KEY_FILE={ADMIN}/secrets/subscription-keys.json"]
    if public_ip(host):
        lines.append("M_UI_PUBLIC_IP="+host)
    if site["mode"]=="self":
        lines.extend(["M_UI_AGENT_CA_MODE=fingerprint","M_UI_AGENT_TLS_FINGERPRINT="+site["pin"]])
    return "\n".join(lines)+"\n"


def agent_input(args):
    parser=argparse.ArgumentParser(allow_abbrev=False)
    for arg in ("server","agent-version","enrollment-token"):
        parser.add_argument("--"+arg,required=True)
    parser.add_argument("--tls-fingerprint",default="")
    opt=parser.parse_args(args)
    host,_=parse_origin(opt.server)
    version(opt.agent_version)
    require(opt.agent_version==TAG,tr("安装脚本和 Agent 版本不一致", "Installer and Agent versions differ"))
    require(re.fullmatch(r"[A-Za-z0-9._~-]{1,1024}",opt.enrollment_token),tr("授权令牌格式错误", "Invalid enrollment token format"))
    lines=["M_UI_MANAGED=1","M_UI_AGENT_SERVER="+opt.server,"M_UI_AGENT_PROTOCOL=3","M_UI_AGENT_TLS=true",
           f"M_UI_AGENT_ROOT={AGENT}"]
    if opt.tls_fingerprint:
        pin=opt.tls_fingerprint.lower()
        require(public_ip(host) and re.fullmatch("[0-9a-f]{64}",pin) and pin!="0"*64,tr("自签名 IPv4 指纹无效", "Invalid self-signed IPv4 certificate fingerprint"))
        lines.extend(["M_UI_AGENT_CA_MODE=fingerprint","M_UI_AGENT_TLS_FINGERPRINT="+pin])
    field(tr("Admin 地址", "Admin URL"),opt.server)
    verification = (tr("自签证书指纹", "Self-signed certificate fingerprint") if opt.tls_fingerprint
                    else tr("系统信任的证书", "System-trusted certificate"))
    field(tr("TLS 验证", "TLS verification"),verification)
    field(tr("授权参数", "Enrollment parameters"),tr("格式检查通过", "Format check passed"))
    return "\n".join(lines)+"\n",opt.enrollment_token


def check_admin():
    for _ in range(30):
        try:
            if init_socket("status") in ("pending","completed"):
                if run("curl","-qfsS","--noproxy","*","--max-time",2,"http://127.0.0.1:18184/healthz",
                       check=False,stderr=subprocess.DEVNULL).returncode==0:
                    return
        except (OSError,RuntimeError):
            pass
        time.sleep(1)
    raise RuntimeError(tr("Admin 未就绪，请检查 m-ui.service 日志", "Admin is not ready. Check the m-ui.service logs."))


def agent_error(since):
    # A restart after a lost reply only reports the no-replay guard. Look
    # through this attempt's earlier exits, never print arbitrary journal text.
    try:
        logs=run("journalctl","-u",unit("agent"),"--since",f"@{since:.6f}",
                 "-n","80","--no-pager","-o","cat",stderr=subprocess.DEVNULL,timeout=3).stdout
    except (OSError,subprocess.SubprocessError):
        return "",""
    reasons={
        "agent_enrollment_invalid_request":tr("注册请求缺少令牌或安装 UUID", "Missing enrollment token or installation UUID"),
        "agent_enrollment_token_invalid":tr("接入令牌无效或已归档", "Invalid or archived enrollment token"),
        "agent_enrollment_token_expired":tr("接入令牌已过期", "Enrollment token expired"),
        "agent_enrollment_token_revoked":tr("接入令牌已撤销", "Enrollment token revoked"),
        "agent_enrollment_token_used":tr("接入令牌使用次数已用尽", "Enrollment token usage limit reached"),
        "agent_node_reenrollment_requires_disable":tr("相同安装 UUID 已关联未停用的节点", "Another enabled node has the same installation UUID"),
        "agent_enrollment_unavailable":tr("Admin 注册服务内部错误", "Internal Admin enrollment error"),
        "agent_node_disabled":tr("面板已停用此节点", "Node disabled in the panel"),
        "agent_node_deleted":tr("面板已删除此节点", "Node deleted in the panel"),
        "agent_node_authentication_failed":tr("节点身份验证失败", "Node authentication failed"),
        "agent_node_connection_not_allowed":tr("Admin 拒绝节点连接", "Admin denied the node connection"),
    }
    for line in reversed(logs.decode(errors="replace").splitlines()):
        _,marker,detail=line.partition("m-ui-agent stopped: ")
        if not marker or "registration outcome unknown" in detail or "registration already attempted" in detail:
            continue
        rpc=re.fullmatch(r"rpc error: code = (\w+) desc = (.*)",detail)
        if rpc and rpc[2] in reasons:
            return rpc[2],reasons[rpc[2]]
        for pattern,reason in (
            ("invalid Agent installation UUID",tr("Agent 安装 UUID 缺失或无效", "Missing or invalid Agent installation UUID")),
            ("missing registration token or local identity",tr("本机缺少接入令牌或节点身份", "Missing local enrollment token or node identity")),
            ("cannot start another enrollment",tr("无法标记本次注册请求，已阻止重复注册", "Cannot mark this enrollment attempt. Duplicate enrollment blocked.")),
            ("fingerprint mismatch",tr("Admin 证书指纹不匹配", "Admin certificate fingerprint mismatch")),
            ("certificate signed by unknown authority",tr("系统不信任 Admin 证书的签发机构", "The system does not trust the Admin certificate issuer")),
            ("certificate has expired or is not yet valid",tr("Admin 证书已过期或尚未生效，请核对系统时间", "Admin certificate expired or not yet valid. Check the system clock.")),
            ("x509:|tls:|authentication handshake failed",tr("TLS 握手或证书验证失败", "TLS handshake or certificate verification failed")),
            ("no such host|dns resolver|name resolution",tr("Admin 域名解析失败", "Admin DNS lookup failed")),
            ("connection refused",tr("Admin 端口拒绝连接", "Connection to the Admin port refused")),
            ("no route to host|network is unreachable",tr("无法访问 Admin 所在网络", "Admin network unreachable")),
            ("timeout|deadline exceeded",tr("连接 Admin 或等待响应超时", "Timed out connecting to Admin or waiting for a reply")),
            ("connection reset|unexpected EOF|transport is closing",tr("与 Admin 的连接中断", "Connection to Admin interrupted")),
            ("unsupported protocol",tr("Agent 和 Admin 协议版本不兼容", "Agent and Admin protocol versions differ")),
            ("save enrolled agent identity",tr("已收到注册响应，但本机保存节点身份失败", "Received enrollment reply but failed to save the node identity")),
            ("agent data_locked",tr("无法解锁本机 Agent 数据库", "Cannot unlock the local Agent database")),
            ("agent data_migration_failed",tr("本机 Agent 数据库迁移失败", "Local Agent database migration failed")),
            ("permission denied",tr("Agent 访问本机文件时权限不足", "Agent cannot access a local file")),
            ("no space left on device",tr("本机磁盘空间不足", "Local disk is full")),
        ):
            if re.search(pattern,detail,re.I):
                return "",reason
        http=re.search(r"unexpected HTTP status code received from server: ([1-5]\d\d)\b",detail)
        if http:
            return "",tr("gRPC 请求收到 HTTP {}，请检查反向代理", "gRPC received HTTP {}. Check the reverse proxy.",http[1])
        if rpc and rpc[1] in ("Unavailable","DeadlineExceeded","Canceled","Internal","Unauthenticated",
                             "PermissionDenied","FailedPrecondition","InvalidArgument","Unimplemented","ResourceExhausted"):
            return "",tr("Admin gRPC 请求失败（{}）", "Admin gRPC request failed ({})",rpc[1])
        break
    return "",""


def check_agent(started=None):
    data=AGENT/"data"
    if started is None:
        started=time.time()
    for second in range(21):
        if (data/"heartbeat").is_file() and active("agent"):
            field(tr("Agent 状态", "Agent status"),tr("在线", "Online"))
            return
        failed=stopped("agent")
        if failed or second==20:
            break
        time.sleep(1)
    sent=exists(data/"enrollment.token.sent")
    pending=exists(data/"enrollment.token")
    # agent.env is created for this installation before the first service start.
    # Include the original failure when manually restarting a blocked enrollment.
    if sent:
        with contextlib.suppress(FileNotFoundError):
            started=(AGENT/"agent.env").stat().st_mtime
    code,reason=agent_error(started)
    if code.startswith("agent_enrollment_") or code=="agent_node_reenrollment_requires_disable":
        state=tr("注册失败", "Enrollment failed")
        failed=True
    elif failed:
        state=tr("注册中断，服务已停止，未确认本机节点身份", "Service stopped before the local node identity was confirmed") if sent else tr(
            "服务已停止，未完成首次心跳", "Service stopped before the first heartbeat")
    elif sent:
        state=tr("等待注册完成超时（20 秒），尚未确认本机节点身份", "Enrollment timed out after 20 seconds. No local identity confirmed yet.")
    elif pending:
        state=tr("等待连接 Admin 超时（20 秒），尚未发送注册请求", "Timed out connecting to Admin after 20 seconds. Enrollment request not sent yet.")
    else:
        state=tr("等待首次心跳超时（20 秒），等待重连", "No heartbeat within 20 seconds. Waiting for reconnection.")
    field(tr("Agent 状态", "Agent status"),state)
    if reason:
        field(tr("错误原因", "Cause"),reason+(" ("+code+")" if code else ""))
    elif failed:
        result=run("systemctl","show",unit("agent"),"-p","ExecMainStatus","--value",check=False,stderr=subprocess.DEVNULL)
        if re.fullmatch(rb"[0-9]{1,3}",result.stdout.strip()):
            field(tr("服务退出状态", "Service exit status"),"ExecMainStatus="+result.stdout.strip().decode())
    if code.startswith("agent_enrollment_token_"):
        field(tr("下一步", "Next step"),tr(
            "通过 mui 卸载本机 Agent，再从面板生成新的安装命令。",
            "Uninstall the local Agent with mui --lang en, then generate a new install command in the panel."))
    elif code=="agent_node_reenrollment_requires_disable":
        field(tr("下一步", "Next step"),tr(
            "请先在面板核对已有节点。不要复制其他服务器的 Agent 目录。仅在替换旧节点时停用它。",
            "Check the existing node in the panel. Do not copy another server's Agent directory. Disable the old node only if you are replacing it."))
    elif code=="agent_enrollment_invalid_request":
        field(tr("下一步", "Next step"),tr(
            "请核对本机 Agent 安装记录和面板生成的完整安装命令。",
            "Check the local Agent installation and the full install command from the panel."))
    elif sent:
        field(tr("下一步", "Next step"),tr(
            "请先在面板核对节点，勿重复注册。若已创建且本机未保存身份，重装前先停用旧记录。",
            "Check the panel before retrying. If a node was created without a saved local identity, disable that record before reinstalling."))
    field(tr("查看更多日志", "View more logs"),f"journalctl -u {unit('agent')} -n 80 --no-pager")
    if failed:
        raise RuntimeError(tr("Agent 注册或启动失败", "Agent enrollment or startup failed"))


def finish(state):
    if state["roles"]:
        save(STATE,state)
    else:
        STATE.unlink(missing_ok=True)
    PENDING.unlink(missing_ok=True)
    sync_dir(RUN)


def clear_tree(path):
    if exists(path):
        owned(path,True)
        require(not os.path.ismount(path),tr("拒绝删除挂载点: {}", "Refusing to remove the mount point {}", path))
        shutil.rmtree(path)


def validate_removal(state,roles,reinstall=False):
    verify_shared(state,missing_ok=not reinstall)
    check_unit("helper",state,missing_ok=not reinstall)
    for role in roles:
        for part in accounts(role):
            verify_user(state,part)
            if reinstall and part in state.get("reused",{}):
                require(existing_account(part)==state["users"][part],tr("mui-{} 复用身份已变化", "The reused identity for mui-{} has changed", part))
            check_unit(part,state,missing_ok=not reinstall)
        for path in owned_dirs(role):
            if exists(path):
                if path==TLS_STATE:
                    require(not path.is_symlink() and path.is_dir() and path.stat().st_uid==pwd.getpwnam("mui-caddy").pw_uid,
                            tr("证书状态目录归属不明", "Cannot verify ownership of the certificate state directory"))
                else:
                    owned(path,True)
                require(not os.path.ismount(path),tr("拒绝删除挂载点: {}", "Refusing to remove the mount point {}", path))
    if "admin" in roles:
        if reinstall:
            require(active("caddy"),tr(
                "请先启动或修复专用 Caddy，原数据未改动",
                "Start or repair the dedicated Caddy service first. Existing data is unchanged."))
            site=read_site(state)
            check_https(site,active("admin"))
            require(not active("admin") or init_socket("status")=="completed",tr("未初始化，请选择继续初始化", "Setup is incomplete. Choose Continue setup."))
        elif exists(CFILE):
            require(not CFILE.is_symlink() and sha(CFILE.read_bytes())==state["site"]["configSHA256"],
                    tr("站点配置已修改，请确认归属", "The site configuration has changed. Verify its ownership."))


def halt(parts):
    halt_unit_files([unitfile(part) for part in parts if exists(unitfile(part))])


def remove_accounts(state,parts):
    for part in parts:
        if part not in state["users"]:
            continue
        name="mui-"+part
        uid,gid=state["users"].pop(part)
        reused=state.get("reused",{}).pop(part,None)
        if reused=="user":
            continue
        try:
            user=pwd.getpwnam(name)
        except KeyError:
            user=None
        if user:
            require(user.pw_uid==uid and user.pw_gid==gid, tr("账户已变化", "The account has changed"))
            run("userdel",name)
        if reused=="group":
            # Some userdel implementations remove the same-name group too.
            if not lookup(grp.getgrnam,name):
                run("groupadd","--gid",gid,name)
            require(grp.getgrnam(name).gr_gid==gid,tr("{} 原有组的 GID 已变化", "The original group ID for {} has changed", name))
            continue
        try:
            group=grp.getgrnam(name)
        except KeyError:
            continue
        if group.gr_gid==gid and not group.gr_mem and not any(u.pw_gid==gid for u in pwd.getpwall()):
            run("groupdel",name)


def check_uninstall_roots():
    for path in (ROOT,LEGACY_ROOT,RUN):
        if exists(path):
            owned(path,True)
            require(not os.path.ismount(path),tr("拒绝删除挂载点: {}", "Refusing to remove the mount point {}", path))
    # A recursive removal must not cross a nested mount, including a bind mount.
    if MOUNTINFO.exists():
        for line in MOUNTINFO.read_bytes().splitlines():
            mount=Path(os.fsdecode(line.split()[4]))
            require(not any(mount.is_relative_to(root) for root in (ROOT,LEGACY_ROOT)),
                    tr("拒绝删除挂载点: {}", "Refusing to remove the mount point {}", mount))


def uninstall_record(path):
    # Unknown or damaged records must never authorize removing host accounts or rules.
    if exists(path):
        try:
            record=load() if path==STATE else read_json(path)
            if isinstance(record,dict):
                return record
        except (OSError,ValueError,TypeError,KeyError,RuntimeError):
            pass
    return {}


def uninstall_links(units,state):
    links={}
    if LINK.is_symlink():
        target=LINK.readlink()
        if Path(os.path.abspath(LINK.parent/target)) in project_managers():
            links[LINK]=target
    # disable normally removes these. It cannot clean up a dangling enablement
    # link after the original service file has already been deleted.
    recorded=state.get("units",{})
    missing={unitfile(part) for part in UNITS if not exists(unitfile(part))
             and (part!="xray" or isinstance(recorded,dict) and part in recorded)}
    links.update(unit_links(units,missing))
    return links


def unit_links(units,missing):
    links={}
    for directory in (SYSTEM,Path("/run/systemd/system")):
        for group in [*directory.glob("*.wants"),*directory.glob("*.requires")]:
            if group.is_symlink() or not group.is_dir():
                continue
            for link in group.glob("*.service"):
                if link.is_symlink():
                    target=link.readlink()
                    file=Path(os.path.abspath(group/target))
                    if file in units or (file in missing and file.name==link.name):
                        owned(group,True)
                        links[link]=target
    return links


def remove_links(links):
    for link,target in links.items():
        if link.is_symlink() and link.readlink()==target:
            link.unlink(missing_ok=True)


def uninstall_plan():
    check_uninstall_roots()
    units={}
    for file in project_unit_files(full=True):
        owned(file)
        units[file]=sha(file.read_bytes())
    state=uninstall_record(STATE)
    # systemd can keep a managed service running after its file is deleted.
    recorded=state.get("units",{})
    if isinstance(recorded,dict):
        for part in UNITS:
            file=unitfile(part)
            if part in recorded and not exists(file) and not stopped(part):
                check_unit(part,state,missing_ok=True)
                units[file]=None
    return units,uninstall_links(units,state),state,uninstall_record(PENDING)


def uninstall_accounts(state,job):
    users=state.get("users",{})
    reused=state.get("reused",{})
    created=job.get("createdGroups",{})
    if not isinstance(created,dict) or job.get("action")!="install":
        created={}
    if not isinstance(users,dict) or not isinstance(reused,dict):
        return
    # Remove Agent first because it may also be a member of the Xray group.
    verified={}
    for part in ("agent","xray","admin","caddy"):
        if part in reused and reused[part]!="group":
            continue
        if part not in users and part not in created:
            continue
        try:
            uid,gid=existing_account(part)
        except RuntimeError:
            continue
        if gid is None:
            continue
        pair=users.get(part)
        if isinstance(pair,list) and len(pair)==2 and pair[1]==gid and (uid is None or pair[0]==uid):
            verified[part]=pair
        elif part not in users and uid is None and created.get(part)==gid:
            # Installation can fail after groupadd and before useradd.
            verified[part]=[None,gid]
    remove_accounts({"users":verified,"reused":reused.copy()},list(verified))


def uninstall_all():
    plan=uninstall_plan()
    units,links,state,job=plan
    heading(tr("彻底卸载 m-ui", "Uninstall all of m-ui"))
    if not units and not links and not exists(ROOT) and not exists(LEGACY_ROOT):
        field(tr("卸载结果", "Uninstall result"),tr("未发现本机 m-ui 服务或文件", "No local m-ui services or files found."))
        return True
    field(tr("停止并移除服务", "Stop and remove services"),
          tr("、", ", ").join(file.name for file in units) or tr("无", "None"))
    field(tr("将永久删除", "Permanently delete"),
          tr("、", ", ").join(str(p) for p in [ROOT,LEGACY_ROOT,*links]))
    field(tr("影响", "Impact"),tr(
        "本机 Admin、Agent、专用 Caddy、受管 Xray 和特权助手将停止。数据库、备份、密钥、证书和未完成的安装进度将全部删除。",
        "Stops the local Admin, Agent, dedicated Caddy, managed Xray and privileged helper. Deletes databases, backups, keys, certificates and pending installations."))
    field(tr("系统清理", "System cleanup"),tr(
        "仅删除可确认由安装脚本创建的服务账户、组和防火墙规则，保留复用的账户和组。",
        "Only verified installer-created service accounts, groups and firewall rules are removed. Reused accounts and groups are kept."))
    if not yes(tr("确认彻底卸载本机 m-ui 并清空全部数据？", "Uninstall all of m-ui and permanently delete its local data?")):
        field(tr("卸载结果", "Uninstall result"),tr("已取消", "Canceled"))
        return False
    # Hold the same lock as installation and upgrades. Stale progress files
    # are part of the removal, not transactions that should be resumed here.
    with operation_lock():
        require(uninstall_plan()==plan,tr("卸载范围已变化，请重新确认", "The uninstall scope has changed. Confirm it again."))
        for file in units:
            fragment=output("systemctl","show",file.name,"-p","FragmentPath","--value")
            require(not fragment or Path(fragment).resolve()==file.resolve(),tr(
                "同名服务使用了其他文件，取消卸载: {}", "Another file defines this service. Uninstall canceled for {}", file.name))
        halt_unit_files(units)
        ports=state.get("ports")
        if isinstance(ports,dict):
            for key,kind in list(ports.items()):
                if kind in ("ufw","firewalld") and re.fullmatch(r"[1-9][0-9]{0,4}",key) and int(key)<=65535:
                    firewall(state,int(key),True)
        uninstall_accounts(state,job)
        remove_links(links)
        for file,digest in units.items():
            if digest is not None:
                file.unlink(missing_ok=True)
        if units or any(link!=LINK for link in links):
            run("systemctl","daemon-reload")
        check_uninstall_roots()
        clear_tree(LEGACY_ROOT)
        clear_tree(ROOT)
    field(tr("卸载结果", "Uninstall result"),tr("本机 m-ui 已彻底卸载", "All local m-ui files and services removed."))
    return True


def uninstall(state,roles,resume=False):
    if not resume:
        validate_removal(state,roles)
    heading(tr("卸载确认", "Confirm uninstall"))
    scope = {
        "admin": tr("Admin + Caddy（管理库、账号、密钥、站点与证书）",
                    "Admin + Caddy (database, accounts, keys, site configuration and certificates)"),
        "agent": tr("Agent（节点身份、数据库、密钥、托管证书和受管 Xray）",
                    "Agent (node identity, database, keys, managed certificates and managed Xray)"),
    }
    field(tr("将永久清空", "Permanently delete"), tr("、", ", ").join(scope[r] for r in roles))
    field(tr("影响", "Impact"),tr(
        "相关面板、订阅或代理流量将中断，仅处理本机。",
        "This interrupts the affected panel, subscriptions or proxy connections on this host only."))
    if not yes(tr("确认卸载并清空数据？", "Uninstall and permanently delete this data?")):
        field(tr("卸载结果", "Uninstall result"),tr("已取消", "Canceled"))
        return
    with exclusive(state,resume):
        if not resume:
            validate_removal(state,roles)
            save(PENDING,{"action":"remove","roles":roles})
        else:
            require(read_json(PENDING)=={"action":"remove","roles":roles},tr("卸载任务已变化", "The uninstall task has changed"))
        parts=[p for r in roles for p in (["agent","xray"] if r=="agent" else ["admin","caddy"])]
        remaining=set(state["roles"])-set(roles)
        if not remaining:
            parts.append("helper")
        for part in parts:
            check_unit(part,state,missing_ok=True)
        files=[unitfile(part) for part in parts]
        halt_unit_files(files)
        missing={file for file in files if not exists(file)}
        if missing:
            remove_links(unit_links(set(),missing))
        for role in roles:
            if role=="admin":
                for port in list(state["ports"]):
                    firewall(state,int(port),True)
                if exists(TLS_STATE):
                    require(not TLS_STATE.is_symlink() and not os.path.ismount(TLS_STATE),tr("状态目录异常", "Invalid state directory"))
                    shutil.rmtree(TLS_STATE)
                state.pop("site",None)
            for path in owned_dirs(role):
                if path!=TLS_STATE:
                    clear_tree(path)
            for last in ("update-last.json",):
                (RUN/(role+"-"+last)).unlink(missing_ok=True)
            state["roles"].pop(role,None)
        for part in parts:
            unitfile(part).unlink(missing_ok=True)
            state["units"].pop(part,None)
        if remaining:
            restore_unit=not exists(unitfile("helper"))
            put_unit(state,"helper")
            run("systemctl","daemon-reload")
            if exists(HELPER):
                if restore_unit:
                    system("enable","helper")
                system("restart","helper")
                require(active("helper"),tr("共享助手未就绪", "The shared helper is not ready"))
            else:
                field(tr("提示", "Note"),tr(
                    "共享助手程序已缺失，保留的服务需要恢复该程序才能使用特权操作。",
                    "The shared helper binary is missing. Restore it to use privileged operations on the remaining service."))
        else:
            HELPER.unlink(missing_ok=True)
            if state["shared"].get("link") and LINK.is_symlink() and LINK.readlink()==MANAGER:
                LINK.unlink(missing_ok=True)
            MANAGER.unlink(missing_ok=True)
            for name in ("privileged.sock","admin-update.sock"):
                sock=RUN/name
                if sock.is_socket():
                    sock.unlink(missing_ok=True)
            run("systemctl","daemon-reload")
        remove_accounts(state,parts)
        finish(state)
        field(tr("卸载结果", "Uninstall result"),tr("已完成", "Completed"))


def reset_install_site(state,job):
    """Discard only the unfinished Admin site's configuration, keeping the staged install."""
    with exclusive(state,True):
        require(read_json(PENDING)==job,tr("安装进度已变化", "Installation progress has changed"))
        require(job["action"]=="install" and job["role"]=="admin" and job["phase"] in ("prepare","certificate")
                and not exists(unitfile("admin")) and not active("admin"),tr(
                    "仅可重置首次安装中未启用的面板站点",
                    "Only an inactive panel site from the first installation can be reset"))
        site=state.get("site") or job["site"]
        require(site["url"]==job["site"]["url"],tr("面板地址已变化，取消清理", "Cleanup canceled because the panel URL has changed"))
        _,port=parse_origin(site["url"])
        metadata=CADDY/"install.json"
        if exists(CADDY):
            owned(CADDY,True)
            require(not os.path.ismount(CADDY),tr("Caddy 目录是挂载点，取消清理", "Cleanup canceled because the Caddy directory is a mount point"))
        if exists(CFILE):
            owned(CFILE)
            expected=site.get("configSHA256") or sha(render(site).encode())
            require(sha(CFILE.read_bytes())==expected,tr("Caddy 配置已被修改，取消清理", "Cleanup canceled because the Caddy configuration has changed"))
        if exists(metadata):
            saved=read_json(metadata)
            require(saved["site"]==site and saved["unit"]==str(unitfile("caddy")),tr("Caddy 站点记录已变化，取消清理", "Cleanup canceled because the Caddy site record has changed"))
        autosave=TLS_STATE/"config/caddy/autosave.json"
        for path in (TLS_STATE,TLS_STATE/"config",autosave.parent):
            if exists(path):
                require(not path.is_symlink() and path.is_dir() and not os.path.ismount(path),
                        tr(
                            "Caddy 配置路径异常，取消清理: {}",
                            "Cleanup canceled due to an unexpected Caddy configuration path at {}", path))
        if exists(TLS_STATE):
            verify_user(state,"caddy")
        if exists(unitfile("caddy")):
            # An interrupted validation may leave the generated unit on disk
            # just before record_site persists its checksum.
            if "caddy" not in state["units"]:
                state["units"]["caddy"]=sha(service(state,"caddy").encode())
            check_unit("caddy",state)
            halt(["caddy"])
        else:
            require(not active("caddy"),tr(
                "无法确认正在运行的 Caddy 归属，取消清理",
                "Cleanup canceled because ownership of the running Caddy service could not be verified"))
        if exists(autosave):
            # The autosave directory is writable by Caddy. Clean it as that user.
            run("runuser","-u","mui-caddy","--","rm","-f","--",autosave)
        for key in list(state["ports"]):
            if int(key) in (port,80,443):
                firewall(state,int(key),True)
        for path in (CFILE,metadata,unitfile("caddy")):
            path.unlink(missing_ok=True)
        run("systemctl","daemon-reload")
        state["units"].pop("caddy",None)
        state["roles"].pop("admin",None)
        state.pop("site",None)
        # Keep the account creation ledger. A fresh preflight would reject these
        # directories or treat users created by this install as borrowed users.
        job.update(phase="choose_site",site=None)
        save(PENDING,job)
        save(STATE,state)
    field(tr("清理结果", "Cleanup result"),tr(
        "已清除本次安装的 Caddy 站点配置，选择「安装 Admin」可重新选择证书",
        "Removed this installation's Caddy site configuration. Choose Install Admin to select a certificate again."))


def check_admin_ports():
    for port in (18184,20998):
        require(free(port,loopback=True),tr(
            "本机 127.0.0.1:{} 端口已被占用，请用 ss -tanp 'sport = :{}' 检查",
            "Local port 127.0.0.1:{} is in use. Check it with ss -tanp 'sport = :{}'", port, port))


def schedule_install(state,role,arch,agent=None,resume=None):
    reinstall=role=="admin" and "admin" in state["roles"]
    choose_again=resume is not None and resume["phase"]=="choose_site"
    plan={}
    if resume:
        tag=resume["tag"]
        site=resume.get("site")
        reinstall=resume["action"]=="reinstall"
        if choose_again:
            require(role=="admin" and not reinstall and site is None,tr("站点安装记录异常", "Invalid site installation record"))
            check_admin_ports()
            site=choose_site()
    else:
        if reinstall:
            validate_removal(state,["admin"],True)
            site=state["site"]
        else:
            plan=preflight_new(state,role)
            if any(gid is not None for uid,gid in plan.values()):
                heading(tr("服务账户", "Service accounts"))
            for part,(uid,gid) in plan.items():
                if gid is not None:
                    if uid is None:
                        field(tr("复用组", "Reuse group"),tr("mui-{}（GID: {}，卸载时保留）", "mui-{} (GID {}, kept after uninstall)", part, gid))
                    else:
                        field(tr("复用用户和组", "Reuse user and group"),tr(
                            "mui-{}（UID: {}，GID: {}，卸载时保留）",
                            "mui-{} (UID {}, GID {}, kept after uninstall)", part, uid, gid))
            if any(uid is not None for uid,gid in plan.values()) and not yes(tr("确认复用上述系统用户？", "Reuse the system users listed above?")):
                field(tr("安装结果", "Installation result"),tr("已取消", "Canceled"))
                return
            if role=="admin":
                check_admin_ports()
            site=choose_site() if role=="admin" else None
    if (resume or reinstall) and not choose_again and role=="admin" and site["mode"]=="domain":
        check_domain_dns(parse_origin(site["url"])[0])
    if not resume:
        tag=TAG if role=="agent" or TAG.startswith("v") and not reinstall else latest()
    version(tag)
    if state["shared"].get("version"):
        require(version(tag)[0]==version(state["shared"]["version"])[0],tr(
            "共享助手主版本不兼容，请先核对版本",
            "Incompatible shared helper major version. Check the versions before continuing."))
    with tempfile.TemporaryDirectory() as tmpdir:
        tmp=Path(tmpdir)
        heading(tr("安装进度", "Installation progress"))
        field(tr("正在下载并验证", "Downloading and verifying"),f"{LABEL[role]} {tag}")
        index=stage_release(tmp,tag,role,arch)
        if role=="admin" and not reinstall:
            field(tr("正在下载并验证", "Downloading and verifying"),"Caddy")
            site["version"]=stage_caddy(tmp,index,arch)
        if reinstall and (not resume or resume["phase"]=="remove"):
            heading(tr("重装确认", "Confirm reinstallation"))
            field(tr("保留内容", "Keep"),tr("专用 Caddy 和证书", "Dedicated Caddy service and certificates"))
            field(tr("保留面板地址", "Retain panel URL"),site["url"])
            field(tr("将永久清空", "Permanently delete"),tr(
                "管理库、账号、节点关联、密钥、配置和本机备份。",
                "Admin database, accounts, node associations, keys, configuration and local backups."))
            field(tr("影响", "Impact"),tr(
                "旧订阅失效，节点需重新接入。",
                "Existing subscriptions will expire and nodes will need to enroll again."))
            if not yes(tr("确认重新安装 Admin？", "Reinstall Admin?")):
                return
        with exclusive(state,bool(resume)):
            if resume:
                require(read_json(PENDING)==resume,tr("安装进度已变化", "Installation progress has changed"))
                job=resume
                if choose_again:
                    require(not any(exists(path) for path in (CFILE,CADDY/"install.json",unitfile("caddy"))),
                            tr(
                                "检测到新的 Caddy 配置，取消安装",
                                "Installation canceled because a new Caddy configuration was detected"))
                    job.update(phase="prepare",site=site)
                    save(PENDING,job)
            else:
                if reinstall:
                    validate_removal(state,[role],True)
                else:
                    require(preflight_new(state,role)==plan,tr("用户或组已变化，请重新安装", "The user or group has changed. Run the installer again."))
                job={"action":"reinstall" if reinstall else "install","tag":tag,"role":role,"site":site,
                     "accounts":plan,
                     "phase":"remove" if reinstall else "prepare"}
                save(PENDING,job)
            if job["phase"]=="remove":
                validate_removal(state,["admin"],True)
                halt(["admin"])
                clear_tree(ADMIN)
                job["phase"]="prepare"
                save(PENDING,job)
            state["roles"][role]=tag
            if site:
                state["site"]=site
            field(tr("正在配置", "Configuring"),tr("服务账户和目录", "Service accounts and directories"))
            for part in accounts(role):
                account(state,part,job)
            layout(role)
            binary=UNITS[role]
            write(SIDE[role]/"bin"/binary,(tmp/binary).read_bytes(),0o755)
            set_shared(state,tag,tmp)
            if role=="admin":
                if not reinstall:
                    directory(CADDY,0o750,0,"mui-caddy")
                    directory(CBIN.parent)
                    write(CBIN,(tmp/"caddy").read_bytes(),0o755)
                    if not exists(TLS_STATE):
                        directory(TLS_STATE,0o700,"mui-caddy","mui-caddy")
                    start_site(state,job)
                    job["phase"]="services"
                    save(PENDING,job)
                else:
                    site=read_site(state)
                write(ADMIN/"m-ui.env",admin_environment(site))
            else:
                if agent:
                    env,token=agent
                    # Only a fresh authorized install reaches this branch.
                    # Resume, restart and upgrades keep the original agent.env.
                    env+=f"M_UI_AGENT_INSTALLATION_UUID={uuid.uuid4()}\n"
                    write(AGENT/"agent.env",env)
                    write(AGENT/"data/enrollment.token",token,0o600,"mui-agent","mui-agent")
                require(exists(AGENT/"agent.env"),tr("请从面板重新复制同版本的安装命令", "Copy a new install command for the same version from the panel"))
                put_unit(state,"xray")
            put_unit(state,role)
            save(STATE,state)
            field(tr("正在启动", "Starting"),tr("特权助手和 {}", "Privileged helper and {}", LABEL[role]))
            run("systemctl","daemon-reload")
            system("enable","helper")
            system("restart","helper")
            require(active("helper"),tr("助手未启动", "The helper failed to start"))
            system("enable",role)
            finish(state)
        started=time.time()
        system("start",role)
        heading(tr("安装信息", "Installation details"))
        field(tr("管理脚本", "Management script"),MANAGER)
        field(tr("管理脚本版本", "Management script version"),state["shared"]["version"])
        shortcut=entry(state)
        if shortcut!=str(MANAGER):
            field(tr("快捷命令", "Shortcut"),shortcut)
        if role=="admin":
            field(tr("正在检查", "Checking"),tr("Admin 服务", "Admin service"))
            check_admin()
            field(tr("面板地址", "Panel URL"),site["url"])
            if site["mode"]=="self":
                field(tr("证书指纹 (SHA-256)", "Certificate fingerprint (SHA-256)"),fingerprint())
                field(tr("证书到期时间", "Certificate expiration"),output("openssl","x509","-in",CERT,"-noout","-enddate").removeprefix("notAfter="))
                field(tr("提示", "Note"),tr("请在浏览器中核对证书指纹。", "Compare the certificate fingerprint with the one in your browser."))
            show_init(state)
            field(tr("本机检查", "Local checks"),tr("HTTPS 和 gRPC 已通过", "HTTPS and gRPC passed"))
            field(tr("公网访问", "Public access"),tr("待验证", "Awaiting verification"))
        else:
            field(tr("正在检查", "Checking"),tr("Agent 注册和连接状态（最长等待 20 秒）", "Agent enrollment and connection (up to 20 seconds)"))
            check_agent(started)


def repair_helper(state,arch):
    require(state["roles"] and state["shared"].get("version"),tr("未找到可迁移的 m-ui 托管安装", "No managed m-ui installation found to migrate"))
    if "agent" in state["roles"]:
        verify_user(state,"agent")
        verify_user(state,"xray")
    old_version=state["shared"]["version"]
    require(version(old_version)<=version(TAG),tr(
        "在线修复脚本版本低于本机特权助手",
        "The online repair script is older than the local privileged helper"))
    verify_shared(state)
    check_unit("helper",state)
    update_agent=False
    if "agent" in state["roles"]:
        check_unit("agent",state)
        update_agent=unitfile("agent").read_bytes()!=service(state,"agent").encode()
    expected=service(state,"helper").encode()
    if not update_agent and old_version==TAG and unitfile("helper").read_bytes()==expected:
        print(tr("特权助手配置已是 {}，无需迁移。", "The privileged helper is already configured for {}. No migration needed.", TAG))
        return
    with tempfile.TemporaryDirectory() as work:
        tmp=Path(work)
        print(tr("正在验证 {} 特权助手及管理脚本", "Verifying the privileged helper and management script for {}", TAG))
        stage_release(tmp,TAG,"agent",arch)
        with exclusive(state):
            verify_shared(state)
            check_unit("helper",state)
            require(state["shared"].get("version")==old_version,tr("特权助手版本已改变，请重试", "The privileged helper version has changed. Try again."))
            if update_agent:
                check_unit("agent",state)
                restart_agent=active("agent")
                require(restart_agent or stopped("agent"),tr("Agent 正在切换状态，请稍后重试", "Agent is changing state. Try again shortly."))
            running=active("helper")
            set_shared(state,TAG,tmp)
            if update_agent:
                put_unit(state,"agent")
            save(STATE,state)
            run("systemctl","daemon-reload")
            system("restart" if running else "start","helper")
            require(active("helper"),tr("特权助手迁移后未能启动", "The privileged helper failed to start after migration"))
            if update_agent and restart_agent:
                system("restart","agent")
                require(active("agent"),tr("Agent 服务配置迁移后未能启动", "Agent failed to start after the service configuration migration"))
    if update_agent:
        print(tr(
            "已更新 Agent 的 Xray 配置目录写入权限。",
            "Updated Agent write permissions for the Xray configuration directory."))
    print(tr("特权助手已升级至 {}。未启动或重启 Xray。", "Upgraded the privileged helper to {} without starting or restarting Xray.", TAG))


def admin_helper(operation, **params):
    request={"operation":"admin."+operation,"service":"m-ui",**params}
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(425 if operation=="upgrade" else 10)
        sock.connect(str(RUN/"admin-update.sock"))
        sock.sendall(json.dumps(request).encode()+b"\n")
        sock.shutdown(socket.SHUT_WR)
        with sock.makefile("rb") as stream:
            response=json.loads(stream.readline(65536),object_pairs_hook=unique)
    require(response.get("ok") is True, tr("特权助手拒绝请求。", "The privileged helper rejected the request. ")+str(response.get("error","")))
    require(isinstance(response.get("result"),dict),tr("特权助手响应无效", "Invalid response from the privileged helper"))
    return response["result"]


def upgrade_admin(state):
    require("admin" in state["roles"],tr("未找到托管的 Admin 安装", "No managed Admin installation found"))
    with exclusive(state):
        verify_shared(state)
        verify_user(state,"admin")
        for part in ("admin","helper"):
            check_unit(part,state)
            require(active(part),LABEL[part]+tr(" 未运行", " is not running"))
        owned(ADMIN,True)
        owned(ADMIN/"bin",True)
        owned(ADMIN/"bin/m-ui")
        current=running_version("admin",state)
        require(version(current)<=version(TAG),tr("禁止降级 Admin", "Admin downgrades are not allowed"))
        if current==TAG:
            print(tr("Admin 已是", "Admin is already at"),TAG)
            return
    print(tr("正在验证 Admin 发布清单", "Verifying the Admin release manifest for"),TAG,flush=True)
    with tempfile.TemporaryDirectory() as work:
        tmp=Path(work)
        signed_json(TAG,"m-ui-release.json",tmp)
        digest=sha((tmp/"m-ui-release.json").read_bytes())

    # This is a one-shot command. Permanently drop root before contacting the
    # helper, which authenticates mui-admin and takes update.lock itself.
    uid,gid=state["users"]["admin"]
    os.chdir("/")
    os.setgroups([])
    os.setgid(gid)
    os.setuid(uid)
    caps=admin_helper("update_capabilities")
    require(caps.get("protocolVersion")==2 and caps.get("manifestVerifier") is True
            and caps.get("fixedPathReady") is True,tr("特权助手不支持签名升级", "The privileged helper does not support signed upgrades"))
    require(caps.get("pending") is False,tr("已有 Admin 升级正在进行", "An Admin upgrade is already in progress"))
    operation="admin_update_"+secrets.token_hex(16)
    print(tr("正在升级 Admin {} → {}，管理服务将短暂重启。操作编号 {}",
             "Upgrading Admin from {} to {}. Admin will restart briefly. Operation ID {}",
             current, TAG, operation), flush=True)
    try:
        reply=admin_helper("upgrade",operationId=operation,version=TAG,expectedManifestDigest=digest)
        require(reply.get("operationId")==operation,tr("特权助手返回的操作编号不匹配", "The operation ID from the privileged helper does not match"))
    except (OSError,ValueError):
        print(tr("未收到完整响应，正在核对原操作。", "Incomplete response. Checking the original operation."),flush=True)
    deadline=time.monotonic()+180
    while time.monotonic()<deadline:
        try:
            status=admin_helper("update_status",operationId=operation)
        except (OSError,ValueError,RuntimeError):
            time.sleep(2)
            continue
        require(status.get("operationId")==operation and status.get("version")==TAG
                and status.get("manifestDigest")==digest,tr("升级状态与目标版本不匹配", "Upgrade status does not match the target version"))
        phase=status.get("phase")
        if phase in ("succeeded","success_cleanup_pending"):
            print(tr("Admin 已升级至 {} 并通过健康检查。", "Admin upgraded to {} and passed the health check.", TAG))
            if phase=="success_cleanup_pending":
                print(tr("旧文件待清理，请检查特权助手日志。", "Old files still need cleanup. Check the privileged helper logs."))
            return
        require(phase in ("preparing","awaiting_restart","restarting","awaiting_health"),
                tr(
                    "Admin 升级未成功，状态 {} {}",
                    "Admin upgrade failed at stage {} {}", phase, status.get('errorCode','')))
        time.sleep(2)
    raise RuntimeError(tr(
        "无法确认 Admin 升级结果，请先检查特权助手日志和面板版本，勿重复提交。",
        "Cannot confirm the Admin upgrade. Check the privileged helper logs and panel version before submitting another request."))


def restore_caddy(state,job):
    previous=CBIN.with_name("caddy.previous")
    expected=job["site"]["binarySHA256"]
    if exists(previous):
        owned(previous)
        require(sha(previous.read_bytes())==expected,tr("原 Caddy 备份异常", "Invalid Caddy backup"))
        os.replace(previous,CBIN)
    require(sha(CBIN.read_bytes())==expected,tr("原 Caddy 程序已丢失", "The original Caddy binary is missing"))
    state["site"]=job["site"]
    record_site(state)
    if job["running"]:
        system("restart","caddy")
        check_started_caddy(state["site"],active("admin"))
    finish(state)


def upgrade(state,arch):
    site=read_site(state)
    running=active("caddy")
    heading(tr("升级 Caddy", "Upgrade Caddy"))
    field(tr("当前版本", "Current version"),site["version"])
    with tempfile.TemporaryDirectory() as work:
        tmp=Path(work)
        index=signed_json(latest(),"m-ui-install.json",tmp)
        target=caddy_asset(index,arch)["version"]
        field(tr("目标版本", "Target version"),target)
        require(version(target)>=version(site["version"]),tr("禁止降级 Caddy", "Caddy downgrades are not allowed"))
        if target==site["version"]:
            field(tr("检查结果", "Check result"),tr("已是最新版本", "Already up to date"))
            return
        if running and not yes(tr("升级将短暂中断公网连接，确认继续？", "The upgrade will briefly interrupt public connections. Continue?")):
            return
        field(tr("正在下载并验证", "Downloading and verifying"),"Caddy "+target)
        stage_caddy(tmp,index,arch)
        with exclusive(state):
            require(read_site(state)==site and active("caddy")==running,tr("Caddy 状态已变化", "Caddy state has changed"))
            candidate=CBIN.with_name("caddy.new")
            previous=CBIN.with_name("caddy.previous")
            require(not exists(previous) and not exists(candidate),tr("存在未完成的 Caddy 升级", "A Caddy upgrade is still pending"))
            write(candidate,(tmp/"caddy").read_bytes(),0o755)
            try:
                validate_caddy(candidate)
                job={"action":"caddy","site":site,"running":running}
                save(PENDING,job)
                try:
                    write(previous,CBIN.read_bytes(),0o755)
                    os.replace(candidate,CBIN)
                    sync_dir(CBIN.parent)
                    if running:
                        system("restart","caddy")
                        require(active("caddy"),tr("专用 Caddy 启动失败", "The dedicated Caddy service failed to start"))
                        check_started_caddy(site,active("admin"))
                    state["site"]["version"]=target
                    record_site(state)
                except BaseException:
                    restore_caddy(state,job)
                    raise
                finish(state)
                previous.unlink()
            finally:
                candidate.unlink(missing_ok=True)
            field(tr("升级结果", "Upgrade result"),"Caddy "+target+tr(" 已安装", " installed"))


def service_action(state,action,targets,job=None):
    started=time.time()
    if "caddy" in targets and action!="start":
        field(tr("影响", "Impact"),tr(
            "公网入口和 Agent 连接会中断，Caddy 停止期间暂停续期。",
            "Public access and Agent connections will be interrupted. Certificate renewal pauses while Caddy is stopped."))
    if "admin" in targets and action!="start":
        field(tr("影响", "Impact"),tr(
            "Admin 暂停期间节点管理连接将中断。",
            "Node management connections will be interrupted while Admin is stopped."))
    with exclusive(state,job is not None):
        if job is not None:
            require(read_json(PENDING)==job and not set(targets).intersection(accounts(job["role"])),
                    tr(
                        "安装进度已变化或目标服务尚未安装完成",
                        "Installation progress has changed or the target service is not fully installed"))
        for part in targets:
            check_unit(part,state)
        if "caddy" in targets and action!="stop":
            read_site(state)
        for part in (list(reversed(targets)) if action=="stop" else targets):
            if (action=="start" and active(part)) or (action=="stop" and stopped(part)):
                field(LABEL[part],tr("当前状态无需更改", "No change needed"))
                continue
            if part=="agent" and action!="stop":
                check_unit("helper",state)
                system("start","helper")
                (AGENT/"data/heartbeat").unlink(missing_ok=True)
            system(action,part)
            require(stopped(part) if action=="stop" else active(part),LABEL[part]+tr(" 状态异常", " is in an unexpected state"))
            field(LABEL[part],tr("已停止", "Stopped") if action=="stop" else tr("运行中", "Running"))
    if action!="stop":
        if "admin" in targets:
            check_admin()
        if "admin" in state["roles"] and active("caddy") and ("admin" in targets or "caddy" in targets):
            check = check_started_caddy if "caddy" in targets else check_https
            check(state["site"],active("admin"))
        if "agent" in targets:
            check_agent(started)


def select(options,title):
    if len(options)==1:
        return options[0][1]
    heading(title)
    for i,(label,_) in enumerate(options,1):
        print(f"{i}. {label}")
    print(tr("0. 返回", "0. Back"))
    choice=ask(tr("请选择", "Choose an option"))
    if choice.isdigit() and 1<=int(choice)<=len(options):
        return options[int(choice)-1][1]


def install_title(job):
    return (tr("重装", "Reinstall") if job["action"]=="reinstall" else tr("安装", "Install"))+" "+LABEL[job["role"]]


def resume_install(state,arch,job):
    field(tr("上次未完成的操作", "Unfinished operation"),install_title(job))
    phase=job.get("phase","prepare")
    site=job.get("site") or {}
    # Earlier versions kept the prepare phase while waiting for Caddy.
    if (phase=="prepare" and job["action"]=="install" and job["role"]=="admin"
            and state.get("site",{}).get("configSHA256")):
        phase="certificate"
    stages={
        "prepare": tr("准备安装", "Preparing installation"),
        "remove": tr("清理旧数据", "Removing old data"),
        "certificate": tr("验证 HTTPS 证书", "Validating the HTTPS certificate"),
        "services": tr("配置和启动服务", "Configuring and starting services"),
    }
    field(tr("中断阶段", "Interrupted stage"),stages.get(phase,phase))
    if site.get("url"):
        field(tr("面板地址", "Panel URL"),site["url"])
    if job["action"]=="install" and site.get("challenge") and phase!="services":
        field(tr("证书验证端口", "Certificate validation port"),f"TCP {site['challenge']}")
    if job["action"]=="install" and job["role"]=="admin" and phase in ("prepare","certificate"):
        field(tr("选项", "Options"),tr(
            "y 继续安装，n 清除本次 Caddy 配置并返回主菜单，回车保留进度",
            "Enter y to resume, n to remove this Caddy configuration and return to the menu, or press Enter to keep your progress."))
        answer=ask(tr("按照记录继续安装 [y/n]", "Resume the saved installation [y/n]")).strip().lower()
        if answer=="n":
            reset_install_site(state,job)
        if answer!="y":
            return False
    elif not yes(tr("按照记录继续安装？", "Resume the saved installation?")):
        return False
    schedule_install(state,job["role"],arch,resume=job)
    return True


def menu(state,arch):
    job=read_json(PENDING) if exists(PENDING) else None
    targets=installed(state)
    if job is not None:
        require(job["action"] in ("install","reinstall"),tr("操作进度已变化，请重新运行 mui", "Progress has changed. Run mui --lang en again."))
        # Account creation records the role before its services are ready.
        targets=[part for part in targets if part not in accounts(job["role"])]
    heading(tr("m-ui 服务管理", "m-ui service management"))
    field(tr("脚本版本", "Script version"),TAG)
    for part in targets:
        status=tr("运行中", "Running") if active(part) else tr("已停止", "Stopped")
        field(LABEL[part],tr("{}（{}）", "{} ({})", status, running_version(part,state)))
    status="absent"
    if "admin" in targets:
        field(tr("面板地址", "Panel URL"),state["site"]["url"])
        try:
            status=init_socket("status")
        except (OSError,RuntimeError):
            status="unknown"
    title={
        "absent": tr("安装 Admin", "Install Admin"),
        "pending": tr("继续初始化", "Continue setup"),
        "completed": tr("重新安装 Admin（保留 Caddy）", "Reinstall Admin (keep Caddy)"),
        "unknown": tr("初始化状态未知，请检查 Admin 服务", "Setup status unknown. Check the Admin service."),
    }
    if targets:
        print("---------------------------------")
    if job is not None:
        print("1.",(tr("继续", "Resume: ") if job["phase"]!="choose_site" else "")+install_title(job))
    else:
        print("1.",title[status])
    if targets and job is None:
        label=tr("卸载", "Uninstall") if len(state["roles"])>1 else tr("卸载 ", "Uninstall ")+("Agent" if targets==["agent"] else "Admin + Caddy")
        print("2.",label)
    if targets:
        print(tr("3. 启动\n4. 停止\n5. 重启", "3. Start\n4. Stop\n5. Restart"))
    if "caddy" in targets and job is None:
        print(tr("6. 升级 Caddy", "6. Upgrade Caddy"))
    full_choice="7" if targets else "2"
    print(full_choice+".",tr("彻底卸载 m-ui（含安装残留）", "Uninstall all of m-ui (including leftover files)"))
    print(tr("0. 退出", "0. Exit"))
    choice=ask(tr("请选择", "Choose an option"))
    if choice=="0":
        return False
    if choice==full_choice:
        return not uninstall_all()
    if choice=="1" and job is not None:
        if job["phase"]=="choose_site":
            schedule_install(state,"admin",arch,resume=job)
        else:
            resume_install(state,arch,job)
    elif choice=="1" and status=="pending":
        with exclusive(state):
            show_init(state)
    elif choice=="1" and status in ("completed","absent"):
        schedule_install(state,"admin",arch)
    elif choice=="2" and targets and job is None:
        options=[("Admin + Caddy" if k=="admin" else "Agent",[k]) for k in ("admin","agent") if k in targets]
        if len(options)>1:
            options.append((tr("全部（Admin + Caddy + Agent）", "All (Admin + Caddy + Agent)"),["agent","admin"]))
        roles=select(options,tr("选择卸载范围", "Choose what to uninstall"))
        if roles:
            uninstall(state,roles)
            if not state["roles"]:
                return False
    elif choice in ("3","4","5") and targets:
        options=[(LABEL[k],[k]) for k in targets]
        if len(options)>1:
            options.append((tr("全部", "All"),targets))
        parts=select(options,{"3":tr("启动服务", "Start services"),"4":tr("停止服务", "Stop services"),"5":tr("重启服务", "Restart services")}[choice])
        if parts:
            service_action(state,{"3":"start","4":"stop","5":"restart"}[choice],parts,job)
    elif choice=="6" and "caddy" in targets and job is None:
        upgrade(state,arch)
    else:
        field(tr("提示", "Note"),tr("请选择可用操作", "Choose an available option"))
    return True


def main(argv,body):
    if argv==["--version"]:
        print(TAG)
        return
    if argv in (["-h"],["--help"]):
        field(tr("脚本版本", "Script version"),TAG)
        print(tr("语言选项放在最前面。使用 --lang en 切换到英文，使用 --lang zh 切换到中文。",
                 "Put --lang en or --lang zh before other arguments to select English or Chinese."))
        print(tr(
            "以 root 身份在 Linux systemd 主机执行 bash install.sh。首次运行即可使用 mui 打开管理菜单。",
            "Run bash install.sh --lang en as root on a Linux host with systemd. Then run mui --lang en to reopen the menu."))
        print(tr(
            "运行 mui --version 查看管理脚本版本。",
            "Run mui --version to check the management script version."))
        print(tr(
            "运行 mui --uninstall 或 bash install.sh --uninstall 彻底卸载本机 m-ui，清理未完成的安装和残留文件。",
            "Run mui --lang en --uninstall or bash install.sh --lang en --uninstall to remove all local m-ui services, data and unfinished installations."))
        print(tr(
            "运行 mui --uninstall-agent 直接确认卸载本机 Agent 和受管 Xray，保留同机 Admin 与 Caddy。",
            "Run mui --lang en --uninstall-agent to confirm removal of the local Agent and managed Xray. Admin and Caddy are kept."))
        print(tr(
            "面板无法确认升级时，执行 bash install.sh --upgrade-admin 升级并重启 Admin",
            "If the panel cannot confirm the upgrade, run bash install.sh --lang en --upgrade-admin to upgrade and restart Admin."))
        print(tr(
            "迁移特权助手和 Agent 配置目录权限，请执行 bash install.sh --repair-helper",
            "Run bash install.sh --lang en --repair-helper to migrate the privileged helper and Agent configuration directory permissions."))
        return
    require(os.geteuid()==0 and platform.system()=="Linux" and Path("/run/systemd/system").is_dir(),
            tr("请在 Linux systemd 主机上以 root 身份运行", "Run as root on a Linux host with systemd"))
    require(sys.version_info>=(3,9),tr("需要 Python 3.9 或更高版本", "Python 3.9 or later is required"))
    os.environ["LC_ALL"]="C"
    if argv==["--uninstall"]:
        # Recovery must work even without a readable state file or a shortcut.
        uninstall_all()
        return
    arch={"x86_64":"amd64","amd64":"amd64","aarch64":"arm64","arm64":"arm64"}.get(platform.machine())
    require(arch,tr("仅支持 Linux amd64 和 arm64", "Only Linux amd64 and arm64 are supported"))
    state=load()
    if argv==["--uninstall-agent"]:
        # Never let the shortcut enter legacy cleanup or resume an unrelated job.
        resume=exists(PENDING)
        if resume:
            require(read_json(PENDING)=={"action":"remove","roles":["agent"]},
                    tr(
                        "存在其他未完成的操作，请运行 mui 查看进度",
                        "Another operation is pending. Run mui --lang en to check progress."))
        require("agent" in state["roles"],tr(
            "未找到本机 Agent 安装记录，未执行卸载",
            "No local Agent installation record found. Nothing was uninstalled."))
        field(tr("卸载范围", "Uninstall scope"),tr(
            "仅本机 Agent 和受管 Xray，保留同机 Admin 与 Caddy",
            "Only the local Agent and managed Xray. Admin and Caddy on this host are kept."))
        uninstall(state,["agent"],resume)
        return
    agent=None
    if argv[:1]==["--authorized-agent"]:
        require("agent" not in state["roles"],DUPLICATE)
        agent=agent_input(argv[1:])
    else:
        require(not argv or argv in (["--upgrade-admin"],["--repair-helper"]),tr("请直接运行 mui 选择操作", "Run mui --lang en and choose an action"))
    skip_shortcut=False
    if argv not in (["--upgrade-admin"],["--repair-helper"]) and not exists(PENDING):
        skip_shortcut=handle_legacy_project_residue(state)
        state=load()
    if not skip_shortcut:
        prepare_shortcut(state,body)
    if argv==["--upgrade-admin"]:
        upgrade_admin(state)
        return
    if argv==["--repair-helper"]:
        repair_helper(state,arch)
        return
    if agent:
        require(not exists(PENDING),tr(
            "本机有未完成的操作，Agent 安装已暂停。请运行 mui 查看进度。如需清空本机全部 m-ui 数据，请运行 mui --uninstall 或 bash install.sh --uninstall。",
            "Agent installation paused because a local operation is pending. Run mui --lang en to review it. To erase all local m-ui data, run mui --lang en --uninstall or bash install.sh --lang en --uninstall."))
        schedule_install(state,"agent",arch,agent=agent)
        return
    if exists(PENDING):
        job=read_json(PENDING)
        if job["action"]=="remove":
            field(tr("上次未完成的操作", "Unfinished operation"),tr("卸载", "Uninstall"))
            uninstall(state,job["roles"],True)
            return
        elif job["action"]=="caddy":
            field(tr("上次未完成的操作", "Unfinished operation"),tr("升级 Caddy", "Upgrade Caddy"))
            with exclusive(state,True):
                restore_caddy(state,job)
            return
        elif job["action"] in ("install","reinstall"):
            if job["phase"]!="choose_site" and resume_install(state,arch,job):
                return
        else:
            raise RuntimeError(tr("无法识别的安装记录", "Unrecognized installation record"))
    while menu(state,arch):
        state=load()


if __name__=="__main__":
    try:
        main(ARGS,manager_body)
    except (KeyboardInterrupt,EOFError):
        sys.exit(tr("操作已取消或中断", "Operation canceled or interrupted"))
    except BlockingIOError:
        sys.exit(tr(
            "已有安装或升级正在进行，请稍后重试",
            "An installation or upgrade is already in progress. Try again later."))
    except (OSError,ValueError,KeyError,TypeError,RuntimeError,subprocess.CalledProcessError,tarfile.TarError) as err:
        sys.exit(tr("操作未完成: ", "Operation incomplete: ")+str(err))
MUI_MANAGER
