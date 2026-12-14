#!/bin/bash
# 卸载“账号校验代理”的系统服务。以 root 运行：sudo bash uninstall-authd.sh
set -u
APP=davinci-project-server
UNIT=/etc/systemd/system/${APP}-authd.service
systemctl disable --now "${APP}-authd.service" >/dev/null 2>&1
rm -f "${UNIT}"
systemctl daemon-reload
echo "账号校验代理已卸载。卸载应用前请先执行本脚本。"
