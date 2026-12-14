#!/bin/bash
# 飞牛账号接入：让用户用「飞牛用户名 + 飞牛密码」直接登录达芬奇。
#
# 原理：
#   PostgreSQL 的 PAM 认证 -> pam_exec 调用 auth-client.pl ->
#   通过 Unix Socket 询问宿主机上的「账号校验代理」（authd.py）。
#   代理在宿主机上用系统 PAM 校验密码。容器里不挂载、也看不到
#   宿主机的 /etc 和密码文件，只拿到“对/不对”的结果。
#
# 同时为每个飞牛普通账号自动创建同名数据库角色，达芬奇用这个角色名识别用户。

DATA_DIR="${PGDATA:-/var/lib/postgresql/data}"
PAM_SERVICE="postgresql"
AUTH_CLIENT="perl /run/davinci-app/auth-client.pl"
HBA_MARK_BEGIN="# >>> davinci-project-server managed >>>"
HBA_MARK_END="# <<< davinci-project-server <<<"
POLL_SECONDS="${DAVINCI_USER_SYNC_INTERVAL:-10}"

log() { echo "[davinci-project-server users] $*"; }

psql_admin() {
    psql -U postgres -h /var/run/postgresql -d postgres -q -t -A -v ON_ERROR_STOP=1 "$@"
}

quote_ident() { printf '"%s"' "$(printf '%s' "$1" | sed 's/"/""/g')"; }
quote_literal() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }

# 配置 PostgreSQL 使用的 PAM 服务：把密码交给 auth-client.pl 校验
prepare_pam() {
    mkdir -p /etc/pam.d
    printf 'auth required pam_exec.so expose_authtok /usr/bin/perl /run/davinci-app/auth-client.pl verify\naccount required pam_permit.so\n' \
        > "/etc/pam.d/${PAM_SERVICE}"
    chmod 644 "/etc/pam.d/${PAM_SERVICE}"
    if ${AUTH_CLIENT} ping >/dev/null 2>&1; then
        log "已启用飞牛账号登录：密码由宿主机上的账号校验代理验证"
    else
        log "提示：宿主机上未运行账号校验代理，飞牛账号暂时无法登录（管理员账号 postgres 不受影响）。"
        log "启用方法见项目说明：sudo bash install-authd.sh"
    fi
    return 0
}

# pg_hba.conf：postgres 角色仍用密码（管理页面、备份使用）；
# 其他角色走飞牛账号验证。托管块放在最前面，每次启动重写。
update_hba() {
    local hba="${DATA_DIR}/pg_hba.conf" tmp
    # 首次启动时数据库尚未初始化，pg_hba.conf 还不存在：此时不能做任何事，
    # 更不能在该目录留下任何文件，否则 initdb 会因“目录非空”而失败。
    [ -f "${hba}" ] || return 0
    tmp=$(mktemp)
    awk -v b="${HBA_MARK_BEGIN}" -v e="${HBA_MARK_END}" '
        $0 == b { skip = 1; next }
        $0 == e { skip = 0; next }
        !skip { print }' "${hba}" > "${tmp}"
    {
        printf '%s\n' "${HBA_MARK_BEGIN}"
        printf 'host all postgres 0.0.0.0/0 md5\n'
        printf 'host all all 0.0.0.0/0 pam pamservice=%s\n' "${PAM_SERVICE}"
        printf '%s\n' "${HBA_MARK_END}"
        cat "${tmp}"
    } > "${hba}.new"
    rm -f "${tmp}"
    # 新文件必须属于数据库运行用户，否则数据库进程读不了（后台补写时本脚本以 root 运行）
    install -o postgres -g postgres -m 600 "${hba}.new" "${hba}"
    rm -f "${hba}.new"
}

ensure_hba() {
    # 数据库初始化完成后（首次启动）补上托管块并立即重载，使飞牛账号登录规则生效
    local hba="${DATA_DIR}/pg_hba.conf"
    [ -f "${hba}" ] || return 0
    grep -qF "${HBA_MARK_BEGIN}" "${hba}" && return 0
    update_hba
    psql_admin -c "select pg_reload_conf()" >/dev/null 2>&1 \
        && log "已启用飞牛账号登录规则（数据库访问规则已更新）"
}

