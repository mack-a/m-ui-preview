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

TAG = "v0.0.1"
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
LABEL = {"admin": "Admin", "agent": "Agent", "caddy": "Caddy", "xray": "Xray", "helper": "特权助手"}
URL_FLAGS = ["curl", "-qfsSL", "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "10"]
DUPLICATE = "检测到已安装 Agent。如需重装，请先运行 mui 卸载 Agent，再从面板复制新的安装命令。"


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
    require(kind and info.st_uid == 0 and not info.st_mode & 0o022, f"路径归属或权限异常: {path}")


def directory(path, mode=0o755, user=0, group=0):
    require(not path.is_symlink(), f"拒绝符号链接: {path}")
    if not path.exists():
        path.mkdir(mode=mode)
    if isinstance(user, str):
        user = pwd.getpwnam(user).pw_uid
    if isinstance(group, str):
        group = grp.getgrnam(group).gr_gid
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and info.st_uid in (0,user), f"目录归属异常: {path}")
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
    require(not path.is_symlink(), f"拒绝符号链接: {path}")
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
        require(k not in result, "清单字段重复")
        result[k] = v
    return result


def read_json(path):
    owned(path)
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def version(tag):
    require(re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag or ""), "版本号无效")
    return tuple(map(int,tag[1:].split(".")))


def fetch(url, path, limit=134217728):
    run(*URL_FLAGS, "--max-time", 180, "--max-filesize", limit, "-o", path, url)
    require(0 < path.stat().st_size <= limit, f"下载大小异常: {path.name}")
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
    require(obj["repository"] == REPO and obj["releaseTag"] == tag and obj["schemaVersion"] == 1, "发布标识不匹配")
    return obj


def release_asset(manifest, component, arch, tmp):
    prefix = "m-ui_linux_" if component == "m-ui-admin" else "m-ui-agent_linux_"
    name = prefix + arch + ("" if component == "m-ui-admin" else ".tar.gz")
    assets = manifest["assets"]
    matches = [a for a in assets if a["name"] == name]
    require(1 <= len(assets) <= 16 and len(set(a["name"] for a in assets)) == len(assets)
            and len(matches)==1, f"发布清单缺失或重复: {name}")
    asset = matches[0]
    require(asset["component"] == component and asset["architecture"] == arch and asset["os"] == "linux"
            and 0 < asset["size"] <= 134217728, f"发布信息不匹配: {name}")
    tag = manifest["releaseTag"]
    data = fetch(f"https://github.com/{REPO}/releases/download/{tag}/{name}", tmp/name)
    require(len(data)==asset["size"] and sha(data)==asset["sha256"], f"校验失败: {name}")
    return tmp/name


def unpack(package, names, tmp):
    # Never materialize arbitrary archive paths, links or special entries.
    with tarfile.open(package, "r:gz") as archive:
        seen = set()
        for item in archive:
            if item.name not in names:
                continue
            require(item.name not in seen and item.isfile() and 0 < item.size <= 268435456, "归档条目异常")
            seen.add(item.name)
            with archive.extractfile(item) as stream:
                write(tmp/item.name, stream.read(), 0o755)
        require(seen == set(names), "安装包缺少程序或签名")


def stage_release(tmp, tag, role, arch):
    index = signed_json(tag, "m-ui-install.json", tmp)
    manager = fetch(f"https://raw.githubusercontent.com/{REPO}/{tag}/scripts/install.sh", tmp/"install.sh", 2097152)
    require(sha(manager)==index["managerSHA256"], "管理脚本摘要不匹配")
    manifest = signed_json(tag,"m-ui-release.json",tmp)
    require(manifest["channel"] == "stable" and manifest["signingKeyId"] == sha(base64.b64decode(RELEASE_KEY))
            and manifest["helperSigningKeyId"] == sha(base64.b64decode(HELPER_KEY)), "发布签名标识错误")
    if role=="admin":
        require(arch=="amd64", "Admin 仅支持 linux/amd64")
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
    require(not data["draft"] and not data["prerelease"],"缺少正式发布版本")
    version(data["tag_name"])
    return data["tag_name"]


def stage_caddy(tmp, index):
    item = index["caddy"]
    tag = item["version"]
    version(tag)
    name = f"caddy_{tag[1:]}_linux_amd64.tar.gz"
    require(item["name"]==name, "Caddy 版本或架构不匹配")
    package = tmp/name
    data = fetch(f"https://github.com/caddyserver/caddy/releases/download/{tag}/{name}",package)
    require(sha(data)==item["sha256"], "Caddy 摘要不匹配")
    unpack(package,["caddy"],tmp)
    require(output(tmp/"caddy","version").split()[0]==tag, "Caddy 版本校验失败")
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


def check_unit(role, state):
    file=unitfile(role)
    owned(file)
    require(sha(file.read_bytes())==state["units"][role], f"服务定义已更改: {file}")
    path=output("systemctl","show",unit(role),"-p","FragmentPath","--value")
    require(path==str(file) and not output("systemctl","show",unit(role),"-p","DropInPaths","--value"),
            f"服务引用了外部配置: {file}")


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
    require(state["schema"] in (1,2) and set(state["roles"]) <= {"admin","agent"}, "不支持的安装记录")
    if state["schema"]==2:
        require(isinstance(state.get("reused"),dict) and set(state["reused"]) <= set(state["users"])
                and all(k in ("user","group") for k in state["reused"].values()),"复用账户记录异常")
    return state


