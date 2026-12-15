#!/usr/bin/env python3
"""达芬奇项目服务器：管理页面后端。

通过飞牛统一网关对外提供页面与接口（监听 Unix Socket），使用飞牛自带的
Python 3.12 运行时（manifest 中声明 install_dep_apps=python312）。
数据库驱动 pg8000 随应用包一起分发（ui/vendor），安装时无需联网下载。
"""
import json
import mimetypes
import os
import re
import socket
import sys
import threading
import time
import traceback
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(BASE_DIR / "vendor"))

CONF_DIR = Path(os.environ.get("DAVINCI_CONF_DIR", "/run/davinci-conf"))
RUN_DIR = Path(os.environ.get("DAVINCI_RUN_DIR", "/run/davinci-run"))
BACKUP_DIR = Path(os.environ.get("DAVINCI_BACKUP_DIR", "/run/davinci-backups"))
SOCKET_PATH = os.environ.get("DAVINCI_SOCKET", str(BASE_DIR.parent / "app.sock"))
PREFIX = os.environ.get("DAVINCI_PREFIX", "/app/davinci-project-server")
# 本地调试时可设为 1：忽略网关用户头的缺失
DEV_NO_AUTH = os.environ.get("DAVINCI_DEV_NO_AUTH") == "1"

DB_PORT = 5432
DB_USER = "postgres"
APP_PREFIX = "/app/davinci-project-server"
NAME_RE = re.compile(r"^[A-Za-z0-9_\-\u4e00-\u9fa5][A-Za-z0-9_\-\u4e00-\u9fa5 ]{0,62}$")

_lock = threading.Lock()
_cached = {"password": None, "mtime": None}


def log(*args):
    print("[davinci-project-server ui]", *args, flush=True)


def read_password():
    """读取数据库密码；配置文件变化后自动重新读取。"""
    path = CONF_DIR / "env"
    try:
        mtime = path.stat().st_mtime
    except OSError:
        return None
    with _lock:
        if _cached["password"] is None or _cached["mtime"] != mtime:
            value = None
            for line in path.read_text(encoding="utf-8").splitlines():
                if line.startswith("DB_PASSWORD="):
                    value = line[len("DB_PASSWORD="):].strip()
            _cached["password"], _cached["mtime"] = value, mtime
        return _cached["password"]


def write_password(value):
    RUN_DIR.mkdir(parents=True, exist_ok=True)
    tmp = CONF_DIR / "env.tmp"
    tmp.write_text("DB_PASSWORD=%s\n" % value, encoding="utf-8")
    os.chmod(tmp, 0o600)
    # 页面服务在容器内以 root 运行，文件归属要交还给应用用户
    try:
        st = CONF_DIR.stat()
        os.chown(tmp, st.st_uid, st.st_gid)
    except OSError:
        pass
    os.replace(tmp, CONF_DIR / "env")


def db_host():
    try:
        return (RUN_DIR / "bind_ip").read_text().strip()
    except OSError:
        return None


def connect(database="postgres", timeout=5):
    import pg8000.dbapi

    host, password = db_host(), read_password()
    if not host or not password:
        raise RuntimeError("数据库尚未启动或配置缺失")
    return pg8000.dbapi.connect(
        host=host, port=DB_PORT, user=DB_USER, password=password,
        database=database, timeout=timeout, application_name="davinci-project-server-ui",
    )


def execute(cur, sql, params):
    # pg8000 不接受显式传入 None 作为参数列表
    if params is None:
        cur.execute(sql)
    else:
        cur.execute(sql, params)


def scalar(conn, sql, params=None):
    cur = conn.cursor()
    try:
        execute(cur, sql, params)
        row = cur.fetchone()
        return row[0] if row else None
    finally:
        cur.close()


def rows(conn, sql, params=None):
    cur = conn.cursor()
    try:
        execute(cur, sql, params)
        cols = [d[0] for d in cur.description]
        return [dict(zip(cols, r)) for r in cur.fetchall()]
    finally:
        cur.close()


class ApiError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status, self.message = status, message


INITIALIZING_MESSAGE = "数据库刚刚启动，正在创建权限表，通常一分钟内完成，页面会自动刷新。"


