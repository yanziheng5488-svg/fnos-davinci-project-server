-- 达芬奇项目服务器：权限模型
--
-- 成员角色：每个达芬奇账号一个，普通权限（非超级用户），密码由数据库保存和校验。
-- 项目库管理角色：每个项目库一个（dps_xxxxxxxxxxxx，禁止登录），是库及库内对象的属主。
--   成员被授予该管理角色的成员关系后，即被视为属主，可以读写库内全部对象。
-- 停用：成员角色设为 NOLOGIN，即使密码正确也无法登录。
--
-- 账号由管理页面调用 dps_set_account 创建或改密，由 dps_delete_account 删除。
--
-- dps_library.everyone = true  → 所有（未被拉黑的）成员都可访问
-- dps_library.everyone = false → 只有 dps_library_member 中列出的成员可访问

create table if not exists dps_user_acl (
    name    text primary key,
    blocked boolean not null default false
);

create table if not exists dps_library (
    name     text primary key,
    grp      text not null unique,
    everyone boolean not null default true
);

create table if not exists dps_library_member (
    lib text not null references dps_library(name) on delete cascade,
    usr text not null,
    primary key (lib, usr)
);

create or replace function dps_reconcile(p_users text[]) returns void as $$
declare
    r record;
    u text;
    members text[];
    blocked boolean;
begin
    -- 1. 成员角色
    foreach u in array p_users loop
        insert into dps_user_acl(name, blocked) values (u, false) on conflict (name) do nothing;
        if not exists (select 1 from pg_roles where rolname = u) then
            execute format('create role %I login', u);
        end if;
        select a.blocked into blocked from dps_user_acl a where a.name = u;
        if blocked then
            execute format('alter role %I nologin nosuperuser nocreaterole nocreatedb inherit', u);
        else
            execute format('alter role %I login nosuperuser nocreaterole nocreatedb inherit', u);
        end if;
    end loop;

    -- 已不在账号表里的旧角色：禁止登录
    for u in select a.name from dps_user_acl a where a.name <> all(p_users) loop
        if exists (select 1 from pg_roles where rolname = u) then
            execute format('alter role %I nologin', u);
        end if;
    end loop;

    -- 2. 把已有的项目库自动纳入管理（默认所有人可用）
    insert into dps_library(name, grp, everyone)
    select d.datname, 'dps_' || substr(md5(d.datname), 1, 12), true
    from pg_database d
    where not d.datistemplate and d.datname <> 'postgres'
      and not exists (select 1 from dps_library l where l.name = d.datname);

    -- 3. 项目库：管理角色、属主、访问权限
    for r in select * from dps_library loop
        if not exists (select 1 from pg_database where datname = r.name) then
            -- 项目库已被删除：清理
            delete from dps_library where name = r.name;
            if exists (select 1 from pg_roles where rolname = r.grp) then
                for u in select name from dps_user_acl loop
                    execute format('revoke %I from %I', r.grp, u);
                end loop;
                begin
                    execute format('drop role %I', r.grp);
                exception when dependent_objects_still_exist then
                    null;
                end;
            end if;
            continue;
        end if;

        if not exists (select 1 from pg_roles where rolname = r.grp) then
            execute format('create role %I nologin nosuperuser nocreaterole nocreatedb noinherit', r.grp);
        end if;

        execute format('alter database %I owner to %I', r.name, r.grp);
        execute format('revoke all on database %I from public', r.name);
        execute format('grant all on database %I to %I', r.name, r.grp);

        if r.everyone then
            select coalesce(array_agg(a.name), '{}') into members from dps_user_acl a;
        else
            select coalesce(array_agg(m.usr), '{}') into members from dps_library_member m where m.lib = r.name;
        end if;

        for u in select a.name from dps_user_acl a loop
            if u = any(members) then
                execute format('grant %I to %I', r.grp, u);
            else
                execute format('revoke %I from %I', r.grp, u);
            end if;
        end loop;
    end loop;
end;
$$ language plpgsql;

-- 供管理页面调用：登记一个新项目库并创建管理角色，返回管理角色名
create or replace function dps_ensure_library(p_name text) returns text as $$
declare g text;
begin
    select grp into g from dps_library where name = p_name;
    if g is null then
        g := 'dps_' || substr(md5(p_name), 1, 12);
        insert into dps_library(name, grp, everyone) values (p_name, g, true);
    end if;
    if not exists (select 1 from pg_roles where rolname = g) then
        execute format('create role %I nologin nosuperuser nocreaterole nocreatedb noinherit', g);
    end if;
    return g;
end;
$$ language plpgsql;

create or replace function dps_set_library_acl(p_name text, p_everyone boolean, p_members text) returns void as $$
begin
    update dps_library set everyone = p_everyone where name = p_name;
    delete from dps_library_member where lib = p_name;
    insert into dps_library_member(lib, usr)
    select p_name, m from unnest(string_to_array(p_members, chr(10))) as m
    where m <> '' and exists (select 1 from dps_user_acl a where a.name = m);
end;
$$ language plpgsql;

-- 供管理页面调用：创建账号（或为已有账号改密）。密码以 SCRAM-SHA-256 形式保存。
create or replace function dps_set_account(p_name text, p_password text) returns void as $$
begin
    insert into dps_user_acl(name, blocked) values (p_name, false)
        on conflict (name) do nothing;
    if not exists (select 1 from pg_roles where rolname = p_name) then
        execute format('create role %I login nosuperuser nocreaterole nocreatedb inherit', p_name);
    end if;
    execute format('alter role %I with password %L', p_name, p_password);
end;
$$ language plpgsql;

-- 供管理页面调用：删除账号。账号名下仍有数据库对象时无法删除角色，此时只停用它。
create or replace function dps_delete_account(p_name text) returns void as $$
declare
    r record;
begin
    if not exists (select 1 from dps_user_acl where name = p_name) then
        return;
    end if;
    perform pg_terminate_backend(pid) from pg_stat_activity
     where usename = p_name and pid <> pg_backend_pid();
    for r in select grp from dps_library loop
        begin
            execute format('revoke %I from %I', r.grp, p_name);
        exception when undefined_object then
            null;
        end;
    end loop;
    delete from dps_library_member where usr = p_name;
    delete from dps_user_acl where name = p_name;
    if exists (select 1 from pg_roles where rolname = p_name) then
        begin
            execute format('drop role %I', p_name);
        exception when dependent_objects_still_exist then
            execute format('alter role %I nologin', p_name);
        end;
    end if;
end;
$$ language plpgsql;
