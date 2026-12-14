#!/usr/bin/env python3
"""达芬奇项目服务器（飞牛版）：账号校验代理。

运行在飞牛宿主机上，提供一个 Unix Socket 接口，做两件事：
  list             列出飞牛普通账号（主用户组为 Users 或属于该组的账号）
  verify           用系统 PAM 校验某个账号的密码

另外承担一个可选的辅助任务：把应用内的最新备份复制到管理员指定的文件夹
（见下方「备份同步」），让备份在文件管理器里直接可见。

设计目的：让数据库容器不必挂载宿主机的 /etc（尤其是 /etc/shadow），
容器只通过这个 socket 查询“密码对不对”，拿不到任何密码哈希。

只依赖 Python 3 标准库和系统自带的 libpam。
"""

import ctypes
import grp
import json
import logging
import os
import pwd
import signal
import socket
import socketserver
import sys
import threading
import time

APP = "davinci-project-server"
AUTH_DIR = os.environ.get("DAVINCI_AUTH_DIR") or os.path.realpath("/var/apps/%s/var/auth" % APP)
SOCKET_PATH = os.path.join(AUTH_DIR, "auth.sock")
PAM_SERVICES = ("sshd", "login")  # 依次尝试：都使用系统自带的 PAM 配置（pam_unix）
MAX_REQUEST = 4096
FAIL_DELAY = 1.0  # 校验失败后停留 1 秒，避免被当作高速口令试探器

log = logging.getLogger("dps-authd")

# ---------- 飞牛普通账号 ----------


def regular_users():
    """飞牛里由用户创建的账号：主用户组为 Users，或属于 Users 组。"""
    try:
        users = grp.getgrnam("Users")
    except KeyError:
        return []
    gid = users.gr_gid
    names = set(users.gr_mem)
    for entry in pwd.getpwall():
        if entry.pw_gid == gid:
            names.add(entry.pw_name)
    return sorted(n for n in names if n)


# ---------- PAM ----------


class PamMessage(ctypes.Structure):
    _fields_ = [("msg_style", ctypes.c_int), ("msg", ctypes.c_char_p)]


class PamResponse(ctypes.Structure):
    _fields_ = [("resp", ctypes.c_char_p), ("retcode", ctypes.c_int)]


CONV = ctypes.CFUNCTYPE(
    ctypes.c_int,
    ctypes.c_int,
    ctypes.POINTER(ctypes.POINTER(PamMessage)),
    ctypes.POINTER(ctypes.POINTER(PamResponse)),
    ctypes.c_void_p,
)


class PamConv(ctypes.Structure):
    _fields_ = [("conv", CONV), ("appdata", ctypes.c_void_p)]


def _make_conversation(password):
    libc = ctypes.CDLL(None)
    libc.malloc.restype = ctypes.c_void_p
    libc.malloc.argtypes = [ctypes.c_size_t]

    @CONV
    def conv(count, messages, out_response, _app_data):
        for i in range(count):
            if messages[i].contents.msg_style != 1:  # 只回答“不回显的密码提示”
                return 1
        if count <= 0:
            return 1
        # PAM 用完后会对每个回答和回答数组本身调用 free()，
        # 因此它们都必须是用 malloc 分配的内存，不能用 Python 自己的内存
        arr = libc.malloc(ctypes.sizeof(PamResponse) * count)
        if not arr:
            return 1
        responses = ctypes.cast(arr, ctypes.POINTER(PamResponse))
        for i in range(count):
            buf = libc.malloc(len(password) + 1)
            ctypes.memmove(buf, password + b"\0", len(password) + 1)
            responses[i].resp = ctypes.cast(buf, ctypes.c_char_p)
            responses[i].retcode = 0
        ctypes.cast(out_response, ctypes.POINTER(ctypes.POINTER(PamResponse)))[0] = responses
        return 0

    return conv


def pam_verify(username, password):
    """用系统 PAM 校验密码，返回 True/False。"""
    try:
        libpam = ctypes.CDLL("libpam.so.0")
    except OSError:
        log.error("找不到 libpam.so.0，无法进行 PAM 校验")
        return False
    libpam.pam_start.restype = ctypes.c_int
    libpam.pam_authenticate.restype = ctypes.c_int
    libpam.pam_acct_mgmt.restype = ctypes.c_int
    libpam.pam_end.restype = ctypes.c_int
    secret = password.encode("utf-8", "surrogateescape")[:1024]
    for service in PAM_SERVICES:
        conv = _make_conversation(secret)
        handle = ctypes.c_void_p()
        user = username.encode("utf-8", "surrogateescape")
        svc = service.encode()
        pam_conv = PamConv(conv, None)
        if libpam.pam_start(svc, user, ctypes.byref(pam_conv), ctypes.byref(handle)) != 0:
            continue
        rc = libpam.pam_authenticate(handle, 0)
        if rc == 0:
            rc = libpam.pam_acct_mgmt(handle, 0)
        libpam.pam_end(handle, rc)
        return rc == 0
    log.error("没有可用的 PAM 服务配置（%s）", ", ".join(PAM_SERVICES))
    return False


