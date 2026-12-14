#!/bin/bash
# 备份容器入口：按计划（默认每天一次）运行 backup-job.sh；启动时也先备份一次。
# 说明：该镜像的 /init.sh 固定调用官方 backup.sh 并要求预先指定数据库名，
# 这里直接调用它的定时器 go-cron，改用我们自己的 backup-job.sh。
set -eu

log() { echo "[davinci-project-server backup] $*"; }

EXTRA_ARGS=""
if [ "${BACKUP_ON_START:-TRUE}" = "TRUE" ]; then
    EXTRA_ARGS="-i"
fi

log "备份计划：${SCHEDULE:-@daily}；保留：日 ${BACKUP_KEEP_DAYS:-7} / 周 ${BACKUP_KEEP_WEEKS:-4} / 月 ${BACKUP_KEEP_MONTHS:-6} 份"

# 响应管理页面发出的「立即备份」「恢复备份」请求（请求文件由页面后端写入）。
# 循环内关闭 errexit：单个任务失败（例如恢复时校验不通过）不能让整个循环退出。
(
    set +e
    while sleep 3; do
        if [ -f "${DAVINCI_RUN_DIR}/backup.request" ]; then
            rm -f "${DAVINCI_RUN_DIR}/backup.request"
            /run/davinci-app/backup-job.sh
        fi
        # 「恢复备份」请求：恢复期间不再响应备份请求
        if [ -f "${DAVINCI_RUN_DIR}/restore.request" ]; then
            rm -f "${DAVINCI_RUN_DIR}/backup.request"
            /run/davinci-app/restore-job.sh
        fi
    done
) &

exec /usr/local/bin/go-cron -s "${SCHEDULE:-@daily}" -p "${HEALTHCHECK_PORT:-45432}" ${EXTRA_ARGS} -- /run/davinci-app/backup-job.sh