@contextlib.contextmanager
def exclusive(snapshot, resume=False):
    for path in [ROOT,RUN]:
        if not exists(path):
            path.mkdir(mode=0o755,exist_ok=True)
            path.chmod(0o755)
        owned(path,True)
    lock=RUN/"update.lock"
    fd=os.open(lock,os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK,0o600)
    try:
        owned(lock)
        require(stat.S_IMODE(os.fstat(fd).st_mode)==0o600,"操作锁权限异常")
        fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
        require(load()==snapshot,"安装范围已改变，请重新确认")
        require(resume==exists(PENDING),"操作进度已变化，请重新运行 mui")
        for path in (RUN/"installer.lock",RUN/"admin-update.json",RUN/"agent-update.json",
                     ADMIN/"bin/m-ui.previous",AGENT/"bin/m-ui-agent.previous"):
            require(not exists(path),f"升级事务未结束: {path}")
        yield
    finally:
        os.close(fd)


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
        require(not user,f"{name} 缺少同名主组，不能复用")
        return [None,None]
    gid=group.gr_gid
    users=pwd.getpwall()
    require(gid>0 and not any(g.gr_gid==gid and g.gr_name!=name for g in grp.getgrall()),
            f"{name} 的 GID 不独立，不能复用")
    members={name} if user else set()
    # Agent may already be a supplementary member of the Xray service group.
    if part=="xray" and lookup(pwd.getpwnam,"mui-agent"):
        members.add("mui-agent")
    require(set(group.gr_mem)<=members and not any(u.pw_gid==gid and u.pw_name!=name for u in users),
            f"{name} 组有其他成员，不能复用")
    if not user:
        return [None,gid]
    uid=user.pw_uid
    require(0<uid<=system_uid_max() and not any(u.pw_uid==uid and u.pw_name!=name for u in users),
            f"{name} 不是独立的系统用户，不能复用")
    require(user.pw_gid==gid and user.pw_shell in ("/usr/sbin/nologin","/sbin/nologin","/bin/nologin","/usr/bin/nologin"),
            f"{name} 主组不匹配或登录 shell 不是 nologin，不能复用")
    allowed={gid}
    if part=="agent":
        xray=lookup(grp.getgrnam,"mui-xray")
        if xray:
            allowed.add(xray.gr_gid)
    require(set(os.getgrouplist(name,gid))<=allowed,f"{name} 有额外组权限，不能复用")
    return [uid,gid]


def preflight_new(state, role):
    require(role not in state["roles"],DUPLICATE if role=="agent" else "Admin 已安装")
    for path in owned_dirs(role):
        require(not exists(path),f"已有安装或非托管路径: {path}")
    for part in accounts(role)+([] if state["roles"] else ["helper"]):
        require(not exists(unitfile(part)) and output("systemctl","show",unit(part),"-p","LoadState","--value")=="not-found",
                f"已有同名服务: {unit(part)}")
    if not state["roles"]:
        require(not exists(HELPER),"助手归属不明")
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


def project_unit_files():
    # Match the service's own executable or configuration, never a partial
    # directory name, a description, or an argument to a backup command.
    markers=[str(LEGACY_ROOT)]+[str(path) for path in project_dirs()+project_helpers()]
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
            if file.is_symlink() or not file.is_file():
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
    names=[file.name for file in files]
    for name in names:
        run("systemctl","stop",name)
        result=run("systemctl","show",name,"-p","ActiveState","--value")
        require(result.stdout.strip() in (b"inactive",b"failed"),
                f"服务未能停止，取消清理: {name}")
    for name in names:
        run("systemctl","disable",name)


def clean_legacy_project(state,confirmed_units):
    with exclusive(state):
        require(not load()["roles"],"已检测到安装记录，请返回主菜单使用卸载功能")
        units=project_unit_files()
        require(units==confirmed_units,"待清理服务已变化，请重新确认")
        dirs=[path for path in project_dirs() if path.is_relative_to(ROOT) and exists(path)]
        helpers=[path for path in project_helpers() if path.is_relative_to(ROOT) and exists(path)]
        managers=[path for path in project_managers() if path.is_relative_to(ROOT) and exists(path)]
        roots=[path for path in (ROOT,LEGACY_ROOT) if exists(path)]
        for path in roots:
            owned(path,True)
        if exists(LEGACY_ROOT):
            require(not os.path.ismount(LEGACY_ROOT),f"拒绝删除挂载点: {LEGACY_ROOT}")
        if helpers:
            owned(HELPER.parent,True)
        for file in units+helpers+managers:
            owned(file)
        for path in dirs:
            owned(path,True)
            require(not os.path.ismount(path),f"拒绝删除挂载点: {path}")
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
    field("清理结果","无安装记录的项目遗留已按卸载流程清理")


def handle_legacy_project_residue(state):
    if not legacy_project_residue(state):
        return False
    units=project_unit_files()
    dirs=[path for path in project_dirs() if exists(path)]
    heading("历史安装遗留")
    paths=dirs+[LEGACY_ROOT] if exists(LEGACY_ROOT) else dirs
    paths.extend(path for path in project_helpers() if exists(path))
    field("发现路径","、".join(str(path) for path in paths) or "无")
    field("发现服务","、".join(file.name for file in units) or "无")
    field("清理范围","按卸载流程停止并移除匹配服务，删除 /etc/m-ui 的项目目录和整个旧版 /etc/mui 目录")
    field("影响","对应数据库、密钥、配置、证书和身份数据可能一并删除")
    field("保留项","无安装记录时无法确认 mui-* 账号与防火墙规则归属，因此保留")
    if yes("确认清理这些遗留项？"):
        clean_legacy_project(state,units)
        return False
    else:
        field("清理结果","已保留遗留项，返回主菜单")
        return True


def verify_manager(state):
    owned(MANAGER)
    require(sha(MANAGER.read_bytes())==state["shared"].get(MANAGER.name),f"管理脚本归属不明或已更改: {MANAGER}")


def verify_shared(state):
    verify_manager(state)
    owned(HELPER)
    require(sha(HELPER.read_bytes())==state["shared"][HELPER.name],f"共享程序已更改: {HELPER}")