# 列出飞牛普通账号（每行一个用户名）：由宿主机上的账号校验代理提供
list_fnos_users() {
    ${AUTH_CLIENT} list 2>/dev/null
}

ownership_pass() {
    # 把项目库内由成员或管理员创建的对象（达芬奇初始化时建的表、序列、类型、public 模式）
    # 逐个改为项目库管理角色所有。这样所有有权限的成员都会被视为属主，可以读写和修改结构。
    # 注意：不能用 reassign owned —— 它不允许转走引导超级用户（postgres）名下的对象。
    local lib grp stmt moved
    while read -r lib grp; do
        [ -n "${lib}" ] || continue
        moved=0
        while IFS= read -r stmt; do
            [ -n "${stmt}" ] || continue
            if psql_db "${lib}" -c "${stmt}" >/dev/null 2>&1; then
                moved=$((moved + 1))
            else
                log "项目库 ${lib}：修改对象属主失败：${stmt}"
            fi
        done <<< "$(psql_db "${lib}" -c "select case when c.relkind = 'c' then format('alter type %I.%I owner to %I', n.nspname, c.relname, $(quote_literal "${grp}")) else format('alter table %I.%I owner to %I', n.nspname, c.relname, $(quote_literal "${grp}")) end from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public' and c.relkind in ('r','p','v','m','S','f','c') and c.relowner <> (select oid from pg_roles where rolname = $(quote_literal "${grp}")) union all select format('alter type %I.%I owner to %I', n.nspname, t.typname, $(quote_literal "${grp}")) from pg_type t join pg_namespace n on n.oid = t.typnamespace where n.nspname = 'public' and t.typtype in ('d','e') and t.typowner <> (select oid from pg_roles where rolname = $(quote_literal "${grp}"))" 2>/dev/null)"
        psql_db "${lib}" -c "alter schema public owner to $(quote_ident "${grp}")" >/dev/null 2>&1
        psql_db "${lib}" -c "revoke all on schema public from public; grant all on schema public to $(quote_ident "${grp}")" >/dev/null 2>&1
        [ "${moved}" -gt 0 ] && log "项目库 ${lib}：已把 ${moved} 个对象移交给管理角色"
    done <<< "$(psql_admin -c "select name || ' ' || grp from dps_library" 2>/dev/null)"
}

sync_users() {
    pg_isready -h /var/run/postgresql -U postgres >/dev/null 2>&1 || return 1
    local users arr total=0
    ensure_hba
    if ! psql_admin -c "select 1 from dps_library limit 1" >/dev/null 2>&1; then
        psql_admin -f /run/davinci-app/acl.sql >/dev/null 2>&1 || { log "加载权限模型失败"; return 1; }
    fi
    arr=""
    while IFS= read -r users; do
        [ -n "${users}" ] || continue
        total=$((total + 1))
        arr="${arr:+${arr},}$(quote_literal "${users}")"
    done <<< "$(list_fnos_users)"
    if psql_admin -c "select dps_reconcile(array[${arr}]::text[])" >/dev/null 2>&1; then
        printf '%s %s\n' "$(date +%s)" "${total}" > "${DAVINCI_RUN_DIR}/users.sync" 2>/dev/null || true
    else
        log "权限同步失败"
    fi
    ownership_pass
}

if [ "${1:-}" = "loop" ]; then
    # 后台循环：同步账号与权限、移交对象归属；管理页面可通过请求文件触发立即同步
    prepare_pam || exit 0
    auth_ready=0
    # 数据库一就绪就先同步一次（创建权限表），之后按间隔循环；管理页面可通过请求文件触发立即同步
    while :; do
        rm -f "${DAVINCI_RUN_DIR}/users.sync.request"
        # 代理在应用启动后才安装时，需要补一次认证配置
        if [ "${auth_ready}" = 0 ] && ${AUTH_CLIENT} ping >/dev/null 2>&1; then
            prepare_pam
            auth_ready=1
        fi
        sync_users || true
        sleep "${POLL_SECONDS}"
    done
fi
