#!/bin/bash
# 备份任务：每次运行时查询服务器上现有的全部用户数据库并逐个备份。
# 不使用固定的数据库列表，因为达芬奇的项目库会由用户随时新建、且名称可能含空格。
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
if [ -z "${DB_IP}" ]; then
    echo "[davinci-project-server backup] 错误：无法检测服务器局域网 IP"
    exit 1
fi
export POSTGRES_HOST="${DB_IP}"
export POSTGRES_USER=postgres
export POSTGRES_PASSWORD="${DB_PASSWORD:-}"
export PGPASSWORD="${DB_PASSWORD:-}"
RUN_DIR="${DAVINCI_RUN_DIR:-/run/davinci-run}"
touch "${RUN_DIR}/backup.running"
trap 'rm -f "${RUN_DIR}/backup.running"' EXIT

dbs=$(psql -h "${DB_IP}" -U postgres -d postgres -tAc \
    "select datname from pg_database where not datistemplate and datname <> 'postgres'" 2>/dev/null)
if [ -z "${dbs}" ]; then
    echo "[davinci-project-server backup] 当前没有可备份的项目库，跳过"
    exit 0
fi

ok=0
fail=0
while IFS= read -r db; do
    [ -n "${db}" ] || continue
    echo "[davinci-project-server backup] 正在备份项目库：${db}"
    if POSTGRES_DB="${db}" /backup.sh; then
        ok=$((ok + 1))
    else
        echo "[davinci-project-server backup] 备份失败：${db}"
        fail=$((fail + 1))
    fi
done <<< "${dbs}"

echo "[davinci-project-server backup] 完成：成功 ${ok} 个，失败 ${fail} 个"
[ "${fail}" -eq 0 ]