def account(state, part, job):
    name="mui-"+part
    if part in state.get("reused",{}):
        require(existing_account(part)==state["users"][part],f"{name} 复用身份已变化")
    if part not in state["users"]:
        uid,gid=job.get("accounts",{}).get(part,[None,None])
        created=job.get("createdGroups",{}).get(part)
        require(existing_account(part)==[uid,created or gid],f"{name} 用户或组已变化，停止安装")
        if gid is None and created is None:
            run("groupadd","--system",name)
            created=grp.getgrnam(name).gr_gid
            job.setdefault("createdGroups",{})[part]=created
            save(PENDING,job)
        if uid is None:
            run("useradd","--system","--no-create-home","--gid",name,"--home-dir",SIDE[part],
                "--shell","/usr/sbin/nologin",*(["--groups","mui-xray"] if part=="agent" else []),name)
        user=pwd.getpwnam(name)
        require(user.pw_gid==(created or gid) and uid in (None,user.pw_uid),f"{name} 账户已变化")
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
            u.pw_uid>0 and g.gr_gid>0 and u.pw_shell.endswith("/nologin"),"服务账户归属不明: mui-"+part)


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
            require(not exists(ADMIN/"data/m-ui.db"),"数据库存在，不能重新生成订阅密钥")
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
        field("提示",f"{LINK} 已被占用，保留原文件。")
        field("管理脚本",MANAGER)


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
        else:
            verify_manager(state)
        ensure_link(state)
        if before!=shared:
            save(STATE,state)
    if shared.get("link"):
        field("快捷命令","mui（随时运行，打开管理菜单）")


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
        raise RuntimeError("共享助手主版本不兼容")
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
    return state["roles"].get(part,"未知")


def installed(state):
    return [k for k in ("admin","caddy","agent") if ("admin" if k=="caddy" else k) in state["roles"]]


def init_socket(cmd):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(5)
        s.connect(str(ADMIN/"data/m-ui.db.init.sock"))
        s.sendall((cmd+"\n").encode())
        value=s.makefile("rb").readline(100).decode().strip()
    require(value in ("pending","completed") if cmd=="status" else re.fullmatch("[0-9a-f]{64}",value),
            "无法确认初始化状态")
    return value


def entry(state):
    if state["shared"].get("link") and LINK.is_symlink() and LINK.readlink()==MANAGER:
        return "mui"
    return str(MANAGER)


def show_init(state):
    require(active("admin") and active("caddy"),"请先启动 Admin 和 Caddy")
    site=read_site(state)
    check_https(site)
    heading("管理员初始化")
    field("初始化链接",site["url"]+"/init#"+init_socket("issue"))
    field("下一步","在浏览器中打开初始化链接，设置管理员账号。请勿转发此链接。")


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
    require(ip,"未探测到公网 IPv4，请检查网络后重试")
    return ip


def check_domain_dns(host):
    try:
        records=socket.getaddrinfo(host,None,type=socket.SOCK_STREAM)
    except socket.gaierror as err:
        raise RuntimeError(f"{host} DNS 解析失败，请检查 A 和 AAAA 记录：{err}") from err
    addresses={ipaddress.ip_address(record[4][0]) for record in records}
    require(addresses,f"{host} 没有可用的 A 或 AAAA 记录")
    resolved=set(map(str,addresses))
    field("DNS 解析结果","、".join(sorted(resolved)))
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
    field("本机公网地址","、".join(sorted(local)) or "未探测到")
    require(local,"无法确认本机公网地址，请检查网络后重试")
    mismatch="、".join(sorted(resolved-local))
    require(not mismatch,f"{host} 的 DNS 解析与本机公网地址不匹配（{mismatch}），请修正 A 或 AAAA 记录后重试")


def valid_host(host):
    if public_ip(host):
        return True
    return bool(len(host)<=253 and re.fullmatch(
        r"([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?",host))


def parse_origin(raw):
    u=urllib.parse.urlsplit(raw)
    require(u.scheme=="https" and u.port and valid_host(u.hostname or "") and
            raw==f"https://{u.hostname}:{u.port}","请输入完整的 HTTPS 公网地址和端口")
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
                raise RuntimeError(f"无法检查 TCP 端口 {addr}:{port}: {e}") from e
    return True


def cloud(port,challenge):
    heading("云安全组")
    print("请放行以下 TCP 端口:")
    field("面板端口",port)
    if challenge:
        field("证书验证端口",f"{challenge}（自动续期需要，请保持开放）")
    ask("放行后按回车继续")


def confirm_443():
    require(yes("是否改用 TCP 443（TLS-ALPN-01）申请证书？"),"未切换到 TCP 443，请检查 TCP 80 后重试")


def choose_site():
    heading("HTTPS 模式")
    print("1. 域名\n2. 公网 IPv4\n3. 十年自签 IP")
    mode={"1":"domain","2":"ip","3":"self"}.get(ask("请选择"))
    require(mode,"未选择证书模式")
    if mode=="domain":
        host=ask("面板域名").strip().lower()
        require(valid_host(host) and not public_ip(host),"域名格式无效")
        check_domain_dns(host)
        require(yes("确认以上地址均能接收公网验证请求？"),"请检查公网访问条件")
    else:
        host=detect_ip()
        field("探测到的公网 IPv4",host)
    port=next((n for n in (20000+secrets.randbelow(40001) for _ in range(256)) if n!=20998 and free(n)),None)
    require(port,"找不到可用的业务端口")
    challenge=0
    if mode!="self":
        challenge=next((n for n in (80,443) if free(n)),0)
        if challenge==443:
            field("验证端口","本机 TCP 80 已被占用，无法使用 HTTP-01")
            confirm_443()
        elif not challenge:
            require(mode=="ip" and yes("80 和 443 均被占用，是否使用 10 年自签 IP 证书继续安装？"),"TCP 80 和 443 均被占用，请先处理验证端口")
            mode="self"
    cloud(port,challenge)
    return {"url":f"https://{host}:{port}", "mode":mode, "challenge":challenge}


def render(site):
    host,_=parse_origin(site["url"])
    challenge=site["challenge"]
    ip=public_ip(host)
    require((ip and site["mode"] in ("ip","self")) or (not ip and site["mode"]=="domain"),"站点证书模式异常")
    if site["mode"]=="self":
        require(challenge==0,"自签名模式不需要验证端口")
        tls=f'tls "{CERT}" "{KEY}"'
    else:
        require(challenge in (80,443),"不支持的证书验证方式")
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
            sha(CBIN.read_bytes())==site["binarySHA256"],"Caddy 归属或版本不匹配")
    body=CFILE.read_text()
    origins=re.findall(r"^(https://[^\s]+) \{$",body,re.M)
    require(origins==[site["url"]],"Caddy 站点不唯一或公网地址已改变")
    site["url"]=origins[0]
    site["mode"]="self" if 'tls "' in body else ("ip" if "profile shortlived" in body else "domain")
    site["challenge"]=80 if "disable_tlsalpn_challenge" in body else (443 if "disable_http_challenge" in body else 0)
    require(site==metadata["site"] and body==render(site) and sha(body.encode())==site["configSHA256"],
            "Caddy 配置或转发规则已改变")
    if site["mode"]=="self":
        owned(KEY)
        require(site["pin"]==fingerprint(),"自签名指纹已改变")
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
        require(re.search(rb"grpc-status:\s*12\b",response.stdout,re.I),"gRPC 转发异常")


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
    field("查看更多日志",f"journalctl -u {unit('caddy')} -n 80 --no-pager")