def require_admin(user):
    if not user["isAdmin"]:
        raise ApiError(403, "此操作需要飞牛管理员权限")



def quote_ident(name):
    """标识符加引号（PostgreSQL 标准规则：双引号翻倍）。"""
    return '"' + name.replace('"', '""') + '"'


def quote_literal(value):
    """字符串字面量加引号（PostgreSQL 标准规则：单引号翻倍）。"""
    return "'" + value.replace("'", "''") + "'"


def human_size(n):
    if n is None:
        return None
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return "%s %s" % (round(n, 1) if unit != "B" else int(n), unit)
        n /= 1024.0


# ---------- 接口实现 ----------

def api_status(user):
    info = {
        "online": False,
        "address": db_host(),
        "port": DB_PORT,
        "username": DB_USER,
        "password_set": bool(read_password()),
    }
    if not info["address"]:
        info["error"] = "数据库尚未启动（未找到监听地址）"
        return info
    try:
        conn = connect()
    except Exception as exc:  # noqa: BLE001
        info["error"] = "无法连接数据库：%s" % exc
        return info
    try:
        info["online"] = True
        info["version"] = scalar(conn, "show server_version")
        started = scalar(conn, "select pg_postmaster_start_time()")
        info["uptime_seconds"] = int(time.time() - started.timestamp()) if started else None
        info["max_connections"] = int(scalar(conn, "show max_connections"))
        info["connections"] = int(scalar(
            conn, "select count(*) from pg_stat_activity where backend_type = 'client backend'"))
        info["databases"] = rows(conn, (
            "select d.datname as name, pg_database_size(d.datname) as size, "
            "(select count(*) from pg_stat_activity a where a.datname = d.datname "
            " and a.backend_type = 'client backend') as connections "
            "from pg_database d where not d.datistemplate and d.datname <> 'postgres' "
            "order by d.datname"))
        info["total_size"] = sum(d["size"] for d in info["databases"])
    finally:
        conn.close()
    return info


def project_summary(name):
    """连接项目库读取项目数和最近修改时间；库未被达芬奇初始化时返回 None。"""
    conn = connect(name, timeout=3)
    try:
        if not scalar(conn, "select to_regclass('public.\"SM_Project\"') is not null"):
            return None
        count = scalar(conn, 'select count(*) from "SM_Project"')
        latest = scalar(conn, 'select max("LastModTimeInSecs") from "SM_Project"')
        return {"projects": int(count), "last_modified": int(latest) if latest else None}
    finally:
        conn.close()


def api_databases(user):
    info = api_status(user)
    if not info.get("online"):
        raise ApiError(503, info.get("error", "数据库不可用"))
    conn = connect()
    try:
        acl = {r["name"]: r for r in rows(conn, (
            "select l.name, l.everyone, "
            "coalesce((select array_agg(m.usr order by m.usr) from dps_library_member m where m.lib = l.name), '{}') as members "
            "from dps_library l"))}
    finally:
        conn.close()
    for db in info["databases"]:
        try:
            db.update(project_summary(db["name"]) or {})
        except Exception:  # noqa: BLE001
            pass
        db["address"] = info["address"]
        a = acl.get(db["name"])
        db["everyone"] = a["everyone"] if a else True
        db["members"] = list(a["members"]) if a else []
    return {"address": info["address"], "port": DB_PORT, "databases": info["databases"]}


def database_exists(name):
    conn = connect()
    try:
        return bool(scalar(conn, "select 1 from pg_database where datname = %s", (name,)))
    finally:
        conn.close()



def wait_database_state(name, should_exist, attempts=12, delay=0.5):
    """等待项目库出现/消失，返回最终是否达到期望状态。"""
    for _ in range(attempts):
        try:
            if database_exists(name) == should_exist:
                return True
        except Exception:  # noqa: BLE001
            pass
        time.sleep(delay)
    return False

def run_statement(sql, params=None):
    """在独立连接上执行语句。

    pg8000 在执行 CREATE/DROP DATABASE 这类语句后可能无法正确读取响应而报网络错误，
    因此这里不把驱动异常直接当作失败，由调用方通过查询系统表核实真实结果。
    """
    conn = connect()
    conn.autocommit = True
    error = None
    try:
        cur = conn.cursor()
        try:
            execute(cur, sql, params)
        finally:
            try:
                cur.close()
            except Exception:  # noqa: BLE001
                pass
    except Exception as exc:  # noqa: BLE001
        error = exc
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass
    return error


