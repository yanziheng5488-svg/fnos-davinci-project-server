#!/bin/bash
# 在飞牛宿主机上安装“账号校验代理”的系统服务。以 root 运行：
#   sudo bash install-authd.sh
#
# 作用：让飞牛用户可以用飞牛密码登录达芬奇，同时不需要把宿主机的 /etc 挂载进容器。
# 需先安装达芬奇项目服务器应用（代理的程序文件在应用目录里）。
set -eu

APP=davinci-project-server
UNIT=/etc/systemd/system/${APP}-authd.service
APPDIR=$(readlink -f "/var/apps/${APP}/target" 2>/dev/null || true)
[ -n "${APPDIR}" ] && [ -f "${APPDIR}/host/authd.py" ] || {
    echo "未找到应用文件（${APPDIR:-/var/apps/${APP}/target}/host/authd.py）。请先安装「达芬奇项目服务器」应用。" >&2
    exit 1
}
AUTH_DIR=$(readlink -f "/var/apps/${APP}/var" 2>/dev/null || true)
[ -n "${AUTH_DIR}" ] || { echo "未找到应用数据目录。" >&2; exit 1; }
AUTH_DIR="${AUTH_DIR}/auth"
mkdir -p "${AUTH_DIR}"
chmod 755 "${AUTH_DIR}"

PYTHON=$(command -v python3)
[ -x "${PYTHON}" ] || { echo "系统里没有 python3，无法运行账号校验代理。" >&2; exit 1; }

# 备份同步功能需要向存储空间写入（只写入管理员在页面上指定的文件夹）。
# 存储空间里的每个文件夹在系统中都是独立的挂载点，必须逐个加入可写范围。
VOLUME_WRITES=""
for v in /vol[0-9]* /vol[0-9]*/*; do
    [ -d "${v}" ] && VOLUME_WRITES="${VOLUME_WRITES} ${v}"
done

cat > "${UNIT}" <<EOF
[Unit]
Description=Account auth proxy for DaVinci Project Server (fnOS)
After=local-fs.target

[Service]
Type=simple
ExecStart=${PYTHON} ${APPDIR}/host/authd.py
Restart=always
RestartSec=3
Environment=DAVINCI_AUTH_DIR=${AUTH_DIR}
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=${AUTH_DIR} ${VOLUME_WRITES}

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
# 每次安装都重启服务，使新的配置（例如可写范围）生效
systemctl enable "${APP}-authd.service" >/dev/null 2>&1
systemctl restart "${APP}-authd.service" >/dev/null 2>&1
sleep 2
systemctl is-active --quiet "${APP}-authd.service" || {
    echo "账号校验代理启动失败，最近日志：" >&2
    journalctl -u "${APP}-authd.service" --no-pager -n 10 >&2
    exit 1
}
echo "账号校验代理已安装并启动（${APP}-authd.service）。"
echo "socket：${AUTH_DIR}/auth.sock"
echo "卸载命令：sudo bash uninstall-authd.sh"