def wait_https(site):
    host,_=parse_origin(site["url"])
    port=site["challenge"]
    method={80:"TCP 80（HTTP-01）",443:"TCP 443（TLS-ALPN-01）",0:"自签名证书"}[port]
    field("正在检查",f"{host} 的 HTTPS 证书，{method}，最长等待 180 秒")
    start=time.monotonic()
    progress=15
    invocation=None
    while True:
        try:
            check_https(site,False)
            return True
        except subprocess.CalledProcessError as e:
            probe=(e.stderr or b"").decode(errors="replace").strip() or f"curl 退出码 {e.returncode}"
            untrusted=e.returncode==60
        detail,unreachable="",False
        try:
            if port and invocation is None:
                # Never reuse a previous attempt's failure, even on a rapid restart.
                invocation=output("systemctl","show",unit("caddy"),"-p","InvocationID","--value")
                if not invocation:
                    field("提示","无法定位本次 Caddy 日志，将继续检查 HTTPS")
            if invocation:
                logs=output("journalctl","_SYSTEMD_INVOCATION_ID="+invocation,"--no-pager","-n","80","-o","cat")
                detail,unreachable=certificate_error(logs,host,port)
        except (OSError,subprocess.CalledProcessError) as err:
            field("提示",f"无法读取本次 Caddy 日志，将继续检查 HTTPS（{err}）")
            invocation=""
        elapsed=int(time.monotonic()-start)
        if untrusted or not active("caddy"):
            reason="HTTPS 证书不受信任" if untrusted else "Caddy 启动失败"
            unreachable=False
        elif detail:
            reason="验证端口无法绑定或从公网访问" if unreachable else "证书申请失败"
        elif elapsed>=180:
            reason="HTTPS 验证超时，请检查云安全组和专用 Caddy 日志"
        else:
            if elapsed>=progress:
                field("等待证书",f"{method}，已等待 {elapsed} 秒")
                progress=elapsed+15
            time.sleep(2)
            continue
        field("证书验证失败",f"{host}，{method}，{reason}")
        # CA error details may include text supplied by a remote HTTP server.
        message="".join(c if c.isprintable() else " " for c in (detail or probe)[:600])
        field("Caddy 日志" if detail else "HTTPS 探测",message)
        caddy_log_hint()
        if unreachable:
            field("请检查",f"云安全组、防火墙和端口转发是否允许公网访问 TCP {port}")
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
            require(exists(CERT)==exists(KEY),"自签名证书文件不完整")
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
        elif site["mode"]=="ip" and yes("公网 IP 证书验证端口不可用，是否改用 10 年自签 IP 证书？"):
            site.update(challenge=0,mode="self")
        elif challenge==80:
            raise RuntimeError("TCP 443 已被占用，请修复 TCP 80 的公网访问后继续安装")
        else:
            raise RuntimeError("证书验证失败，请修复网络或 DNS 后继续安装")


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
    require(opt.agent_version==TAG,"安装脚本和 Agent 版本不一致")
    require(re.fullmatch(r"[A-Za-z0-9._~-]{1,1024}",opt.enrollment_token),"授权令牌格式错误")
    lines=["M_UI_MANAGED=1","M_UI_AGENT_SERVER="+opt.server,"M_UI_AGENT_PROTOCOL=3","M_UI_AGENT_TLS=true",
           f"M_UI_AGENT_ROOT={AGENT}"]
    if opt.tls_fingerprint:
        pin=opt.tls_fingerprint.lower()
        require(public_ip(host) and re.fullmatch("[0-9a-f]{64}",pin) and pin!="0"*64,"自签名 IPv4 指纹无效")
        lines.extend(["M_UI_AGENT_CA_MODE=fingerprint","M_UI_AGENT_TLS_FINGERPRINT="+pin])
    field("Admin 地址",opt.server)
    field("TLS 验证","自签证书指纹" if opt.tls_fingerprint else "系统信任的证书")
    field("授权参数","格式检查通过")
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
    raise RuntimeError("Admin 未就绪，请检查 m-ui.service 日志")


def check_agent():
    data=AGENT/"data"
    for _ in range(20):
        if (data/"heartbeat").is_file() and active("agent"):
            field("Agent 状态","在线")
            return
        if stopped("agent"):
            break
        time.sleep(1)
    if exists(data/"enrollment.token.sent"):
        field("Agent 状态","注册结果未知，请先在面板核对节点。")
        field("下一步","若已创建，先停用旧记录，再通过 mui 卸载本机 Agent 并重新授权。")
    elif not active("agent"):
        raise RuntimeError("Agent 注册或启动失败，请检查日志: journalctl -u m-ui-agent.service")
    else:
        field("Agent 状态","已安装，等待注册或重连。")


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
        require(not os.path.ismount(path),f"拒绝删除挂载点: {path}")
        shutil.rmtree(path)


def validate_removal(state,roles,reinstall=False):
    verify_shared(state)
    check_unit("helper",state)
    for role in roles:
        for part in accounts(role):
            verify_user(state,part)
            if reinstall and part in state.get("reused",{}):
                require(existing_account(part)==state["users"][part],f"mui-{part} 复用身份已变化")
            check_unit(part,state)
        for path in owned_dirs(role):
            if exists(path):
                if path==TLS_STATE:
                    require(not path.is_symlink() and path.is_dir() and path.stat().st_uid==pwd.getpwnam("mui-caddy").pw_uid,
                            "证书状态目录归属不明")
                else:
                    owned(path,True)
                require(not os.path.ismount(path),f"拒绝删除挂载点: {path}")
    if "admin" in roles:
        if reinstall:
            require(active("caddy"),"请先启动或修复专用 Caddy，原数据未改动")
            site=read_site(state)
            check_https(site,active("admin"))
            require(not active("admin") or init_socket("status")=="completed","未初始化，请选择继续初始化")
        elif exists(CFILE):
            require(not CFILE.is_symlink() and sha(CFILE.read_bytes())==state["site"]["configSHA256"],
                    "站点配置已修改，请确认归属")


