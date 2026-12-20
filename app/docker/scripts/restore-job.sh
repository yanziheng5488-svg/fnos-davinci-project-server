#!/bin/bash
# 恢复任务：把一个备份文件恢复为项目库。
# 由管理页面发起（请求文件 restore.request），在备份容器里执行。
#
# 做法（先验证后替换，原项目库在任何一步出错时都保持不动）：
#   1. 新建一个临时项目库，把备份文件导入进去；导入出错则删除临时库并报错
#   2. 恢复到已有项目库：断开该库的连接 -> 把原库改名 -> 临时库改成原库名 -> 删除改名后的原库
#      恢复为新项目库：直接把临时库改名为新库名
#   3. 把结果写入 restore.status 供页面显示
set -u

. /run/davinci-app/net.sh
CONF_DIR="${DAVINCI_CONF_DIR:-/run/davinci-conf}"
if [ -f "${CONF_DIR}/env" ]; then
    # shellcheck disable=SC1091
    . "${CONF_DIR}/env"
fi
# 数据库地址由数据库容器写入共享目录（它使用 host 网络，负责探测 NAS 的局域网地址）；
# 本容器在 bridge 网络里，自己探测到的只是容器地址，不能使用
DB_IP="${DB_BIND_IP:-$(cat "${DAVINCI_RUN_DIR:-/run/davinci-run}/bind_ip" 2>/dev/null)}"
export PGPASSWORD="${DB_PASSWORD:-}"   # 连接数据库需要密码（与备份任务相同）
RUN_DIR="${DAVINCI_RUN_DIR:-/run/davinci-run}"
REQ="${RUN_DIR}/restore.request"
STATUS="${RUN_DIR}/restore.status"
BACKUPS="${BACKUP_DIR:-/backups}"
TMP_DB="dps_restore_tmp"
OLD_DB="dps_restore_old"

log() { echo "[davinci-project-server restore] $*"; }

json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
set_status() {  # $1=state(running/ok/error) $2=message
    printf '{"state":"%s","message":"%s","time":%s}\n' "$1" "$(json_escape "$2")" "$(date +%s)" > "${STATUS}.tmp"
    mv -f "${STATUS}.tmp" "${STATUS}"
    # 本任务以 root 运行，而管理页面以应用专用账号运行，并且要改写这个文件：
    # 必须放开权限，否则第二次恢复会因“权限不足”而失败
    chmod 666 "${STATUS}" 2>/dev/null
}
field() {  # $1=字段名；请求是页面后端写出的单行 JSON，值里不含引号
    local k="$1"
    sed -n "s/.*\"${k}\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$REQ" | head -1
}

psql_admin() { psql -h "${DB_IP}" -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt "$@"; }
drop_db() {  # 先断开连接再删除
    psql_admin -c "select pg_terminate_backend(pid) from pg_stat_activity where datname = '$1' and pid <> pg_backend_pid()" >/dev/null 2>&1
    psql_admin -c "drop database if exists \"$1\"" >/dev/null 2>&1
}

[ -f "${REQ}" ] || exit 0
DATABASE="$(field database)"
FILE="$(field file)"
MODE="$(field mode)"
rm -f "${REQ}"

# 严格的名称规则（中英文、数字、空格、下划线、连字符）由页面后端检查过。
# 这里只做与字符编码无关的安全检查：名称不能包含引号、反斜杠、控制字符，
# 也不能与系统库冲突，因为名称会拼进 SQL 语句。
if [ -z "${DATABASE}" ] || [ "${#DATABASE}" -gt 63 ]; then
    set_status error "项目库名称不合法"
    exit 1
fi
case "${DATABASE}" in
    *'"'*|*'\'*|pg_*|template*|postgres)
        set_status error "项目库名称不合法"
        exit 1 ;;
esac
if printf '%s' "${DATABASE}" | LC_ALL=C grep -q -P '[\x00-\x1f\x7f]'; then
    set_status error "项目库名称不合法"
    exit 1
fi
if [ -z "${FILE}" ] || [ -z "${MODE}" ] || { [ "${MODE}" != "replace" ] && [ "${MODE}" != "new" ]; }; then
    set_status error "恢复请求不完整"
    exit 1
fi
case "${FILE}" in
    /*|../*|*/../*|*/..) set_status error "备份文件路径不合法"; exit 1 ;;
esac
# 备份文件或者在备份目录根部（用户放入的），或者在 last 目录（本应用的自动备份）
SRC="${BACKUPS}/${FILE}"
[ -f "${SRC}" ] || SRC="${BACKUPS}/last/${FILE}"
if [ ! -f "${SRC}" ]; then
    set_status error "备份文件不存在：${FILE}"
    exit 1