def api_create_database(user, body):
    require_admin(user)
    name = (body or {}).get("name", "").strip()
    if not NAME_RE.match(name):
        raise ApiError(400, "项目库名称只能包含中英文、数字、空格、下划线和连字符，且以字母、数字或中文开头")
    if database_exists(name):
        raise ApiError(409, "已存在同名项目库")
    conn = connect()
    try:
        grp = scalar(conn, "select dps_ensure_library(%s)", (name,))
        # 登记信息与管理角色必须先提交，后续连接才能看到
        conn.commit()
    finally:
        conn.close()
    error = run_statement("create database " + quote_ident(name) + " owner " + quote_ident(grp))
    # 驱动可能早于数据库完成创建就报错，这里短暂等待并反复核实实际结果
    if not wait_database_state(name, True):
        raise ApiError(500, "创建项目库失败：%s" % (error or "未知错误"))
    return {"ok": True, "name": name}


def api_drop_database(user, name):
    require_admin(user)
    if not database_exists(name):
        raise ApiError(404, "项目库不存在")
    # 先断开所有正在使用该项目库的连接，否则无法删除
    run_statement("select pg_terminate_backend(pid) from pg_stat_activity where datname = %s", (name,))
    error = run_statement("drop database " + quote_ident(name))
    if not wait_database_state(name, False):
        raise ApiError(500, "删除项目库失败：%s" % (error or "未知错误"))
    try:
        conn = connect()
        conn.autocommit = True
        cur = conn.cursor()
        cur.execute("select dps_reconcile(ARRAY(select name from dps_user_acl))")
        cur.close()
        conn.close()
    except Exception:  # noqa: BLE001
        pass  # 后台同步循环也会完成清理
    return {"ok": True, "name": name}


def api_projects(user, name):
    conn = connect(name, timeout=5)
    try:
        if not scalar(conn, "select to_regclass('public.\"SM_Project\"') is not null"):
            raise ApiError(404, "该项目库还没有被达芬奇初始化，请在达芬奇中打开一次")
        projects = rows(conn, (
            'select "SM_Project_id" as id, "ProjectName" as name, '
            '"LastModTimeInSecs" as modified, '
            '"IsCollaborationEnabled" as collaboration, "IsLiveCollaborationEnabled" as live '
            'from "SM_Project" order by "LastModTimeInSecs" desc nulls last'))
        # 一次性读取时间线再按项目归类（驱动对数组参数支持不稳定，不使用 = any(%s)）
        timelines = {}
        for t in rows(conn, (
                'select "SM_Project_id" as pid, "Name" as name, "ModTimeInSecs" as modified '
                'from "Sm2Timeline" order by "ModTimeInSecs" desc nulls last')):
            timelines.setdefault(str(t["pid"]), []).append(t)
        for p in projects:
            p["timelines"] = timelines.get(str(p["id"]), [])
            del p["id"]
        return {"name": name, "projects": projects}
    finally:
        conn.close()


def list_backups():
    """列出备份文件：以 last 目录为准，并标注它在日/周/月保留中的状态。"""
    last_dir = BACKUP_DIR / "last"
    items = []
    try:
        entries = sorted(last_dir.iterdir(), key=lambda p: p.stat().st_mtime, reverse=True)
    except OSError:
        entries = []  # 还没有自动备份过：继续检查用户放进备份目录根部的文件
    for path in entries:
        if not path.is_file() or path.is_symlink() or not path.name.endswith(".sql.gz"):
            continue
        st = path.stat()
        stem = path.name[:-len(".sql.gz")]
        m = re.match(r"^(.*)-(\d{8}-\d{6})$", stem)
        items.append({
            "file": path.name,
            "database": m.group(1) if m else stem,
            "time": int(st.st_mtime),
            "size": st.st_size,
        })
    # 用户放进备份目录根部的文件（例如从别处拷来的备份），也可以用来恢复
    try:
        root_entries = sorted(p for p in BACKUP_DIR.iterdir() if p.is_file() and not p.is_symlink())
    except OSError:
        root_entries = []
    for path in root_entries:
        if not (path.name.endswith(".sql.gz") or path.name.endswith(".sql")):
            continue
        st = path.stat()
        items.append({"file": path.name, "database": "", "time": int(st.st_mtime), "size": st.st_size, "external": True})
    return items