def halt(parts):
    halt_unit_files([unitfile(part) for part in parts if exists(unitfile(part))])


def uninstall(state,roles,resume=False):
    if not resume:
        validate_removal(state,roles)
    heading("卸载确认")
    field("将永久清空","、".join("Admin + Caddy（管理库、账号、密钥、站点与证书）" if r=="admin"
                                else "Agent（节点身份、数据库、密钥、托管证书和受管 Xray）" for r in roles))
    field("影响","相关面板、订阅或代理流量将中断，仅处理本机。")
    if not yes("确认卸载并清空数据？"):
        field("卸载结果","已取消")
        return
    with exclusive(state,resume):
        if not resume:
            validate_removal(state,roles)
            save(PENDING,{"action":"remove","roles":roles})
        else:
            require(read_json(PENDING)=={"action":"remove","roles":roles},"卸载任务已变化")
        parts=[p for r in roles for p in (["agent","xray"] if r=="agent" else ["admin","caddy"])]
        remaining=set(state["roles"])-set(roles)
        if not remaining:
            parts.append("helper")
        for part in parts:
            if exists(unitfile(part)):
                check_unit(part,state)
        halt(parts)
        for role in roles:
            if role=="admin":
                for port in list(state["ports"]):
                    firewall(state,int(port),True)
                if exists(TLS_STATE):
                    require(not TLS_STATE.is_symlink() and not os.path.ismount(TLS_STATE),"状态目录异常")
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
            put_unit(state,"helper")
            run("systemctl","daemon-reload")
            system("restart","helper")
            require(active("helper"),"共享助手未就绪")
        else:
            HELPER.unlink(missing_ok=True)
            if state["shared"].get("link") and LINK.is_symlink() and LINK.readlink()==MANAGER:
                LINK.unlink()
            MANAGER.unlink(missing_ok=True)
            for name in ("privileged.sock","admin-update.sock"):
                sock=RUN/name
                if sock.is_socket():
                    sock.unlink()
            run("systemctl","daemon-reload")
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
                require(user.pw_uid==uid and user.pw_gid==gid, "账户已变化")
                run("userdel",name)
            if reused=="group":
                # Some userdel implementations remove the same-name group too.
                if not lookup(grp.getgrnam,name):
                    run("groupadd","--gid",gid,name)
                require(grp.getgrnam(name).gr_gid==gid,f"{name} 原有组的 GID 已变化")
                continue
            try:
                group=grp.getgrnam(name)
            except KeyError:
                continue
            if group.gr_gid==gid and not group.gr_mem and not any(u.pw_gid==gid for u in pwd.getpwall()):
                run("groupdel",name)
        finish(state)
        field("卸载结果","已完成")


def reset_install_site(state,job):
    """Discard only the unfinished Admin site's configuration, keeping the staged install."""
    with exclusive(state,True):
        require(read_json(PENDING)==job,"安装进度已变化")
        require(job["action"]=="install" and job["role"]=="admin" and job["phase"] in ("prepare","certificate")
                and not exists(unitfile("admin")) and not active("admin"),"仅可重置首次安装中未启用的面板站点")
        site=state.get("site") or job["site"]
        require(site["url"]==job["site"]["url"],"面板地址已变化，取消清理")
        _,port=parse_origin(site["url"])
        metadata=CADDY/"install.json"
        if exists(CADDY):
            owned(CADDY,True)
            require(not os.path.ismount(CADDY),"Caddy 目录是挂载点，取消清理")
        if exists(CFILE):
            owned(CFILE)
            expected=site.get("configSHA256") or sha(render(site).encode())
            require(sha(CFILE.read_bytes())==expected,"Caddy 配置已被修改，取消清理")
        if exists(metadata):
            saved=read_json(metadata)
            require(saved["site"]==site and saved["unit"]==str(unitfile("caddy")),"Caddy 站点记录已变化，取消清理")
        autosave=TLS_STATE/"config/caddy/autosave.json"
        for path in (TLS_STATE,TLS_STATE/"config",autosave.parent):
            if exists(path):
                require(not path.is_symlink() and path.is_dir() and not os.path.ismount(path),
                        f"Caddy 配置路径异常，取消清理: {path}")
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
            require(not active("caddy"),"无法确认正在运行的 Caddy 归属，取消清理")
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
    field("清理结果","已清除本次安装的 Caddy 站点配置，选择「安装 Admin」可重新选择证书")


def check_admin_ports():
    for port in (18184,20998):
        require(free(port,loopback=True),f"本机 127.0.0.1:{port} 端口已被占用，请用 ss -tanp 'sport = :{port}' 检查")