# ---------- 备份同步（可选） ----------
# 管理员在页面上指定一个 NAS 上的文件夹后，定时把应用内的最新备份复制过去，
# 使备份在文件管理器里直接可见；应用或容器出问题也不影响已复制出去的备份。

APP_VAR = os.path.dirname(os.path.abspath(AUTH_DIR))
BACKUP_TARGET_FILE = os.path.join(APP_VAR, "conf", "backup-target")
BACKUP_SOURCE = os.path.join(APP_VAR, "backups", "last")
BACKUP_STATUS = os.path.join(AUTH_DIR, "backup-sync.status")
SYNC_INTERVAL = 60


def write_sync_status(**info):
    tmp = BACKUP_STATUS + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(info, f, ensure_ascii=False)
        os.replace(tmp, BACKUP_STATUS)
        os.chmod(BACKUP_STATUS, 0o644)
    except OSError:
        pass


def sync_backups_once():
    """把备份目录里的新文件复制到目标文件夹；返回 (目标目录, 新复制数量, 错误信息)。"""
    try:
        with open(BACKUP_TARGET_FILE, encoding="utf-8") as f:
            target = f.read().strip()
    except OSError:
        target = ""
    if not target:
        write_sync_status(target="", time=0, copied=0, error="")
        return
    if not os.path.isabs(target) or not os.path.isdir(target):
        write_sync_status(target=target, time=0, copied=0, error="目录不存在：%s" % target)
        return
    dest = os.path.join(target, "davinci-project-server")
    copied = 0
    error = ""
    try:
        os.makedirs(dest, exist_ok=True)
        st = os.stat(target)
        try:
            os.chown(dest, st.st_uid, st.st_gid)
        except OSError:
            pass
        for name in sorted(os.listdir(BACKUP_SOURCE)):
            src = os.path.join(BACKUP_SOURCE, name)
            if not name.endswith(".sql.gz") or not os.path.isfile(src) or os.path.islink(src):
                continue
            dst = os.path.join(dest, name)
            if os.path.exists(dst):
                a, b = os.stat(src), os.stat(dst)
                if a.st_size == b.st_size and int(a.st_mtime) == int(b.st_mtime):
                    continue
            import shutil
            shutil.copy2(src, dst)
            try:
                os.chown(dst, st.st_uid, st.st_gid)
            except OSError:
                pass
            copied += 1
    except OSError as exc:
        error = str(exc)
    write_sync_status(target=target, time=int(time.time()), copied=copied, error=error)
    log.info("备份同步：复制 %d 个文件到 %s%s", copied, target, "（错误：%s）" % error if error else "")


def sync_loop():
    while True:
        try:
            sync_backups_once()
        except Exception:  # noqa: BLE001
            log.exception("备份同步出错")
        time.sleep(SYNC_INTERVAL)


# ---------- 服务 ----------


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(10)
        data = b""
        while len(data) < MAX_REQUEST:
            chunk = self.request.recv(MAX_REQUEST - len(data))
            if not chunk:
                break
            data += chunk
        try:
            reply = self.dispatch(data)
        except Exception:  # noqa: BLE001
            log.exception("处理请求时出错")
            reply = b"ERR\n"
        self.request.sendall(reply)
        self.request.shutdown(socket.SHUT_WR)

    def dispatch(self, data):
        parts = data.split(b"\n", 2)
        op = parts[0].decode("utf-8", "replace").strip()
        if op == "ping":
            return b"PONG\n"
        if op == "list":
            return "".join(u + "\n" for u in regular_users()).encode("utf-8")
        if op == "verify" and len(parts) == 3:
            user = parts[1].decode("utf-8", "surrogateescape")
            password = parts[2].decode("utf-8", "surrogateescape")
            if not user or user not in regular_users():
                time.sleep(FAIL_DELAY)
                return b"NO\n"
            if pam_verify(user, password):
                log.info("账号 %s 校验通过", user)
                return b"OK\n"
            time.sleep(FAIL_DELAY)
            log.info("账号 %s 校验失败", user)
            return b"NO\n"
        return b"ERR\n"


class Server(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True


def main():
    logging.basicConfig(level=logging.INFO, format="dps-authd: %(message)s")
    os.makedirs(AUTH_DIR, exist_ok=True)
    try:
        if os.path.exists(SOCKET_PATH):
            os.unlink(SOCKET_PATH)
    except OSError as exc:
        log.error("无法清理旧 socket：%s", exc)
        sys.exit(1)
    server = Server(SOCKET_PATH, Handler)
    # socket 本身对所有用户开放读写，但所在目录只能经应用数据目录到达，
    # 容器通过挂载访问；宿主机上的其他用户进不来这个目录。
    os.chmod(SOCKET_PATH, 0o666)
    log.info("已启动，socket %s", SOCKET_PATH)
    threading.Thread(target=sync_loop, daemon=True).start()

    def stop(*_):
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    server.serve_forever()
    server.server_close()
    try:
        os.unlink(SOCKET_PATH)
    except OSError:
        pass


if __name__ == "__main__":
    main()
