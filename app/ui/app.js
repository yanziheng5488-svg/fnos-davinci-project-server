/* 达芬奇项目服务器：管理页面交互 */
(function () {
  "use strict";

  var API_BASE = "/app/davinci-project-server/api/";

  var state = { me: null, status: null, admin: false, refreshTimer: null };

  function $(id) { return document.getElementById(id); }

  function esc(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c];
    });
  }

  function fmtTime(sec) {
    if (!sec) return "—";
    var d = new Date(sec > 1e12 ? sec : sec * 1000);
    var p = function (n) { return String(n).padStart(2, "0"); };
    return d.getFullYear() + "-" + p(d.getMonth() + 1) + "-" + p(d.getDate()) + " " + p(d.getHours()) + ":" + p(d.getMinutes());
  }

  function fmtSize(bytes) {
    if (bytes == null) return "—";
    var units = ["B", "KB", "MB", "GB", "TB"], i = 0, n = Number(bytes);
    while (n >= 1024 && i < units.length - 1) { n /= 1024; i++; }
    return (i === 0 ? n : n.toFixed(1)) + " " + units[i];
  }

  function fmtUptime(sec) {
    if (sec == null) return "—";
    var d = Math.floor(sec / 86400), h = Math.floor(sec % 86400 / 3600), m = Math.floor(sec % 3600 / 60);
    return (d ? d + " 天 " : "") + h + " 小时 " + m + " 分钟";
  }

  var toastTimer = null;
  function toast(msg, isErr) {
    var el = $("toast");
    el.textContent = msg;
    el.className = "toast show" + (isErr ? " err" : "");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { el.className = "toast"; }, 2600);
  }

  function api(method, path, body) {
    return fetch(API_BASE + path, {
      method: method,
      headers: body ? { "Content-Type": "application/json" } : {},
      body: body ? JSON.stringify(body) : undefined
    }).then(function (res) {
      return res.json().catch(function () { return {}; }).then(function (data) {
        if (!res.ok) {
          var err = new Error(data.error || ("请求失败 " + res.status));
          err.initializing = !!data.initializing;
          throw err;
        }
        return data;
      });
    });
  }

  /* ---------- 弹窗 ---------- */
  function modal(html) {
    var box = $("modal");
    box.innerHTML = '<div class="modal">' + html + '</div>';
    box.classList.remove("hidden");
    box.onclick = function (e) { if (e.target === box) closeModal(); };
    var btn = box.querySelector("button.cancel");
    if (btn) btn.onclick = closeModal;
    var input = box.querySelector("input");
    if (input) { input.focus(); input.onkeydown = function (e) { if (e.key === "Enter") { var ok = box.querySelector("button.ok"); if (ok) ok.click(); } }; }
    return box;
  }

  function closeModal() { $("modal").classList.add("hidden"); $("modal").innerHTML = ""; }

  function confirmDialog(title, desc, okText, onOk) {
    var box = modal(
      "<h3>" + esc(title) + "</h3><p class='desc'>" + desc + "</p>" +
      "<div class='error'></div><div class='actions'><button class='cancel'>取消</button>" +
      "<button class='ok primary'>" + esc(okText) + "</button></div>");
    box.querySelector("button.ok").onclick = function () {
      var self = this;
      self.disabled = true;
      onOk().then(closeModal).catch(function (e) { box.querySelector(".error").textContent = e.message; self.disabled = false; });
    };
  }

  /* ---------- 概览 ---------- */
  function renderStats(s) {
    var host = $("stats");
    if (!s) { host.innerHTML = ""; return; }
    var statusNote = s.online
      ? "<span class='dot'></span>运行中"
      : "<span class='dot off'></span>数据库不可用";
    var cards = [
      { label: "服务状态", value: statusNote, small: true, note: s.online ? "PostgreSQL " + (s.version || "") : esc(s.error || "") },
      { label: "达芬奇连接地址", value: s.address ? s.address + ":" + s.port : "—", nowrap: true, note: "用户名 " + s.username },
      { label: "项目库", value: s.online ? s.databases.length : "—", note: "共 " + fmtSize(s.total_size) },
      { label: "数据库连接", value: s.online ? s.connections : "—", note: s.online ? "上限 " + s.max_connections : "" },
      { label: "运行时长", value: fmtUptime(s.uptime_seconds), small: true, note: "自数据库上次启动以来" }
    ];
    host.innerHTML = cards.map(function (c) {
      return "<div class='card stat'><div class='label'>" + c.label + "</div><div class='value" +
        (c.small ? " small" : "") + (c.nowrap ? " nowrap" : "") + "'>" + c.value + "</div><div class='note'>" + c.note + "</div></div>";
    }).join("");

    $("guide").innerHTML = s.address
      ? "<span><span class='k'>地址</span><code>" + esc(s.address) + "</code></span>" +
        "<span><span class='k'>端口</span><code>" + s.port + "</code></span>" +
        "<span><span class='k'>用户名</span><code>" + esc(s.username) + "</code></span>" +
        "<span><span class='k'>密码</span>安装时设置的数据库密码</span>" +
        "<span class='note'>普通成员：使用管理员分配的<b>达芬奇账号和密码</b>登录</span>" +
        "<span class='note'>达芬奇 → 项目管理器 → 网络 → 连接</span>"
      : "<span class='warn'>数据库尚未启动，请先在应用中心启动本应用。</span>";
  }

  /* ---------- 项目库 ---------- */
  function renderDatabases(data) {
    var tbody = $("databases");
    $("db-count").textContent = data.databases.length ? "共 " + data.databases.length + " 个" : "";
    if (!data.databases.length) {
      tbody.innerHTML = "<tr><td colspan='7' class='empty'>还没有项目库。可以在这里新建，也可以在达芬奇的「网络」页面新建。</td></tr>";
      return;
    }
    tbody.innerHTML = data.databases.map(function (d) {
      var status = d.connections > 0
        ? "<span class='tag live'>达芬奇已连接 " + d.connections + "</span>"
        : "<span class='tag gray'>空闲</span>";
      var projectCell = d.projects == null
        ? "<span class='tag gray'>未初始化</span>"
        : d.projects + " 个";
      var access = d.everyone
        ? "<span class='tag gray'>所有人</span>"
        : "<span class='tag'>指定成员 " + d.members.length + " 人</span>";
      var actions = [];
      if (d.projects > 0) actions.push("<button class='link small' data-act='projects' data-name='" + esc(d.name) + "'>查看项目</button>");
      actions.push("<button class='link small' data-act='acl' data-name='" + esc(d.name) + "'>权限</button>");
      actions.push("<button class='link small' data-act='drop' data-name='" + esc(d.name) + "'>删除</button>");
      return "<tr><td><b>" + esc(d.name) + "</b></td>" +
        "<td class='num'>" + fmtSize(d.size) + "</td>" +
        "<td>" + projectCell + "</td>" +
        "<td class='num'>" + fmtTime(d.last_modified) + "</td>" +
        "<td>" + access + "</td>" +
        "<td>" + status + "</td>" +
        "<td class='right'>" + actions.join(" &nbsp; ") + "</td></tr>";
    }).join("");
  }

  function openLibraryAcl(d) {
    var box = modal("<h3>项目库权限：" + esc(d.name) + "</h3><p class='desc'>指定哪些达芬奇账号可以打开这个项目库。</p>" +
      "<label><input type='radio' name='aclmode' value='all' checked> 所有账号（已停用的除外）</label>" +
      "<label><input type='radio' name='aclmode' value='members'> 仅指定成员</label>" +
      "<div class='acl-users hidden'></div>" +
      "<div class='error'></div><div class='actions'><button class='cancel'>取消</button><button class='ok primary'>保存</button></div>");
    var usersBox = box.querySelector(".acl-users");
    api("GET", "users").then(function (data) {
      usersBox.innerHTML = "<table><tbody>" + data.users.map(function (u) {
        var checked = d.members.indexOf(u.name) >= 0 ? " checked" : "";
        return "<tr><td><label style='margin:0'><input type='checkbox' value='" + esc(u.name) + "'" + checked + "> " + esc(u.name) +
          (u.blocked ? " <span class='tag gray'>已禁止访问</span>" : "") + "</label></td></tr>";
      }).join("") + "</tbody></table>";
    }).catch(function (e) { usersBox.innerHTML = "<div class='error'>" + esc(e.message) + "</div>"; });
    var syncMode = function () {
      var members = box.querySelector("input[value='members']").checked;
      usersBox.classList.toggle("hidden", !members);
      usersBox.style.maxHeight = members ? "260px" : "";
      usersBox.style.overflow = members ? "auto" : "";
    };
    box.querySelectorAll("input[name='aclmode']").forEach(function (r) { r.onchange = syncMode; });
    if (!d.everyone) box.querySelector("input[value='members']").checked = true;
    syncMode();
    box.querySelector("button.ok").onclick = function () {
      var self = this;
      var everyone = box.querySelector("input[value='all']").checked;
      var members = Array.prototype.map.call(box.querySelectorAll(".acl-users input:checked"), function (c) { return c.value; });
      if (!everyone && !members.length) { box.querySelector(".error").textContent = "请至少选择一位成员"; return; }
      self.disabled = true;
      api("POST", "databases/" + encodeURIComponent(d.name) + "/acl", { everyone: everyone, members: members }).then(function () {
        closeModal(); toast("权限已保存，约 10 秒内生效"); setTimeout(refreshAll, 11000);
      }).catch(function (e) { box.querySelector(".error").textContent = e.message; self.disabled = false; });
    };
  }

  function setBlocked(u, blocked) {
    api("POST", "users/block", { name: u, blocked: blocked }).then(function () {
      toast(blocked ? "已停用 " + u + "，现有连接已断开" : "已启用 " + u);
      setTimeout(refreshAll, 1500);
    }).catch(function (e) { toast(e.message, true); });
  }

  function openProjects(name) {
    var box = modal("<h3>" + esc(name) + " 中的项目</h3><p class='desc'>只读浏览，编辑请在达芬奇中进行。</p><div class='body'><div class='empty'>加载中…</div></div>" +
      "<div class='actions'><button class='cancel'>关闭</button></div>");
    api("GET", "databases/" + encodeURIComponent(name) + "/projects").then(function (data) {
      var body = box.querySelector(".body");
      if (!data.projects.length) { body.innerHTML = "<div class='empty'>该项目库中还没有项目。</div>"; return; }
      body.innerHTML = "<table><thead><tr><th>项目</th><th>时间线</th><th>最近修改</th><th>协作</th></tr></thead><tbody>" +
        data.projects.map(function (p) {
          var tls = p.timelines.length
            ? "<ul class='timeline-list'>" + p.timelines.map(function (t) { return "<li>" + esc(t.name) + "</li>"; }).join("") + "</ul>"
            : "<span class='tag gray'>无</span>";
          var collab = p.live ? "<span class='tag live'>实时协作</span>" : (p.collaboration ? "<span class='tag'>协作</span>" : "—");
          return "<tr><td><b>" + esc(p.name) + "</b></td><td>" + tls + "</td><td class='num'>" + fmtTime(p.modified) + "</td><td>" + collab + "</td></tr>";
        }).join("") + "</tbody></table>";
    }).catch(function (e) { box.querySelector(".body").innerHTML = "<div class='error'>" + esc(e.message) + "</div>"; });
  }

  function openNewDatabase() {
    var box = modal("<h3>新建项目库</h3><p class='desc'>创建一个空的项目库，之后在达芬奇的「网络」页面刷新即可看到它。</p>" +
      "<label>项目库名称</label><input type='text' maxlength='63' placeholder='例如：宣传片项目'>" +
      "<div class='error'></div><div class='actions'><button class='cancel'>取消</button><button class='ok primary'>创建</button></div>");
    box.querySelector("button.ok").onclick = function () {
      var self = this, name = box.querySelector("input").value.trim();
      self.disabled = true;
      api("POST", "databases", { name: name }).then(function () {
        closeModal(); toast("已创建项目库 " + name); refreshAll();
      }).catch(function (e) { box.querySelector(".error").textContent = e.message; self.disabled = false; });
    };
  }

  /* ---------- 备份 ---------- */
  function renderBackups(data) {
    renderBackupDir(data.backup_dir);
    var tbody = $("backups");
    var latest = data.backups.length ? "最近备份 " + fmtTime(data.backups[0].time) : "";
    var running = data.running ? "备份进行中…" : (data.pending ? "已加入备份队列" : "");
    $("backup-hint").textContent = [latest, running, data.restore && data.restore.state !== "idle" ? "恢复：" + (data.restore.message || data.restore.state) : ""].filter(Boolean).join(" · ");
    $("btn-backup").disabled = data.running || data.pending;
    if (data.restore && data.restore.state === "running") {
      clearTimeout(restoreTimer);
      restoreTimer = setTimeout(refreshAll, 2000);
    }
    if (!data.backups.length) {
      tbody.innerHTML = "<tr><td colspan='4' class='empty'>还没有备份。应用启动时会自动备份一次，之后每天一次。</td></tr>";
      return;
    }
    tbody.innerHTML = data.backups.map(function (b) {
      var path = b.external ? encodeURIComponent(b.file) : "last/" + encodeURIComponent(b.file);
      var restore = state.me && state.me.isAdmin
        ? " <button class='link small' data-act='restore' data-file='" + esc(b.file) + "' data-db='" + esc(b.database) + "' data-time='" + b.time + "' data-size='" + b.size + "'>恢复</button>"
        : "";
      return "<tr><td>" + esc(b.database || "（外部文件）") + "<div class='note'>" + esc(b.file) + "</div></td>" +
        "<td class='num'>" + fmtTime(b.time) + "</td><td class='num'>" + fmtSize(b.size) + "</td>" +
        "<td class='right'><a class='tag' href='/app/davinci-project-server/api/backup/download?path=" + path + "'>下载</a>" + restore + "</td></tr>";
    }).join("");
  }

  var restoreTimer = null;

  function openRestore(b) {
    api("GET", "databases").then(function (data) {
      var libs = data.databases.map(function (d) { return d.name; });
      var options = libs.map(function (n) { return "<option value='" + esc(n) + "'" + (n === b.db ? " selected" : "") + ">" + esc(n) + "</option>"; }).join("");
      var box = modal("<h3>恢复备份</h3>" +
        "<p class='desc'>备份文件：<b>" + esc(b.file) + "</b>（" + fmtTime(b.time) + "，" + fmtSize(b.size) + "）</p>" +
        "<label>恢复到<select id='restore-target'><option value='__new'>恢复为新项目库…</option>" + options + "</select></label>" +
        "<label id='restore-new-wrap' class='hidden'>新项目库名称<input id='restore-new' placeholder=\"例如：宣传片-恢复\"></label>" +
        "<div class='warn hidden' id='restore-warn'></div>" +
        "<label id='restore-confirm-wrap' class='hidden'>覆盖不可撤销。请输入要覆盖的项目库名称以确认：<input id='restore-confirm' autocomplete='off'></label>" +
        "<div class='error'></div><div class='actions'><button class='cancel'>取消</button><button class='ok primary' id='restore-ok' disabled>开始恢复</button></div>");
      var target = box.querySelector("#restore-target");
      var newName = box.querySelector("#restore-new");
      var confirmInp = box.querySelector("#restore-confirm");
      var refresh = function () {
        var isNew = target.value === "__new";
        box.querySelector("#restore-new-wrap").classList.toggle("hidden", !isNew);
        box.querySelector("#restore-warn").classList.toggle("hidden", isNew);
        box.querySelector("#restore-confirm-wrap").classList.toggle("hidden", isNew);
        if (!isNew) {
          box.querySelector("#restore-warn").innerHTML = "项目库 <b>" + esc(target.value) + "</b> 里现在的全部项目会被这份备份<b>替换掉</b>，正在连接它的达芬奇会被断开。";
        }
        var ready = isNew ? newName.value.trim().length > 0 : confirmInp.value.trim() === target.value;
        box.querySelector("#restore-ok").disabled = !ready;
      };
      target.onchange = refresh; newName.oninput = refresh; confirmInp.oninput = refresh;
      box.querySelector("button.ok").onclick = function () {
        var self = this;
        var isNew = target.value === "__new";
        self.disabled = true;
        api("POST", "restore", { file: b.file, database: isNew ? newName.value.trim() : target.value, mode: isNew ? "new" : "replace" }).then(function () {
          closeModal(); toast("已开始恢复，完成后会提示"); setTimeout(refreshAll, 2000);
        }).catch(function (e) { box.querySelector(".error").textContent = e.message; self.disabled = false; });
      };
    }).catch(function (e) { toast(e.message, true); });
  }

  /* ---------- 达芬奇账号 ---------- */
  function accountStatus(u) {
    if (!u.ready) return "<span class='tag gray'>等待生效</span>";
    if (u.blocked) return "<span class='tag gray'>已停用</span>";
    if (!u.has_password) return "<span class='tag gray'>未设置密码</span>";
    return "<span class='tag live'>正常</span>";
  }

  function renderUsers(data) {
    var tbody = $("users");
    var admin = state.me && state.me.isAdmin;
    var me = state.me ? state.me.username : "";
    var users = admin ? data.users : data.users.filter(function (u) { return u.name === me; });
    $("users-hint").textContent = admin
      ? "管理员账号 postgres 当前连接 " + data.admin_connections
      : "你的达芬奇账号名：" + me;
    if (!users.length) {
      tbody.innerHTML = "<tr><td colspan='4' class='empty'>" + (admin ? "还没有账号。点击右上角「新建账号」创建第一个账号。" : "你还没有开通达芬奇账号。点击右上角「设置我的密码」即可开通，账号名为 " + esc(me) + "。") + "</td></tr>";
      return;
    }
    tbody.innerHTML = users.map(function (u) {
      var conn = u.connections > 0
        ? "<span class='tag live'>已连接 " + u.connections + "</span>"
        : "<span class='tag gray'>未连接</span>";
      var ops = admin
        ? "<button class='link small' data-act='pw' data-name='" + esc(u.name) + "'>改密码</button>" +
          " <button class='link small' data-act='" + (u.blocked ? "unblock" : "block") + "' data-name='" + esc(u.name) + "'>" + (u.blocked ? "启用" : "停用") + "</button>" +
          " <button class='link small danger' data-act='del' data-name='" + esc(u.name) + "'>删除</button>"
        : "<button class='link small' data-act='pw' data-name='" + esc(u.name) + "'>设置密码</button>";
      return "<tr><td><b>" + esc(u.name) + "</b></td><td>" + conn + "</td><td>" + accountStatus(u) + "</td>" +
        "<td class='right'>" + ops + "</td></tr>";
    }).join("");
  }

  function openAccountForm(title, desc, opts) {
    // opts: { name, fixedName, create }
    var box = modal("<h3>" + esc(title) + "</h3><p class='desc'>" + desc + "</p>" +
      (opts.fixedName ? "<p class='desc'>账号：<b>" + esc(opts.name) + "</b></p>" :
        "<label>账号名称<input id='acc-name' placeholder=\"例如：zhangsan\" maxlength='63' autocomplete='off'></label>") +
      "<label>密码<input type='password' id='acc-pw1' placeholder='至少 6 位' autocomplete='new-password'></label>" +
      "<label>再次输入密码<input type='password' id='acc-pw2' autocomplete='new-password'></label>" +
      "<div class='error'></div><div class='actions'><button class='cancel'>取消</button><button class='ok primary'>保存</button></div>");
    box.querySelector("button.ok").onclick = function () {
      var self = this;
      var name = opts.fixedName ? opts.name : box.querySelector("#acc-name").value.trim();
      var pw1 = box.querySelector("#acc-pw1").value, pw2 = box.querySelector("#acc-pw2").value;
      var err = box.querySelector(".error");
      if (!name) { err.textContent = "请填写账号名称"; return; }
      if (pw1.length < 6) { err.textContent = "密码至少 6 位"; return; }
      if (pw1 !== pw2) { err.textContent = "两次输入的密码不一致"; return; }
      self.disabled = true;
      api("POST", "users/password", { name: name, password: pw1, create: !!opts.create }).then(function (r) {
        closeModal(); toast(r.created ? "已创建账号 " + name : "已更新 " + name + " 的密码"); setTimeout(refreshAll, 1500);
      }).catch(function (e) { err.textContent = e.message; self.disabled = false; });
    };
    return box;
  }

  /* ---------- 设置 ---------- */
  function renderBackupDir(info) {
    if (!info) return;
    var input = $("backup-dir");
    if (input && document.activeElement !== input) input.value = info.target || "";
    var msg = "填一个存储空间下文件夹的完整路径，最新的备份会自动复制到其中的「davinci-project-server」子目录。留空表示不复制。";
    if (info.target) {
      if (info.state === "ok") {
        msg = "已开启：共 " + info.files + " 份备份，最近一次检查 " + fmtTime(info.last_sync) + "，存放在 " + info.target + "/davinci-project-server/";
      } else if (info.state === "unauthorized") {
        msg = "这个文件夹还没有授权给本应用。请打开 飞牛 → 应用中心 → 已安装 → 达芬奇项目服务器 → 设置 → 授权目录，添加这个文件夹：" + info.target + "。授权后约一分钟内自动开始同步。";
      } else if (info.state === "error") {
        msg = "同步出错：" + (info.error || "未知错误");
      } else {
        msg = "已保存，等待同步（最多约一分钟）…";
      }
    }
    $("backup-dir-hint").textContent = msg;
    $("backup-dir-hint").classList.toggle("warn", info.state === "unauthorized" || info.state === "error");
  }

  function changePassword() {
    var a = $("pw1").value, b = $("pw2").value, btn = $("btn-password");
    if (a.length < 6) { toast("密码至少 6 位", true); return; }
    if (a !== b) { toast("两次输入的密码不一致", true); return; }
    btn.disabled = true;
    api("POST", "password", { password: a }).then(function () {
      $("pw1").value = ""; $("pw2").value = ""; toast("密码已修改，请在达芬奇中使用新密码连接");
    }).catch(function (e) { toast(e.message, true); }).then(function () { btn.disabled = false; });
  }

  /* ---------- 汇总刷新 ---------- */
  var initTimer = null;
  function refreshAll() {
    return api("GET", "databases").then(function (data) {
      renderDatabases(data);
      return api("GET", "status");
    }).then(renderStats).catch(function (e) {
      var s = { online: false, error: e.message, address: null, port: 5432, username: "postgres" };
      if (e.initializing) {
        // 刚安装或刚启动：权限表还在创建中，提示并自动重试
        s.address = window.location.hostname;
        renderStats(s);
        $("databases").innerHTML = "<tr><td colspan='7' class='empty'>" + esc(e.message) + "</td></tr>";
        if (!initTimer) {
          initTimer = setTimeout(function () { initTimer = null; refreshAll(); }, 3000);
        }
        return;
      }
      renderStats(s);
      $("databases").innerHTML = "<tr><td colspan='7' class='empty'>" + esc(e.message) + "</td></tr>";
    }).then(function () {
      return api("GET", "backups").then(renderBackups).catch(function () {});
    }).then(function () {
      return api("GET", "users").then(renderUsers).catch(function () {
        $("users").innerHTML = "<tr><td colspan='4' class='empty'>无法读取账号信息。</td></tr>";
      });
    });
  }

  function init() {
    api("GET", "me").then(function (me) {
      state.me = me;
      $("user").textContent = me.username + (me.isAdmin ? "（管理员）" : "（普通用户）");
      if (!me.isAdmin) {
        $("btn-new-db").classList.add("hidden");
        $("btn-backup").classList.add("hidden");
        $("btn-new-account").classList.add("hidden");
        $("btn-my-password").classList.remove("hidden");
        $("settings").classList.add("hidden");
      }
      refreshAll();
      state.refreshTimer = setInterval(refreshAll, 15000);
    }).catch(function (e) { toast(e.message, true); });

    $("btn-new-db").onclick = openNewDatabase;
    $("btn-backup").onclick = function () {
      api("POST", "backups").then(function () { toast("已开始备份"); refreshAll(); }).catch(function (e) { toast(e.message, true); });
    };
    $("btn-password").onclick = changePassword;
    $("btn-backup-dir").onclick = function () {
      var self = this;
      self.disabled = true;
      api("POST", "backup/dir", { path: $("backup-dir").value }).then(function (info) {
        renderBackupDir(info);
        toast(info.state === "unauthorized" ? "已保存，请先在飞牛的应用设置里授权这个文件夹" : info.state === "error" ? info.error : "已保存");
        setTimeout(refreshAll, 5000);
      }).catch(function (e) { toast(e.message, true); }).then(function () { self.disabled = false; });
    };
    $("btn-new-account").onclick = function () {
      openAccountForm("新建达芬奇账号", "创建后把账号和密码告诉成员，他们在达芬奇里用它登录。", { create: true });
    };
    $("btn-my-password").onclick = function () {
      openAccountForm("设置我的达芬奇密码", "在达芬奇里用账号 <b>" + esc(state.me.username) + "</b> 和这个密码登录。",
                      { fixedName: true, name: state.me.username });
    };
    $("users").onclick = function (e) {
      var btn = e.target.closest("button[data-act]");
      if (!btn || !state.me) return;
      var name = btn.getAttribute("data-name"), act = btn.getAttribute("data-act");
      if (act === "pw") {
        openAccountForm("修改密码", "账号 <b>" + esc(name) + "</b> 的密码会被替换，成员需要用新密码重新连接达芬奇。", { fixedName: true, name: name });
      } else if (act === "block") {
        confirmDialog("停用账号", "<span class='warn'>停用后 <b>" + esc(name) + "</b> 将无法连接项目服务器，现有连接会被断开。</span>", "停用", function () {
          return api("POST", "users/block", { name: name, blocked: true }).then(function () { toast("已停用 " + name); setTimeout(refreshAll, 1500); });
        });
      } else if (act === "unblock") {
        setBlocked(name, false);
      } else if (act === "del") {
        if (!state.me.isAdmin) return;
        confirmDialog("删除账号", "<span class='warn'>将删除账号 <b>" + esc(name) + "</b> 及其全部项目库权限，现有连接会被断开。此操作无法撤销。</span>", "删除", function () {
          return api("DELETE", "users/" + encodeURIComponent(name)).then(function () { toast("已删除 " + name); setTimeout(refreshAll, 1500); });
        });
      }
    };
    $("backups").onclick = function (e) {
      var btn = e.target.closest("button[data-act='restore']");
      if (!btn || !state.me || !state.me.isAdmin) return;
      openRestore({ file: btn.getAttribute("data-file"), db: btn.getAttribute("data-db"),
                    time: parseInt(btn.getAttribute("data-time"), 10) || 0, size: parseInt(btn.getAttribute("data-size"), 10) || 0 });
    };
    $("databases").onclick = function (e) {
      var btn = e.target.closest("button[data-act]");
      if (!btn) return;
      var name = btn.getAttribute("data-name");
      if (btn.getAttribute("data-act") === "acl") {
        var lib = null;
        api("GET", "databases").then(function (data) {
          lib = data.databases.filter(function (x) { return x.name === name; })[0];
          if (lib) openLibraryAcl(lib);
        }).catch(function (e) { toast(e.message, true); });
        return;
      }
      if (btn.getAttribute("data-act") === "projects") { openProjects(name); return; }
      if (!state.me.isAdmin) { toast("需要管理员权限", true); return; }
      confirmDialog("删除项目库", "<span class='warn'>将永久删除 <b>" + esc(name) + "</b> 及其中的全部项目，正在连接的达芬奇会被断开。此操作无法撤销。</span>", "删除", function () {
        return api("DELETE", "databases/" + encodeURIComponent(name)).then(function () { toast("已删除 " + name); refreshAll(); });
      });
    };
  }

  init();
})();