def schedule_install(state,role,arch,agent=None,resume=None):
    reinstall=role=="admin" and "admin" in state["roles"]
    choose_again=resume is not None and resume["phase"]=="choose_site"
    plan={}
    if resume:
        tag=resume["tag"]
        site=resume.get("site")
        reinstall=resume["action"]=="reinstall"
        if choose_again:
            require(role=="admin" and not reinstall and site is None,"站点安装记录异常")
            check_admin_ports()
            site=choose_site()
    else:
        if reinstall:
            validate_removal(state,["admin"],True)
            site=state["site"]
        else:
            plan=preflight_new(state,role)
            if any(gid is not None for uid,gid in plan.values()):
                heading("服务账户")
            for part,(uid,gid) in plan.items():
                if gid is not None:
                    if uid is None:
                        field("复用组",f"mui-{part}（GID: {gid}，卸载时保留）")
                    else:
                        field("复用用户和组",f"mui-{part}（UID: {uid}，GID: {gid}，卸载时保留）")
            if any(uid is not None for uid,gid in plan.values()) and not yes("确认复用上述系统用户？"):
                field("安装结果","已取消")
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
        require(version(tag)[0]==version(state["shared"]["version"])[0],"共享助手主版本不兼容，请先核对版本")
    with tempfile.TemporaryDirectory() as tmpdir:
        tmp=Path(tmpdir)
        heading("安装进度")
        field("正在下载并验证",f"{LABEL[role]} {tag}")
        index=stage_release(tmp,tag,role,arch)
        if role=="admin" and not reinstall:
            field("正在下载并验证","Caddy")
            site["version"]=stage_caddy(tmp,index)
        if reinstall and (not resume or resume["phase"]=="remove"):
            heading("重装确认")
            field("保留内容","专用 Caddy 和证书")
            field("保留面板地址",site["url"])
            field("将永久清空","管理库、账号、节点关联、密钥、配置和本机备份。")
            field("影响","旧订阅失效，节点需重新接入。")
            if not yes("确认重新安装 Admin？"):
                return
        with exclusive(state,bool(resume)):
            if resume:
                require(read_json(PENDING)==resume,"安装进度已变化")
                job=resume
                if choose_again:
                    require(not any(exists(path) for path in (CFILE,CADDY/"install.json",unitfile("caddy"))),
                            "检测到新的 Caddy 配置，取消安装")
                    job.update(phase="prepare",site=site)
                    save(PENDING,job)
            else:
                if reinstall:
                    validate_removal(state,[role],True)
                else:
                    require(preflight_new(state,role)==plan,"用户或组已变化，请重新安装")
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
            field("正在配置","服务账户和目录")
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
                    write(AGENT/"agent.env",env)
                    write(AGENT/"data/enrollment.token",token,0o600,"mui-agent","mui-agent")
                require(exists(AGENT/"agent.env"),"请从面板重新复制同版本的安装命令")
                put_unit(state,"xray")
            put_unit(state,role)
            save(STATE,state)
            field("正在启动",f"特权助手和 {LABEL[role]}")
            run("systemctl","daemon-reload")
            system("enable","helper")
            system("restart","helper")
            require(active("helper"),"助手未启动")
            system("enable",role)
            finish(state)
        system("start",role)
        heading("安装信息")
        field("管理脚本",MANAGER)
        field("管理脚本版本",state["shared"]["version"])
        shortcut=entry(state)
        if shortcut!=str(MANAGER):
            field("快捷命令",shortcut)
        if role=="admin":
            field("正在检查","Admin 服务")
            check_admin()
            field("面板地址",site["url"])
            if site["mode"]=="self":
                field("证书指纹 (SHA-256)",fingerprint())
                field("证书到期时间",output("openssl","x509","-in",CERT,"-noout","-enddate").removeprefix("notAfter="))
                field("提示","请在浏览器中核对证书指纹。")
            show_init(state)
            field("本机检查","HTTPS 和 gRPC 已通过")
            field("公网访问","待验证")
        else:
            field("正在检查","Agent 注册和连接状态（最长等待 20 秒）")
            check_agent()


def repair_helper(state,arch):
    require(state["roles"] and state["shared"].get("version"),"未找到可迁移的 m-ui 托管安装")
    if "agent" in state["roles"]:
        verify_user(state,"agent")
        verify_user(state,"xray")
    old_version=state["shared"]["version"]
    require(version(old_version)<=version(TAG),"在线修复脚本版本低于本机特权助手")
    verify_shared(state)
    check_unit("helper",state)
    update_agent=False
    if "agent" in state["roles"]:
        check_unit("agent",state)
        update_agent=unitfile("agent").read_bytes()!=service(state,"agent").encode()
    expected=service(state,"helper").encode()
    if not update_agent and old_version==TAG and unitfile("helper").read_bytes()==expected:
        print("特权助手配置已是",TAG,"，无需迁移")
        return
    with tempfile.TemporaryDirectory() as work:
        tmp=Path(work)
        print("正在验证",TAG,"特权助手及管理脚本")
        stage_release(tmp,TAG,"agent",arch)
        with exclusive(state):
            verify_shared(state)
            check_unit("helper",state)
            require(state["shared"].get("version")==old_version,"特权助手版本已改变，请重试")
            if update_agent:
                check_unit("agent",state)
                restart_agent=active("agent")
                require(restart_agent or stopped("agent"),"Agent 正在切换状态，请稍后重试")
            running=active("helper")
            set_shared(state,TAG,tmp)
            if update_agent:
                put_unit(state,"agent")
            save(STATE,state)
            run("systemctl","daemon-reload")
            system("restart" if running else "start","helper")
            require(active("helper"),"特权助手迁移后未能启动")
            if update_agent and restart_agent:
                system("restart","agent")
                require(active("agent"),"Agent 服务配置迁移后未能启动")
    if update_agent:
        print("已更新 Agent 的 Xray 配置目录写入权限。")
    print("特权助手已升级至",TAG,"。未启动或重启 Xray。")


def admin_helper(operation, **params):
    request={"operation":"admin."+operation,"service":"m-ui",**params}
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(425 if operation=="upgrade" else 10)
        sock.connect(str(RUN/"admin-update.sock"))
        sock.sendall(json.dumps(request).encode()+b"\n")
        sock.shutdown(socket.SHUT_WR)
        with sock.makefile("rb") as stream:
            response=json.loads(stream.readline(65536),object_pairs_hook=unique)
    require(response.get("ok") is True, "特权助手拒绝请求。"+str(response.get("error","")))
    require(isinstance(response.get("result"),dict),"特权助手响应无效")
    return response["result"]


