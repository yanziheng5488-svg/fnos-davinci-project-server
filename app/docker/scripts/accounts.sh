#!/bin/bash
# 达芬奇账号与权限（在数据库容器里运行）。
#
# 账号体系是应用自己的，与飞牛系统账号无关，也不需要任何管理员权限：
#   - 每个达芬奇账号对应数据库里的一个普通登录角色（非超级用户），
#     密码由数据库以 SCRAM-SHA-256 方式保存和校验，应用接触不到明文之外的任何系统数据。
#   - 账号由管理员在管理页面创建；普通飞牛用户打开管理页面也可以给自己同名的账号设置密码。
#   - 项目库权限模型见 acl.sql。
#
# 本脚本负责：写入数据库的访问规则（pg_hba.conf）、定期执行权限对账、移交对象属主。

DATA_DIR="${PGDATA:-/var/lib/postgresql/data}"
HBA_MARK_BEGIN="# >>> davinci-project-server managed >>>"
HBA_MARK_END="# <<< davinci-project-server <<<"
POLL_SECONDS="${DAVINCI_USER_SYNC_INTERVAL:-10}"
RUN_DIR="${DAVINCI_RUN_DIR:-/run/davinci-run}"

log() { echo "[davinci-project-server accounts] $*"; }

psql_admin() {
    psql -U postgres -h /var/run/postgresql -d postgres -q -t -A -v ON_ERROR_STOP=1 "$@"
}

psql_db() {
    psql -U postgres -h /var/run/postgresql -d "$1" -q -t -A -v ON_ERROR_STOP=1 "${@:2}"
}

quote_ident() { printf '"%s"' "$(printf '%s' "$1" | sed 's/"/""/g')"; }
quote_literal() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }

# pg_hba.conf：所有角色统一用数据库自带的密码验证（SCRAM-SHA-256）。
# 托管块放在最前面，每次数据库启动时重写。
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
        printf 'host all all 0.0.0.0/0 scram-sha-256\n'
        printf '%s\n' "${HBA_MARK_END}"
        cat "${tmp}"
    } > "${hba}.new"
    rm -f "${tmp}"
    # 新文件必须属于数据库运行用户，否则数据库进程读不了
    install -o postgres -g postgres -m 600 "${hba}.new" "${hba}"
    rm -f "${hba}.new"
}

ensure_hba() {
    # 数据库初始化完成后（首次启动）补上托管块；从旧版本升级而来时替换掉旧的认证方式
    local hba="${DATA_DIR}/pg_hba.conf"
    [ -f "${hba}" ] || return 0
    if grep -qF "${HBA_MARK_BEGIN}" "${hba}" && ! grep -q -E "pam pamservice|md5$" "${hba}"; then
        return 0
    fi
    update_hba
    psql_admin -c "select pg_reload_conf()" >/dev/null 2>&1 \
        && log "已启用账号密码登录规则（数据库访问规则已更新）"
}

# 把项目库内由管理员创建的对象（达芬奇初始化时建的表、序列、类型、public 模式）
# 逐个改为项目库管理角色所有。这样所有有权限的成员都会被视为属主，可以读写和修改结构。
# 注意：不能用 reassign owned —— 它不允许转走引导超级用户（postgres）名下的对象。
ownership_pass() {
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

sync_accounts() {
    pg_isready -h /var/run/postgresql -U postgres >/dev/null 2>&1 || return 1
    ensure_hba
    # 权限模型脚本可以重复执行；每次都执行一遍，保证从旧版本升级上来时新的函数也会被创建
    psql_admin -f /run/davinci-app/acl.sql >/dev/null 2>&1 || { log "加载权限模型失败"; return 1; }
    if psql_admin -c "select dps_reconcile(array(select name from dps_user_acl))" >/dev/null 2>&1; then
        printf '%s %s\n' "$(date +%s)" "$(psql_admin -c "select count(*) from dps_user_acl" 2>/dev/null)" > "${RUN_DIR}/users.sync" 2>/dev/null || true
    else
        log "权限对账失败"
    fi
    ownership_pass
}

if [ "${1:-}" = "loop" ]; then
    # 后台循环：数据库一就绪就先对账一次（创建权限表），之后按间隔循环
    while :; do
        rm -f "${RUN_DIR}/users.sync.request"
        sync_accounts || true
        sleep "${POLL_SECONDS}"
    done
fi
