#!/bin/bash
# 达芬奇项目服务器：数据库容器入口脚本
# 在容器启动时（而非创建时）解析配置，因此不依赖飞牛的安装时序。
#
# 做的事：
#   1. 从挂载的只读配置文件读取数据库密码（由 install_callback 生成）
#   2. 自动检测服务器局域网 IP（默认路由所在网卡）
#   3. 让 PostgreSQL 只监听该 IP 的 5432 端口
#      —— 飞牛系统自带的 PostgreSQL 只监听 127.0.0.1:5432，两者互不冲突
#   4. 交还给官方镜像的 docker-entrypoint.sh

set -eu

CONF_DIR="${DAVINCI_CONF_DIR:-/run/davinci-conf}"
RUN_DIR="${DAVINCI_RUN_DIR:-/run/davinci-run}"

log() { echo "[davinci-project-server db] $*"; }

# ---------- 读取配置 ----------
if [ -f "${CONF_DIR}/env" ]; then
    # shellcheck disable=SC1091
    . "${CONF_DIR}/env"
fi
if [ -z "${DB_PASSWORD:-}" ]; then
    log "错误：未找到数据库密码（${CONF_DIR}/env），请在应用设置中重新保存密码后重启应用"
    exit 1
fi
export POSTGRES_USER=postgres
export POSTGRES_PASSWORD="${DB_PASSWORD}"

# ---------- 检测局域网 IP ----------
# shellcheck disable=SC1091
. /run/davinci-app/net.sh
BIND_IP="${DB_BIND_IP:-$(detect_lan_ip)}"
if [ -z "${BIND_IP}" ]; then
    log "错误：无法检测服务器局域网 IP（默认路由所在网卡）"
    exit 1
fi
mkdir -p "${RUN_DIR}" 2>/dev/null || true
echo "${BIND_IP}" > "${RUN_DIR}/bind_ip" 2>/dev/null || true

log "数据库监听 ${BIND_IP}:5432（达芬奇「网络」页面填写的地址即 ${BIND_IP}）"
log "管理员账号 postgres（密码为安装时设置的数据库密码）"

# ---------- 首次启动的目录清理 ----------
# 数据库尚未初始化时（没有 PG_VERSION），数据目录必须是空的。
# 清理旧版本脚本在首次启动时误留下的文件，避免 initdb 因“目录非空”失败。
if [ ! -f "${PGDATA:-/var/lib/postgresql/data}/PG_VERSION" ]; then
    rm -f "${PGDATA:-/var/lib/postgresql/data}/pg_hba.conf" \
          "${PGDATA:-/var/lib/postgresql/data}/pg_hba.conf.new"
fi

# ---------- 飞牛账号接入 ----------
# 准备认证配置（密码文件副本、PAM 配置、pg_hba），并在后台持续同步飞牛账号
. /run/davinci-app/fnos-users.sh
prepare_pam && {
    update_hba
    bash /run/davinci-app/fnos-users.sh loop &
    log "已启用飞牛账号登录：飞牛用户可直接用飞牛用户名和密码连接达芬奇"
} || log "未启用飞牛账号登录"

# ---------- 启动 PostgreSQL ----------
exec docker-entrypoint.sh postgres \
    -c "listen_addresses=${BIND_IP}" \
    -c max_connections=200 \
    -c shared_buffers=256MB