def upgrade_admin(state):
    require("admin" in state["roles"],"未找到托管的 Admin 安装")
    with exclusive(state):
        verify_shared(state)
        verify_user(state,"admin")
        for part in ("admin","helper"):
            check_unit(part,state)
            require(active(part),LABEL[part]+" 未运行")
        owned(ADMIN,True)
        owned(ADMIN/"bin",True)
        owned(ADMIN/"bin/m-ui")
        current=running_version("admin",state)
        require(version(current)<=version(TAG),"禁止降级 Admin")
        if current==TAG:
            print("Admin 已是",TAG)
            return
    print("正在验证 Admin 发布清单",TAG,flush=True)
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
            and caps.get("fixedPathReady") is True,"特权助手不支持签名升级")
    require(caps.get("pending") is False,"已有 Admin 升级正在进行")
    operation="admin_update_"+secrets.token_hex(16)
    print("正在升级 Admin",current,"→",TAG,"，管理服务将短暂重启。操作编号",operation,flush=True)
    try:
        reply=admin_helper("upgrade",operationId=operation,version=TAG,expectedManifestDigest=digest)
        require(reply.get("operationId")==operation,"特权助手返回的操作编号不匹配")
    except (OSError,ValueError):
        print("未收到完整响应，正在核对原操作。",flush=True)
    deadline=time.monotonic()+180
    while time.monotonic()<deadline:
        try:
            status=admin_helper("update_status",operationId=operation)
        except (OSError,ValueError,RuntimeError):
            time.sleep(2)
            continue
        require(status.get("operationId")==operation and status.get("version")==TAG
                and status.get("manifestDigest")==digest,"升级状态与目标版本不匹配")
        phase=status.get("phase")
        if phase in ("succeeded","success_cleanup_pending"):
            print("Admin 已升级至",TAG,"并通过健康检查。")
            if phase=="success_cleanup_pending":
                print("旧文件待清理，请检查特权助手日志。")
            return
        require(phase in ("preparing","awaiting_restart","restarting","awaiting_health"),
                f"Admin 升级未成功，状态 {phase} {status.get('errorCode','')}")
        time.sleep(2)
    raise RuntimeError("无法确认 Admin 升级结果，请先检查特权助手日志和面板版本，勿重复提交。")


def restore_caddy(state,job):
    previous=CBIN.with_name("caddy.previous")
    expected=job["site"]["binarySHA256"]
    if exists(previous):
        owned(previous)
        require(sha(previous.read_bytes())==expected,"原 Caddy 备份异常")
        os.replace(previous,CBIN)
    require(sha(CBIN.read_bytes())==expected,"原 Caddy 程序已丢失")
    state["site"]=job["site"]
    record_site(state)
    if job["running"]:
        system("restart","caddy")
        check_started_caddy(state["site"],active("admin"))
    finish(state)


def upgrade(state):
    site=read_site(state)
    running=active("caddy")
    heading("升级 Caddy")
    field("当前版本",site["version"])
    with tempfile.TemporaryDirectory() as work:
        tmp=Path(work)
        index=signed_json(latest(),"m-ui-install.json",tmp)
        target=index["caddy"]["version"]
        field("目标版本",target)
        require(version(target)>=version(site["version"]),"禁止降级 Caddy")
        if target==site["version"]:
            field("检查结果","已是最新版本")
            return
        if running and not yes("升级将短暂中断公网连接，确认继续？"):
            return
        field("正在下载并验证","Caddy "+target)
        stage_caddy(tmp,index)
        with exclusive(state):
            require(read_site(state)==site and active("caddy")==running,"Caddy 状态已变化")
            candidate=CBIN.with_name("caddy.new")
            previous=CBIN.with_name("caddy.previous")
            require(not exists(previous) and not exists(candidate),"存在未完成的 Caddy 升级")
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
                        require(active("caddy"),"专用 Caddy 启动失败")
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
            field("升级结果","Caddy "+target+" 已安装")


def service_action(state,action,targets,job=None):
    if "caddy" in targets and action!="start":
        field("影响","公网入口和 Agent 连接会中断，Caddy 停止期间暂停续期。")
    if "admin" in targets and action!="start":
        field("影响","Admin 暂停期间节点管理连接将中断。")
    with exclusive(state,job is not None):
        if job is not None:
            require(read_json(PENDING)==job and not set(targets).intersection(accounts(job["role"])),
                    "安装进度已变化或目标服务尚未安装完成")
        for part in targets:
            check_unit(part,state)
        if "caddy" in targets and action!="stop":
            read_site(state)
        for part in (list(reversed(targets)) if action=="stop" else targets):
            if (action=="start" and active(part)) or (action=="stop" and stopped(part)):
                field(LABEL[part],"当前状态无需更改")
                continue
            if part=="agent" and action!="stop":
                check_unit("helper",state)
                system("start","helper")
                (AGENT/"data/heartbeat").unlink(missing_ok=True)
            system(action,part)
            require(stopped(part) if action=="stop" else active(part),LABEL[part]+" 状态异常")
            field(LABEL[part],"已停止" if action=="stop" else "运行中")
    if action!="stop":
        if "admin" in targets:
            check_admin()
        if "admin" in state["roles"] and active("caddy") and ("admin" in targets or "caddy" in targets):
            check = check_started_caddy if "caddy" in targets else check_https
            check(state["site"],active("admin"))
        if "agent" in targets:
            check_agent()


def select(options,title):
    if len(options)==1:
        return options[0][1]
    heading(title)
    for i,(label,_) in enumerate(options,1):
        print(f"{i}. {label}")
    print("0. 返回")
    choice=ask("请选择")
    if choice.isdigit() and 1<=int(choice)<=len(options):
        return options[int(choice)-1][1]


def install_title(job):
    return ("重装" if job["action"]=="reinstall" else "安装")+" "+LABEL[job["role"]]


def resume_install(state,arch,job):
    field("上次未完成的操作",install_title(job))
    phase=job.get("phase","prepare")
    site=job.get("site") or {}
    # Earlier versions kept the prepare phase while waiting for Caddy.
    if (phase=="prepare" and job["action"]=="install" and job["role"]=="admin"
            and state.get("site",{}).get("configSHA256")):
        phase="certificate"
    stages={"prepare":"准备安装","remove":"清理旧数据","certificate":"验证 HTTPS 证书","services":"配置和启动服务"}
    field("中断阶段",stages.get(phase,phase))
    if site.get("url"):
        field("面板地址",site["url"])
    if job["action"]=="install" and site.get("challenge") and phase!="services":
        field("证书验证端口",f"TCP {site['challenge']}")
    if job["action"]=="install" and job["role"]=="admin" and phase in ("prepare","certificate"):
        field("选项","y 继续安装，n 清除本次 Caddy 配置并返回主菜单，回车保留进度")
        answer=ask("按照记录继续安装 [y/n]").strip().lower()
        if answer=="n":
            reset_install_site(state,job)
        if answer!="y":
            return False
    elif not yes("按照记录继续安装？"):
        return False
    schedule_install(state,job["role"],arch,resume=job)
    return True