def api_backups(user):
    return {"backups": list_backups(), "running": (RUN_DIR / "backup.running").exists(),
            "pending": (RUN_DIR / "backup.request").exists(),
            "restore": restore_status(), "backup_dir": backup_dir_info()}


def restore_status():
    """最近一次恢复任务的状态；有请求在排队时视为进行中。"""
    info = {"state": "idle", "message": "", "time": 0}
    try:
        data = json.loads((RUN_DIR / "restore.status").read_text(encoding="utf-8"))
        if isinstance(data, dict):
            info.update({k: data.get(k, info[k]) for k in ("state", "message", "time")})
    except (OSError, ValueError):
        pass
    if (RUN_DIR / "restore.request").exists() or (RUN_DIR / "restore.lock").exists():
        info["state"] = "running"
        if not info.get("message"):
            info["message"] = "恢复任务排队中…"
    return info


# ---------- 备份同步到指定文件夹 ----------
# 页面服务以应用专用账号运行。管理员在飞牛里把某个文件夹授权给本应用后，
# 这里就能把最新备份复制过去；没有授权的文件夹在系统层面就不可写。

STORAGE_VOL = os.environ.get("DAVINCI_STORAGE_VOL", "/vol1").rstrip("/")
SYNC_STATUS = RUN_DIR / "backup-sync.json"
SYNC_INTERVAL = 60


def read_sync_target():
    try:
        return (CONF_DIR / "backup-target").read_text(encoding="utf-8").strip()
    except OSError:
        return ""


def write_sync_status(state, target, **extra):
    info = {"state": state, "target": target, "time": int(time.time())}
    info.update(extra)
    RUN_DIR.mkdir(parents=True, exist_ok=True)
    tmp = SYNC_STATUS.with_suffix(".tmp")
    tmp.write_text(json.dumps(info, ensure_ascii=False), encoding="utf-8")
    os.replace(str(tmp), str(SYNC_STATUS))


def read_sync_status():
    try:
        d = json.loads(SYNC_STATUS.read_text(encoding="utf-8"))
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def check_sync_path(path):
    """只接受与应用在同一个存储空间下的某个文件夹（不能是存储空间根目录）。"""
    path = path.strip().rstrip("/")
    parts = [p for p in path.split("/") if p != ""]
    if not re.match(r"^/vol[0-9]+/.+", path) or any(p in (".", "..") for p in parts):
        raise ApiError(400, "请填写存储空间下某个文件夹的完整路径，例如 /vol1/1000/达芬奇备份")
    if any(ord(ch) < 32 for ch in path) or '"' in path or "\\" in path:
        raise ApiError(400, "路径里有不能使用的字符")
    if not path.startswith(STORAGE_VOL + "/"):
        raise ApiError(400, "只能选择与应用安装在同一存储空间（%s）下的文件夹" % STORAGE_VOL)
    return path


def sync_backups_once():
    """把最新的备份复制到管理员指定的文件夹；结果写入状态文件供页面显示。"""
    import shutil
    target = read_sync_target()
    if not target:
        write_sync_status("idle", "", files=0, error="")
        return
    try:
        target = check_sync_path(target)
    except ApiError as exc:
        write_sync_status("error", target, files=0, error=exc.message)
        return
    if not os.path.isdir(target) or not os.access(target, os.R_OK | os.W_OK | os.X_OK):
        write_sync_status("unauthorized", target, files=0, error="")
        return
    dest = os.path.join(target, "davinci-project-server")
    copied, error, files = 0, "", 0
    try:
        os.makedirs(dest, exist_ok=True)
        if not os.access(dest, os.R_OK | os.W_OK | os.X_OK):
            raise OSError("目标文件夹不可写")
        for name in sorted(os.listdir(BACKUP_DIR / "last")):
            src = BACKUP_DIR / "last" / name
            dst = os.path.join(dest, name)
            if not name.endswith(".sql.gz") or not src.is_file() or src.is_symlink():
                continue
            files += 1
            try:
                if os.path.exists(dst):
                    a, b = src.stat(), os.stat(dst)
                    if a.st_size == b.st_size and int(a.st_mtime) == int(b.st_mtime):
                        continue
                tmp = dst + ".part"
                shutil.copyfile(str(src), tmp)
                shutil.copystat(str(src), tmp)
                os.chmod(tmp, 0o644)   # 让文件夹的所有者也能在文件管理器里读取、下载
                os.replace(tmp, dst)
                copied += 1
            except OSError as exc:
                error = "%s：%s" % (name, exc.strerror or exc)
    except OSError as exc:
        error = exc.strerror or str(exc)
    write_sync_status("error" if error else "ok", target, files=files, copied=copied, error=error)
    if copied or error:
        log("backup sync:", copied, "copied to", target, ("error: " + error) if error else "")


