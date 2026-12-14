#!/bin/bash

# 生成应用配置文件 ${TRIM_PKGVAR}/conf/env（数据库密码）。
# 容器启动时由入口脚本读取，因此不受飞牛「先创建容器、后执行安装脚本」时序的影响。
# 被 install_callback / upgrade_callback / config_callback 调用。

set -u

fail() {
    echo "[render_env] FAIL: $1"
    echo "$1" > "${TRIM_TEMP_LOGFILE:-/dev/stderr}"
    exit 1
}

[ -n "${TRIM_PKGVAR:-}" ] || fail "缺少应用数据目录环境变量 TRIM_PKGVAR"

# ---------- 密码 ----------
PASSWORD="${wizard_db_password:-}"
[ -n "${PASSWORD}" ] || fail "未设置数据库密码，请在向导或应用设置中填写"
case "${PASSWORD}" in
    *\'*|*[[:space:]]*|*[\\\$]*|*\"*) fail "数据库密码不能包含单引号、双引号、空白、$ 或 \\" ;;
esac

# ---------- 写入配置 ----------
CONF_DIR="${TRIM_PKGVAR}/conf"
mkdir -p "${CONF_DIR}" "${TRIM_PKGVAR}/postgres" "${TRIM_PKGVAR}/backups" "${TRIM_PKGVAR}/run" "${TRIM_PKGVAR}/auth" 2>/dev/null \
    || fail "无法创建应用数据目录 ${CONF_DIR}"

umask 077
cat > "${CONF_DIR}/env" <<EOF
DB_PASSWORD=${PASSWORD}
EOF
[ $? -eq 0 ] || fail "写入 ${CONF_DIR}/env 失败"

echo "[render_env] done: config file ${CONF_DIR}/env written"
exit 0