def menu(state,arch):
    job=read_json(PENDING) if exists(PENDING) else None
    targets=installed(state)
    if job is not None:
        require(job["action"] in ("install","reinstall"),"操作进度已变化，请重新运行 mui")
        # Account creation records the role before its services are ready.
        targets=[part for part in targets if part not in accounts(job["role"])]
    heading("m-ui 服务管理")
    field("脚本版本",TAG)
    for part in targets:
        status="运行中" if active(part) else "已停止"
        field(LABEL[part],f"{status}（{running_version(part,state)}）")
    status="absent"
    if "admin" in targets:
        field("面板地址",state["site"]["url"])
        try:
            status=init_socket("status")
        except (OSError,RuntimeError):
            status="unknown"
    title={"absent":"安装 Admin","pending":"继续初始化","completed":"重新安装 Admin（保留 Caddy）",
           "unknown":"初始化状态未知，请检查 Admin 服务"}
    if targets:
        print("---------------------------------")
    if job is not None:
        print("1.",("继续" if job["phase"]!="choose_site" else "")+install_title(job))
    elif arch=="amd64" or status!="absent" or "agent" in state["roles"]:
        print("1.",title[status])
    if targets and job is None:
        label="卸载" if len(state["roles"])>1 else "卸载 "+("Agent" if targets==["agent"] else "Admin + Caddy")
        print("2.",label)
    if targets:
        print("3. 启动\n4. 停止\n5. 重启")
    if "caddy" in targets and job is None:
        print("6. 升级 Caddy")
    print("0. 退出")
    choice=ask("请选择")
    if choice=="0":
        return False
    if choice=="1" and job is not None:
        if job["phase"]=="choose_site":
            require(arch=="amd64","Admin 仅支持 linux/amd64")
            schedule_install(state,"admin",arch,resume=job)
        else:
            resume_install(state,arch,job)
    elif choice=="1" and status=="pending":
        with exclusive(state):
            show_init(state)
    elif choice=="1" and status in ("completed","absent"):
        require(arch=="amd64","Admin 仅支持 linux/amd64")
        schedule_install(state,"admin",arch)
    elif choice=="2" and targets and job is None:
        options=[("Admin + Caddy" if k=="admin" else "Agent",[k]) for k in ("admin","agent") if k in targets]
        if len(options)>1:
            options.append(("全部（Admin + Caddy + Agent）",["agent","admin"]))
        roles=select(options,"选择卸载范围")
        if roles:
            uninstall(state,roles)
            if not state["roles"]:
                return False
    elif choice in ("3","4","5") and targets:
        options=[(LABEL[k],[k]) for k in targets]
        if len(options)>1:
            options.append(("全部",targets))
        parts=select(options,{"3":"启动服务","4":"停止服务","5":"重启服务"}[choice])
        if parts:
            service_action(state,{"3":"start","4":"stop","5":"restart"}[choice],parts,job)
    elif choice=="6" and "caddy" in targets and job is None:
        upgrade(state)
    else:
        field("提示","请选择可用操作")
    return True


def main(argv,body):
    if argv==["--version"]:
        print(TAG)
        return
    if argv in (["-h"],["--help"]):
        field("脚本版本",TAG)
        print("以 root 身份在 Linux systemd 主机执行 bash install.sh。首次运行即可使用 mui 打开管理菜单。")
        print("运行 mui --version 查看管理脚本版本。")
        print("运行 mui --uninstall-agent 直接确认卸载本机 Agent 和受管 Xray，保留同机 Admin 与 Caddy。")
        print("面板无法确认升级时，执行 bash install.sh --upgrade-admin 升级并重启 Admin")
        print("迁移特权助手和 Agent 配置目录权限，请执行 bash install.sh --repair-helper")
        return
    require(os.geteuid()==0 and platform.system()=="Linux" and Path("/run/systemd/system").is_dir(),
            "请在 Linux systemd 主机上以 root 身份运行")
    require(sys.version_info>=(3,9),"需要 Python 3.9 或更高版本")
    os.environ["LC_ALL"]="C"
    arch={"x86_64":"amd64","aarch64":"arm64"}.get(platform.machine())
    require(arch,"仅支持 Linux amd64 和 arm64")
    state=load()
    if argv==["--uninstall-agent"]:
        # Never let the shortcut enter legacy cleanup or resume an unrelated job.
        resume=exists(PENDING)
        if resume:
            require(read_json(PENDING)=={"action":"remove","roles":["agent"]},
                    "存在其他未完成的操作，请运行 mui 查看进度")
        require("agent" in state["roles"],"未找到本机 Agent 安装记录，未执行卸载")
        field("卸载范围","仅本机 Agent 和受管 Xray，保留同机 Admin 与 Caddy")
        uninstall(state,["agent"],resume)
        return
    agent=None
    if argv[:1]==["--authorized-agent"]:
        require("agent" not in state["roles"],DUPLICATE)
        agent=agent_input(argv[1:])
    else:
        require(not argv or argv in (["--upgrade-admin"],["--repair-helper"]),"请直接运行 mui 选择操作")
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
    if exists(PENDING):
        job=read_json(PENDING)
        if job["action"]=="remove":
            field("上次未完成的操作","卸载")
            uninstall(state,job["roles"],True)
            return
        elif job["action"]=="caddy":
            field("上次未完成的操作","升级 Caddy")
            with exclusive(state,True):
                restore_caddy(state,job)
            return
        elif job["action"] in ("install","reinstall"):
            if job["phase"]!="choose_site" and resume_install(state,arch,job):
                return
        else:
            raise RuntimeError("无法识别的安装记录")
    elif agent:
        schedule_install(state,"agent",arch,agent=agent)
        return
    while menu(state,arch):
        state=load()


if __name__=="__main__":
    try:
        main(sys.argv[1:],manager_body)
    except (KeyboardInterrupt,EOFError):
        sys.exit("操作已取消或中断")
    except BlockingIOError:
        sys.exit("已有安装或升级正在进行，请稍后重试")
    except (OSError,ValueError,KeyError,TypeError,RuntimeError,subprocess.CalledProcessError,tarfile.TarError) as err:
        sys.exit("操作未完成: "+str(err))
MUI_MANAGER