def sync_loop():
    time.sleep(10)
    while True:
        try:
            sync_backups_once()
        except Exception:  # noqa: BLE001
            log("error:", traceback.format_exc())
        time.sleep(SYNC_INTERVAL)


def backup_dir_info():
    d = read_sync_status()
    return {"target": read_sync_target(), "state": d.get("state", "idle"), "files": d.get("files", 0),
            "copied": d.get("copied", 0), "last_sync": d.get("time", 0), "error": d.get("error", "")}


def api_set_backup_dir(user, body):
    require_admin(user)
    raw = (body or {}).get("path") or ""
    path = check_sync_path(raw) if raw.strip() else ""   # 留空表示关闭同步
    tmp = CONF_DIR / "backup-target.tmp"
    tmp.write_text(path + "\n", encoding="utf-8")
    os.replace(str(tmp), str(CONF_DIR / "backup-target"))
    log("backup sync target set to", path, "by", user.get("username"))
    sync_backups_once()
    return backup_dir_info()


def api_restore(user, body):
    """发起恢复：mode = replace（覆盖已有项目库）或 new（恢复为新项目库）。"""
    require_admin(user)
    body = body or {}
    database = (body.get("database") or "").strip()
    mode = body.get("mode")
    filename = body.get("file") or ""
    if not NAME_RE.match(database):
        raise ApiError(400, "项目库名称只能包含中英文、数字、空格、下划线和连字符")
    if mode not in ("replace", "new"):
        raise ApiError(400, "恢复方式不正确")
    if (RUN_DIR / "restore.request").exists() or (RUN_DIR / "restore.lock").exists():
        raise ApiError(409, "已有恢复任务在进行")
    if (RUN_DIR / "backup.running").exists():
        raise ApiError(409, "备份正在进行，请稍后再恢复")
    # 备份文件要么在备份目录根部，要么在 last 目录；不接受其他路径
    if "/" in filename or "\\" in filename or ".." in filename:
        raise ApiError(400, "备份文件名不合法")
    rel = filename if (BACKUP_DIR / filename).is_file() else "last/" + filename
    send_backup(rel)  # 不存在时返回 404
    exists = database_exists(database)
    if mode == "new" and exists:
        raise ApiError(409, "已存在同名项目库")
    if mode == "replace" and not exists:
        raise ApiError(404, "要覆盖的项目库不存在")
    RUN_DIR.mkdir(parents=True, exist_ok=True)
    (RUN_DIR / "restore.status").write_text(
        json.dumps({"state": "running", "message": "恢复任务排队中…", "time": int(time.time())}), encoding="utf-8")
    (RUN_DIR / "restore.request").write_text(json.dumps(
        {"database": database, "file": filename, "mode": mode}, ensure_ascii=False), encoding="utf-8")
    log("restore requested:", mode, database, filename, "by", user.get("username"))
    return {"ok": True}


def api_backup_now(user):
    require_admin(user)
    if (RUN_DIR / "backup.running").exists() or (RUN_DIR / "backup.request").exists():
        raise ApiError(409, "已有备份正在进行")
    RUN_DIR.mkdir(parents=True, exist_ok=True)
    (RUN_DIR / "backup.request").write_text(str(int(time.time())))
    return {"ok": True}