fi

log "开始恢复：${FILE} -> ${DATABASE}（${MODE}）"
set_status running "正在导入备份，请稍候…"

EXISTS=$(psql_admin -c "select 1 from pg_database where datname = '${DATABASE}'" 2>/dev/null)
if [ "${MODE}" = "new" ] && [ -n "${EXISTS}" ]; then
    set_status error "已存在同名项目库：${DATABASE}"
    exit 1
fi
if [ "${MODE}" = "replace" ] && [ -z "${EXISTS}" ]; then
    set_status error "要覆盖的项目库不存在：${DATABASE}"
    exit 1
fi

# 临时库的属主：覆盖时沿用目标库属主；新建时使用该项目库的管理角色
OWNER="postgres"
[ "${MODE}" = "replace" ] && OWNER=$(psql_admin -c "select pg_get_userbyid(datdba) from pg_database where datname = '${DATABASE}'" 2>/dev/null)
[ "${MODE}" = "new" ] && OWNER=$(psql_admin -c "select dps_ensure_library('${DATABASE}')" 2>/dev/null)
[ -n "${OWNER}" ] || { set_status error "无法确定项目库属主"; exit 1; }

cleanup() {
    drop_db "${TMP_DB}"
    rm -f "${RUN_DIR}/restore.lock"
}
[ -f "${RUN_DIR}/restore.lock" ] && { set_status error "已有恢复任务在进行"; exit 1; }
touch "${RUN_DIR}/restore.lock"
trap cleanup EXIT

drop_db "${TMP_DB}"
psql_admin -c "create database \"${TMP_DB}\" owner \"${OWNER}\"" >/dev/null 2>&1 || { set_status error "无法创建临时项目库"; exit 1; }
psql_admin -c "revoke all on database \"${TMP_DB}\" from public; grant all on database \"${TMP_DB}\" to \"${OWNER}\"" >/dev/null 2>&1

set -o pipefail
case "${FILE}" in
    *.gz) gunzip -c "${SRC}" | psql -h "${DB_IP}" -U postgres -d "${TMP_DB}" -v ON_ERROR_STOP=1 -q 2>"${RUN_DIR}/restore.err" ;;
    *)    cat "${SRC}" | psql -h "${DB_IP}" -U postgres -d "${TMP_DB}" -v ON_ERROR_STOP=1 -q 2>"${RUN_DIR}/restore.err" ;;
esac
RC=$?
if [ "${RC}" -ne 0 ]; then
    REASON=$(grep -m1 "ERROR" "${RUN_DIR}/restore.err" | cut -c1-200)
    rm -f "${RUN_DIR}/restore.err"
    log "导入失败：${REASON}"
    set_status error "备份文件导入失败，原项目库未被改动。${REASON}"
    exit 1
fi
rm -f "${RUN_DIR}/restore.err"
set +o pipefail

if [ "${MODE}" = "replace" ]; then
    set_status running "导入完成，正在替换项目库…"
    drop_db "${OLD_DB}"
    psql_admin -c "select pg_terminate_backend(pid) from pg_stat_activity where datname = '${DATABASE}' and pid <> pg_backend_pid()" >/dev/null 2>&1
    sleep 1
    psql_admin -c "alter database \"${DATABASE}\" rename to \"${OLD_DB}\"" >/dev/null 2>&1 \
        || { set_status error "无法替换项目库（可能有达芬奇仍在连接），原项目库未被改动。"; exit 1; }
    psql_admin -c "alter database \"${TMP_DB}\" rename to \"${DATABASE}\"" >/dev/null 2>&1 \
        || { psql_admin -c "alter database \"${OLD_DB}\" rename to \"${DATABASE}\"" >/dev/null 2>&1
             set_status error "替换失败，已恢复为原项目库。"; exit 1; }
    drop_db "${OLD_DB}"
    # 让权限同步循环立即处理新库的访问规则
    touch "${RUN_DIR}/users.sync.request"
    log "完成：已覆盖项目库 ${DATABASE}"
    set_status ok "已把备份恢复到项目库「${DATABASE}」。达芬奇需要重新连接该库。"
else
    psql_admin -c "alter database \"${TMP_DB}\" rename to \"${DATABASE}\"" >/dev/null 2>&1 \
        || { set_status error "无法创建新项目库。"; exit 1; }
    rm -f "${RUN_DIR}/restore.lock"
    touch "${RUN_DIR}/users.sync.request"
    log "完成：已恢复为新项目库 ${DATABASE}"
    set_status ok "已恢复为新项目库「${DATABASE}」。"
fi
