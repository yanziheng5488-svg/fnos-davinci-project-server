#!/bin/bash
# 飞牛账号接入：让用户用「飞牛用户名 + 飞牛密码」直接登录达芬奇。
#
# 原理：
#   PostgreSQL 的 PAM 认证 -> pam_unix -> 用飞牛系统账号校验密码。
#   飞牛的密码文件只有管理员可读，因此这里把它复制一份到容器内，
#   仅数据库运行用户可读（0400），原件只读挂载、不会被修改。
#
# 同时为每个飞牛普通账号（主用户组为 Users，或属于 Users 组）
# 自动创建同名数据库角色，达芬奇用这个角色名识别用户。

HOST_ETC="${DAVINCI_HOST_ETC:-/host/etc}"  # 宿主 /etc 的只读挂载（按目录挂载，文件被替换后仍能读到最新内容）
DATA_DIR="${PGDATA:-/var/lib/postgresql/data}"
PAM_SERVICE="postgresql"
HBA_MARK_BEGIN="# >>> davinci-project-server managed >>>"
HBA_MARK_END="# <<< davinci-project-server <<<"
if [ ! -f /tmp/passwd.base ]; then
    cp /etc/passwd /tmp/passwd.base
    cp /etc/group /tmp/group.base
fi
POLL_SECONDS="${DAVINCI_USER_SYNC_INTERVAL:-10}"
REFRESH_SECONDS=60

log() { echo "[davinci-project-server users] $*"; }

psql_admin() {
    psql -U postgres -h /var/run/postgresql -d postgres -q -t -A -v ON_ERROR_STOP=1 "$@"
}

quote_ident() { printf '"%s"' "$(printf '%s' "$1" | sed 's/"/""/g')"; }
quote_literal() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"; }

# 合并飞牛的系统用户/组到容器（同名条目保留容器自身的，例如 postgres）
merge_file() {  # $1=容器原文件副本 $2=飞牛文件 $3=目标
    awk -F: 'NR==FNR { seen[$1] = 1; next } !($1 in seen)' "$1" "$2" >> "$3"
}

prepare_pam() {
    [ -f "${HOST_ETC}/passwd" ] && [ -f "${HOST_ETC}/shadow" ] || {
        log "未挂载飞牛用户文件，跳过飞牛账号接入"
        return 1
    }
    printf 'auth required pam_unix.so\naccount required pam_unix.so\n' > "/etc/pam.d/${PAM_SERVICE}"
    chmod 644 "/etc/pam.d/${PAM_SERVICE}"
    merge_accounts
    return 0
}

# 把飞牛的系统用户/组合并进容器（同名条目保留容器自身的，例如 postgres）
# 先写临时文件再整体替换，避免登录过程中读到写了一半的文件
merge_accounts() {
    [ -f "${HOST_ETC}/passwd" ] && [ -f "${HOST_ETC}/group" ] || return 0
    local pw gr
    pw=$(mktemp) && gr=$(mktemp) || return 0
    cat /tmp/passwd.base > "${pw}"
    cat /tmp/group.base > "${gr}"
    merge_file /tmp/passwd.base "${HOST_ETC}/passwd" "${pw}"
    merge_file /tmp/group.base "${HOST_ETC}/group" "${gr}"
    chmod 644 "${pw}" "${gr}"
    mv -f "${pw}" /etc/passwd
    mv -f "${gr}" /etc/group
    refresh_shadow
}

refresh_shadow() {
    install -o postgres -g postgres -m 400 "${HOST_ETC}/shadow" /etc/shadow.tmp 2>/dev/null \
        && mv -f /etc/shadow.tmp /etc/shadow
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

# 列出飞牛普通账号（每行一个用户名）
list_fnos_users() {
    [ -f "${HOST_ETC}/group" ] && [ -f "${HOST_ETC}/passwd" ] || return 0
    awk -F: '
        FNR == NR {
            if ($1 == "Users") { users_gid = $3; n = split($4, m, ","); for (i = 1; i <= n; i++) members[m[i]] = 1 }
            next
        }
        $4 == users_gid || ($1 in members) { print $1 }' "${HOST_ETC}/group" "${HOST_ETC}/passwd" | sort -u
}

psql_db() {  # $1=数据库 其余=psql 参数（以 postgres 身份经本地套接字连接）
    psql -U postgres -h /var/run/postgresql -d "$1" -q -t -A "$@"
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
    # 后台循环：刷新飞牛账号文件、同步账号与权限、移交对象归属；管理页面可通过请求文件触发立即同步
    prepare_pam || exit 0
    while sleep "${POLL_SECONDS}"; do
        rm -f "${DAVINCI_RUN_DIR}/users.sync.request"
        merge_accounts
        sync_users || true
    done
fi