def send_backup(path):
    rel = urllib.parse.unquote(path)
    if ".." in rel.split("/") or rel.startswith("/"):
        raise ApiError(400, "非法路径")
    base = BACKUP_DIR.resolve()
    target = (base / rel).resolve()
    if base not in target.parents or not target.is_file():
        raise ApiError(404, "备份文件不存在")
    return target


def api_change_password(user, body):
    require_admin(user)
    password = (body or {}).get("password", "")
    if not (6 <= len(password) <= 64) or not re.match(r"^[A-Za-z0-9._@#%^!&*+=~?:;/|-]+$", password):
        raise ApiError(400, "密码需为 6 到 64 位，只能包含字母、数字及 . _ @ # % ^ ! & * + = ~ ? : ; / | -")
    import pg8000.dbapi

    conn = connect()
    try:
        conn.autocommit = True
        cur = conn.cursor()
        cur.execute("alter user postgres password " + quote_literal(password))
        cur.close()
    finally:
        conn.close()
    write_password(password)
    log("database password changed by", user.get("username"))
    return {"ok": True}


# ---------- 达芬奇账号 ----------

def account_names():
    conn = connect()
    try:
        return [r["name"] for r in rows(conn, "select name from dps_user_acl order by name")]
    finally:
        conn.close()


def check_account_name(name):
    if not NAME_RE.match(name):
        raise ApiError(400, "账号名称只能包含中英文、数字、空格、下划线和连字符，且以字母、数字或中文开头")
    if len(name.encode("utf-8")) > 63:
        raise ApiError(400, "账号名称过长（中文占 3 个字符位）")
    if name.lower() == "postgres" or name.lower().startswith("dps_"):
        raise ApiError(400, "该名称是系统保留名称")


def check_password(password):
    # SCRAM-SHA-256 要求密码不超过 72 字节
    if not isinstance(password, str) or len(password) < 6:
        raise ApiError(400, "密码至少 6 位")
    if len(password) > 72 or len(password.encode("utf-8")) > 72:
        raise ApiError(400, "密码过长（最多 72 个字符，中文占 3 个字符位）")


def api_users(user):
    info = api_status(user)
    if not info.get("online"):
        raise ApiError(503, info.get("error", "数据库不可用"))
    conn = connect()
    try:
        sessions = {}
        for r in rows(conn, "select usename, count(*) as n from pg_stat_activity "
                            "where backend_type = 'client backend' and usename is not null group by usename"):
            sessions[r["usename"]] = int(r["n"])
        accounts = rows(conn, (
            "select a.name, a.blocked, (r.oid is not null) as ready, "
            "(r.rolpassword is not null) as has_password "
            "from dps_user_acl a left join pg_authid r on r.rolname = a.name order by a.name"))
    finally:
        conn.close()
    return {
        "users": [{"name": a["name"], "blocked": bool(a["blocked"]), "ready": bool(a["ready"]),
                   "has_password": bool(a["has_password"]), "connections": sessions.get(a["name"], 0)}
                  for a in accounts],
        "admin_connections": sessions.get(DB_USER, 0),
    }


def api_set_account_password(user, body):
    """新建账号或为已有账号重设密码。管理员可以操作任何账号；
    普通飞牛用户只能操作与自己飞牛用户名同名的账号（自助开通）。"""
    body = body or {}
    name = (body.get("name") or "").strip()
    password = body.get("password")
    check_account_name(name)
    check_password(password)
    is_self = name == user.get("username")
    if not is_self:
        require_admin(user)
    exists = name in account_names()
    if body.get("create") and exists:
        raise ApiError(409, "账号已存在：%s" % name)
    conn = connect()
    try:
        cur = conn.cursor()
        execute(cur, "select dps_set_account(%s, %s)", (name, password))
        cur.close()
        conn.commit()
    finally:
        conn.close()
    request_sync()
    log(("password reset" if exists else "account created") + ":", name, "by", user.get("username"))
    return {"ok": True, "name": name, "created": not exists}


def api_delete_account(user, name):
    require_admin(user)
    if name not in account_names():
        raise ApiError(404, "账号不存在")
    run_statement("select dps_delete_account(%s)", (name,))
    request_sync()
    log("account deleted:", name, "by", user.get("username"))
    return {"ok": True, "name": name}


def request_sync():
    RUN_DIR.mkdir(parents=True, exist_ok=True)
    (RUN_DIR / "users.sync.request").write_text(str(int(time.time())))


def api_set_library_acl(user, name, body):
    require_admin(user)
    body = body or {}
    everyone = bool(body.get("everyone", True))
    members = [m for m in body.get("members", []) if isinstance(m, str)]
    known = set(account_names())
    unknown = [m for m in members if m not in known]
    if unknown:
        raise ApiError(400, "账号不存在：%s" % "、".join(unknown))
    conn = connect()
    try:
        cur = conn.cursor()
        execute(cur, "select dps_set_library_acl(%s, %s, %s)", (name, everyone, "\n".join(members)))
        cur.close()
        conn.commit()
    finally:
        conn.close()
    request_sync()
    return {"ok": True, "name": name, "everyone": everyone, "members": members}


def api_set_user_blocked(user, body):
    require_admin(user)
    name = (body or {}).get("name", "")
    if name not in account_names():
        raise ApiError(404, "账号不存在")
    blocked = bool((body or {}).get("blocked", True))
    conn = connect()
    try:
        cur = conn.cursor()
        execute(cur, "update dps_user_acl set blocked = %s where name = %s", (blocked, name))
        cur.close()
        conn.commit()
    finally:
        conn.close()
    # 立即应用：对账并把被停用账号的现有连接断开
    try:
        run_statement("select dps_reconcile(array(select name from dps_user_acl))")
        if blocked:
            run_statement("select pg_terminate_backend(pid) from pg_stat_activity where usename = %s", (name,))
    except Exception:  # noqa: BLE001
        pass
    log(("account blocked" if blocked else "account unblocked"), name, "by", user.get("username"))
    return {"ok": True, "name": name, "blocked": blocked}
# ---------- HTTP 服务 ----------

class Handler(BaseHTTPRequestHandler):
    server_version = "davinci-project-server"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # 静默逐请求日志
        pass

    def user(self):
        """身份只信任飞牛网关注入的请求头，不信任客户端传来的用户 ID。"""
        if DEV_NO_AUTH:
            return {"username": "dev", "isAdmin": True}
        return {
            "username": self.headers.get("X-Trim-Username", ""),
            "uid": self.headers.get("X-Trim-Userid", ""),
            "isAdmin": self.headers.get("X-Trim-Isadmin", "").lower() == "true",
        }

    def send_bytes(self, status, data, content_type, extra=None):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(data)

    def send_json(self, status, payload):
        self.send_bytes(status, json.dumps(payload, ensure_ascii=False, default=str).encode("utf-8"),
                        "application/json; charset=utf-8")

    def send_file(self, path):
        data = path.read_bytes()
        ctype = mimetypes.guess_type(path.name)[0] or "application/octet-stream"
        self.send_bytes(200, data, ctype)

    def serve_static(self, rel):
        target = (BASE_DIR / rel).resolve()
        if BASE_DIR not in target.parents or not target.is_file():
            self.send_json(404, {"error": "not found"})
        else:
            self.send_file(target)

    def route(self, method, path, query, body):
        user = self.user()
        parts = [p for p in path.split("/") if p]
        api = parts[:1] == ["api"]
        if not api:
            if method == "GET":
                self.serve_static(path.lstrip("/") or "index.html")
            else:
                self.send_json(405, {"error": "method not allowed"})
            return
        rest = parts[1:]
        if rest == ["me"]:
            return self.send_json(200, user)
        if not user["username"] and not DEV_NO_AUTH:
            return self.send_json(401, {"error": "未登录"})
        if rest == ["status"] and method == "GET":
            return self.send_json(200, api_status(user))
        if rest == ["databases"] and method == "GET":
            return self.send_json(200, api_databases(user))
        if rest == ["databases"] and method == "POST":
            return self.send_json(200, api_create_database(user, body))
        if len(rest) == 3 and rest[0] == "databases" and rest[2] == "projects" and method == "GET":
            return self.send_json(200, api_projects(user, urllib.parse.unquote(rest[1])))
        if len(rest) == 2 and rest[0] == "databases" and method == "DELETE":
            return self.send_json(200, api_drop_database(user, urllib.parse.unquote(rest[1])))
        if rest == ["backups"] and method == "GET":
            return self.send_json(200, api_backups(user))
        if rest == ["backups"] and method == "POST":
            return self.send_json(200, api_backup_now(user))
        if rest == ["restore"] and method == "POST":
            return self.send_json(200, api_restore(user, body))
        if rest == ["restore", "status"] and method == "GET":
            return self.send_json(200, restore_status())
        if rest == ["backup", "dir"] and method == "POST":
            return self.send_json(200, api_set_backup_dir(user, body))
        if len(rest) == 2 and rest[0] == "backup" and rest[1] == "download" and method == "GET":
            target = send_backup(query.get("path", [""])[0])
            return self.send_bytes(200, target.read_bytes(), "application/gzip",
                                   {"Content-Disposition": "attachment; filename=\"%s\"" % target.name})
        if rest == ["password"] and method == "POST":
            return self.send_json(200, api_change_password(user, body))
        if rest == ["users"] and method == "GET":
            return self.send_json(200, api_users(user))
        if rest == ["users", "password"] and method == "POST":
            return self.send_json(200, api_set_account_password(user, body))
        if len(rest) == 2 and rest[0] == "users" and method == "DELETE":
            return self.send_json(200, api_delete_account(user, urllib.parse.unquote(rest[1])))
        if len(rest) == 3 and rest[0] == "databases" and rest[2] == "acl" and method == "POST":
            return self.send_json(200, api_set_library_acl(user, urllib.parse.unquote(rest[1]), body))
        if rest == ["users", "block"] and method == "POST":
            return self.send_json(200, api_set_user_blocked(user, body))
        self.send_json(404, {"error": "not found"})

    def handle_request(self, method):
        try:
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path
            if path == PREFIX or path.startswith(PREFIX + "/"):
                path = path[len(PREFIX):]
            elif path.startswith(APP_PREFIX):
                path = path[len(APP_PREFIX):]
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length <= 1_000_000 else b""
            body = json.loads(raw) if raw else None
            self.route(method, path, urllib.parse.parse_qs(parsed.query), body)
        except ApiError as exc:
            self.send_json(exc.status, {"error": exc.message})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:  # noqa: BLE001
            text = str(exc)
            if 'relation "dps_' in text and "does not exist" in text:
                # 全新安装后的头几十秒内权限表还没建好（后台任务正在创建），不是故障
                self.send_json(503, {"error": INITIALIZING_MESSAGE, "initializing": True})
                return
            log("error:", traceback.format_exc())
            try:
                self.send_json(500, {"error": "服务器内部错误：%s" % exc})
            except OSError:
                pass

    def do_GET(self):
        self.handle_request("GET")

    def do_POST(self):
        self.handle_request("POST")

    def do_DELETE(self):
        self.handle_request("DELETE")


if __name__ == "__main__":
    import signal

    mimetypes.add_type("text/javascript", ".js")
    RUN_DIR.mkdir(parents=True, exist_ok=True)

    def _exit(*_):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, _exit)
    # ThreadingHTTPServer 改为监听 Unix Socket
    class Server(ThreadingHTTPServer):
        address_family = getattr(socket, "AF_UNIX", socket.AF_INET)
        daemon_threads = True

        def server_bind(self):
            try:
                os.unlink(self.server_address)
            except OSError:
                pass
            self.socket.bind(self.server_address)
            os.chmod(self.server_address, 0o666)
            self.server_name, self.server_port = "fnos-gateway", 0

    # 本机调试：设置 DAVINCI_TCP_PORT 时监听 127.0.0.1 的 TCP 端口而不是 Unix Socket
    tcp_port = os.environ.get("DAVINCI_TCP_PORT")
    if tcp_port:
        httpd = ThreadingHTTPServer(("127.0.0.1", int(tcp_port)), Handler)
        httpd.daemon_threads = True
    else:
        httpd = Server(SOCKET_PATH, Handler)
    log("listening on", ("127.0.0.1:" + tcp_port) if tcp_port else SOCKET_PATH)
    threading.Thread(target=sync_loop, daemon=True).start()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        if not tcp_port:
            try:
                os.unlink(SOCKET_PATH)
            except OSError:
                pass