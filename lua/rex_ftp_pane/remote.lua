-- What the panel does: connecting, listing, transfers, sync, upload on save.
-- `st` is one pane's state; it holds the pane's `self`.
local U = require("rex_ftp_pane.util")
local store = require("rex_ftp_pane.store")
local proc = require("rex_ftp_pane.proc")
local lftp = require("rex_ftp_pane.lftp")
local M = {}

local q, qp = lftp.q, lftp.qp
local join, basename, dirname = U.join, U.basename, U.dirname

local LIST_TIMEOUT = 45
local XFER_TIMEOUT = 2 * 60 * 60
local POLL = 2

local function alive(st, c)
  return c == nil or st.conn == c
end

local function push(t, v)
  t[#t + 1] = v
end

function M.status(st, msg, tone)
  st.msg, st.tone = msg, tone
  st.self:redraw()
end
local status = M.status

local function log(st, text)
  for l in text:gmatch("[^\r\n]+") do
    if not l:find("^%s*%d+%s+<%-?%d+>%s") then
      push(st.log, l)
    end
  end
  while #st.log > 300 do
    table.remove(st.log, 1)
  end
end

-- A yes/no question; `yes` or `no` follows the answer. Questions queue up.
local function ask(st, title, confirm, yes, no, message)
  push(st.asks, { title = title, message = message, confirm = confirm, yes = yes, no = no })
  st.self:redraw()
end
M.ask = ask

function M.answer(st, yes)
  local a = table.remove(st.asks, 1)
  if a then
    local fn = yes and a.yes or (not yes and a.no)
    if fn then
      fn()
    end
  end
  st.self:redraw()
end

-- lftp.run, but an unknown SFTP host key asks to trust it and retries.
local function run(st, h, pw, cmds, timeout, cb, on_line)
  local cur
  local stopped = false
  local proxy = {
    stop = function()
      stopped = true
      if cur then
        cur.stop()
      end
    end,
  }
  cur = lftp.run(st, h, pw, cmds, timeout, function(r)
    if not r.hostkey then
      cb(r)
      return
    end
    local id = h.host .. ":" .. (h.port or 22)
    local function retry(trusted, msg)
      if trusted and not stopped then
        cur = lftp.run(st, h, pw, cmds, timeout, cb, on_line)
      else
        r.message = msg or r.message
        cb(r)
      end
    end
    if st.keywait[id] then
      push(st.keywait[id], retry)
      return
    end
    st.keywait[id] = { retry }
    local function finish(trusted, msg)
      local waiting = st.keywait[id] or {}
      st.keywait[id] = nil
      for _, f in ipairs(waiting) do
        f(trusted, msg)
      end
    end
    lftp.check_key(st, h, function(info)
      if info.changed then
        finish(false, "Host key changed for " .. h.host .. ". Check with the server admin, then remove the old key from " .. info.changed)
      elseif not info.lines then
        finish(false)
      else
        ask(st, "Trust " .. h.host .. "?", "Trust", function()
          if lftp.trust(info.lines) then
            finish(true)
          else
            finish(false, "Couldn't save the host key")
          end
        end, function()
          finish(false, "Host key not trusted")
        end, "First connection to this server. Check its key fingerprint:\n" .. (info.fingerprint or "unknown"))
      end
    end)
  end, on_line)
  return proxy
end

function M.xfer_text(x)
  local parts = { x.label }
  local pct = x.pct and (" " .. x.pct .. "%") or ""
  if x.current then
    if x.label:sub(-#x.current - 1) == " " .. x.current then
      parts[1] = x.label .. pct
    else
      push(parts, x.current .. pct)
    end
  end
  if x.files > 1 then
    push(parts, x.files .. " files")
  end
  local secs = math.floor((U.now_ms() - x.started) / 1000)
  if secs >= 60 then
    push(parts, string.format("%dm %02ds", math.floor(secs / 60), secs % 60))
  elseif secs >= 1 then
    push(parts, secs .. "s")
  end
  return table.concat(parts, " · ")
end

local function xfer_tick(st, x)
  if x.done then
    return
  end
  local f = x.current and x.meta[x.current]
  x.pct = nil
  if f and f.size and f.size > 0 then
    local s = rex.fs.stat(dirname(f.dest) .. "/.in." .. basename(f.dest))
    if s then
      x.pct = math.min(99, math.floor(s.size * 100 / f.size))
    end
  end
  st.self:redraw()
  st.self:after(1, function()
    xfer_tick(st, x)
  end)
end

-- Runs lftp commands for the connected host, tracking a busy label. `meta`
-- maps a file name lftp reports to its local path and size, which turns the
-- job into a transfer that shows progress and can be stopped.
local function job(st, label, cmds, timeout, done, meta)
  local c = st.conn
  if not c then
    return
  end
  st.jobs = st.jobs + 1
  st.active[label] = (st.active[label] or 0) + 1
  status(st, label .. "…", "pending")
  local x
  if meta then
    x = { label = label, meta = meta, files = 0, started = U.now_ms() }
    push(st.xfers, x)
  end
  local handle = run(st, c.h, store.password(c.h.id), cmds, timeout, function(r)
    st.jobs = st.jobs - 1
    st.active[label] = st.active[label] > 1 and st.active[label] - 1 or nil
    if x then
      x.done = true
      for i, other in ipairs(st.xfers) do
        if other == x then
          table.remove(st.xfers, i)
          break
        end
      end
    end
    if r.out ~= "" and label ~= "Listing" then
      log(st, r.out)
    end
    if r.cancelled then
      status(st, label .. ": stopped", "warning")
    elseif not r.ok then
      log(st, r.err)
      status(st, label .. " failed: " .. r.message, "error")
    else
      status(st, label .. ": done", "success")
    end
    if done then
      done(r, c)
    end
  end, x and function(line)
    local name = line:match("^Transferring file [`‘']*(.-)'$")
    if name then
      x.current = name
      x.files = x.files + 1
    end
  end)
  if x then
    x.handle = handle
    st.self:after(1, function()
      xfer_tick(st, x)
    end)
  end
end

function M.stop(st)
  for _, x in ipairs(st.xfers) do
    if x.handle then
      x.handle.stop()
    end
  end
end

local function save_place(st)
  local c = st.conn
  st.self.state.host = c and c.h.id or nil
  st.self.state.cwd = c and c.cwd or nil
end

function M.list(st, dir, keep_msg)
  local c = st.conn
  if not c then
    return
  end
  local msg, tone = st.msg, st.tone
  c.listing = (c.listing or 0) + 1
  local rev = c.listing
  c.loading = true
  job(st, "Listing", { "cd " .. qp(dir), lftp.LIST }, LIST_TIMEOUT, function(r)
    if not alive(st, c) or c.listing ~= rev then
      return
    end
    c.loading = false
    if r.ok then
      if c.cwd ~= dir then
        st.ui.browse = nil
        st.ui.filter = nil
        st.ui.came_from = U.child_toward(dir, c.cwd)
      end
      c.cwd = dir
      c.entries = lftp.parse_list(r.out)
      c.err = nil
      if keep_msg then
        status(st, msg, tone)
      else
        status(st, U.plural(#c.entries, "item", "items") .. " in " .. dir)
      end
      save_place(st)
    else
      c.err = r.message
    end
  end)
end
local list = M.list

local function relist(st, c)
  if alive(st, c) then
    list(st, c.cwd, true)
  end
end

local function scratch_dir(h)
  return store.dir .. "/edit/" .. h.id
end

local function scratch_for(h, remote)
  return join(scratch_dir(h), (remote:gsub("^~", "home"):gsub("^/+", "")))
end

-- The local copy of a remote file: the mapped one, or one opened from here.
local function local_copy(c, remote)
  local p = U.local_for(c.h, remote)
  if not p then
    local s = scratch_for(c.h, remote)
    p = c.scratch[s] and s
  end
  return p
end

local function batch_label(verb, es)
  return verb .. " " .. (#es == 1 and es[1].name or #es .. " items")
end

-- What each remote file looked like when you last downloaded or uploaded it,
-- so an upload can tell whether someone changed it on the server since.
local function known_all(h)
  return store.get("known:" .. h.id) or {}
end

local function known_put(h, recs)
  if next(recs) == nil then
    return
  end
  local k = known_all(h)
  for r, v in pairs(recs) do
    k[r] = v
  end
  store.set("known:" .. h.id, k)
end

local STAT = 'recls -1d --classify -s --block-size=1 --date "--time-style=+<%s>"'

local function parse_stat(text)
  local out = {}
  for line in text:gmatch("[^\n]+") do
    local size, t, name = line:match("^%s*(%d+)%s+<(%-?%d+)>%s(.+)$")
    if size then
      out[(name:gsub("[@*=|]$", ""))] = { s = tonumber(size), t = tonumber(t) }
    end
  end
  return out
end

-- Uploads one file and prints how it looks on the server. Both run in one
-- session: looking later could take someone else's change for this upload.
local function put_cmds(cmds, from, to)
  push(cmds, "put " .. q(from) .. " -o " .. qp(to))
  push(cmds, "set cmd:fail-exit no")
  push(cmds, STAT .. " " .. qp(to))
  push(cmds, "set cmd:fail-exit yes")
end

local function remote_stat(st, h, paths, cb)
  local args = {}
  for _, p in ipairs(paths) do
    push(args, qp(p))
  end
  lftp.run(st, h, store.password(h.id), { "set cmd:fail-exit no", STAT .. " " .. table.concat(args, " ") }, LIST_TIMEOUT, function(r)
    cb(parse_stat(r.out), r)
  end)
end

-- Runs `go` unless a file in `pairs_` changed on the server since you last
-- had it; then asks first (the host's "Warn before overwriting" setting).
local function guard_then(st, h, pairs_, go, cancel)
  local base, check = known_all(h), {}
  if h.guard ~= false then
    for _, p in ipairs(pairs_) do
      if base[p[2]] then
        push(check, p[2])
      end
    end
  end
  if #check == 0 then
    go()
    return
  end
  remote_stat(st, h, check, function(now, r)
    if next(now) == nil and r.err ~= "" and not r.err:find("No such file", 1, true) then
      status(st, "Upload skipped: can't check the server: " .. r.message, "error")
      if cancel then
        cancel()
      end
      return
    end
    local changed = {}
    for _, p in ipairs(check) do
      local b, n = base[p], now[p]
      if n and (n.s ~= b.s or n.t ~= b.t) then
        push(changed, basename(p))
      end
    end
    if #changed == 0 then
      go()
      return
    end
    local what = #changed == 1 and changed[1] or #changed .. " files"
    ask(st, "Overwrite " .. what .. "?", "Overwrite", go, function()
      status(st, "Upload skipped: " .. what .. " changed on the server", "warning")
      if cancel then
        cancel()
      end
    end, "Changed on the server since you last downloaded it. This replaces it with your local copy.")
  end)
end

local function split_run(st, command, direction, interactive)
  local _, err = rex.session.new_split({
    anchor_id = st.self.id,
    direction = direction,
    side = "after",
    ratio = 0.5,
    focus = true,
    layout = rex.layout.block({
      flavor = "com.superlogical.terminal.shell",
      options = { command = command, interactive = interactive },
    }),
  })
  if err then
    status(st, "Can't open a split: " .. (type(err) == "table" and err.message or tostring(err)), "error")
    return false
  end
  return true
end

M.EDITOR = "${VISUAL:-${EDITOR:-vi}}"

-- How files open: a shell command that gets the path as its last argument, run
-- in a split or not. The panel's setting wins over `open` in init.lua.
function M.opener()
  local saved = store.get("open")
  if type(saved) == "table" and type(saved.cmd) == "string" then
    return saved
  end
  local open = (rex.settings or {}).open
  if type(open) == "table" and #open > 0 then
    if #open == 1 and open[1]:find("^[%w_./-]+$") then
      return { cmd = open[1], split = false }
    end
    local words = {}
    for _, w in ipairs(open) do
      push(words, U.sq(w))
    end
    return { cmd = table.concat(words, " "), split = false }
  end
  return { cmd = M.EDITOR, split = true }
end

-- Which of `names` are installed, as a set.
function M.installed(names)
  local argv = { "/bin/sh", "-c", 'for c; do command -v "$c" >/dev/null && echo "$c"; done; :', "sh" }
  for _, n in ipairs(names) do
    push(argv, n)
  end
  local r = rex.exec(argv, { timeout = 5, env = { PATH = rex.exec.login_path() } })
  local out = {}
  for n in ((r and r.stdout) or ""):gmatch("[^\n]+") do
    out[n] = true
  end
  return out
end

local function open_file(st, path)
  local o = M.opener()
  if o.split then
    return split_run(st, { "/bin/sh", "-c", "exec " .. o.cmd .. ' "$1"', "sh", path }, "horizontal", true)
  end
  local r, err = rex.exec({ "/bin/sh", "-c", o.cmd .. ' "$1"', "sh", path }, { timeout = 10, env = { PATH = rex.exec.login_path() } })
  if not r or not r.ok then
    local why = not r and tostring(err) or (r.timed_out and "it didn't return; for a terminal editor, choose one that opens in a split") or (r.stderr:match("[^\r\n]+") or "exit " .. r.code)
    status(st, "Can't open with " .. o.cmd .. ": " .. why, "error")
    return false
  end
  return true
end

function M.download(st, es, open_after)
  local c = st.conn
  local h = c.h
  local cmds, files, meta, incoming = {}, {}, {}, {}
  for _, e in ipairs(es) do
    local remote = join(c.cwd, e.name)
    local dest = U.local_for(h, remote)
    if e.kind == "dir" then
      if not dest then
        status(st, "Set a local folder for this host to download folders", "warning")
        return
      end
      rex.fs.mkdir(dest)
      push(cmds, "mirror --verbose=1 " .. M.exclude_args(h) .. " " .. qp(remote) .. " " .. q(dest))
      push(incoming, dest .. "/")
    else
      dest = dest or scratch_for(h, remote)
      rex.fs.mkdir(dirname(dest))
      push(cmds, "echo " .. q("Transferring file `" .. e.name .. "'"))
      push(cmds, "get " .. qp(remote) .. " -o " .. q(dest))
      meta[e.name] = { dest = dest, size = e.size }
      push(files, { dest, remote, e.size and e.mtime and { s = e.size, t = e.mtime } })
      push(incoming, dest)
    end
  end
  if #cmds == 0 then
    return
  end
  open_after = open_after and #es == 1 and #files == 1
  for _, p in ipairs(incoming) do
    c.incoming[p] = (c.incoming[p] or 0) + 1
  end
  job(st, batch_label(open_after and "Opening" or "Downloading", es), cmds, XFER_TIMEOUT, function(r)
    for _, p in ipairs(incoming) do
      c.incoming[p] = c.incoming[p] > 1 and c.incoming[p] - 1 or nil
    end
    for _, f in ipairs(files) do
      c.fetched[f[1]] = rex.fs.stat(f[1])
    end
    if #files < #incoming then
      rex.fs.write(c.stamp, "")
    end
    if not r.ok then
      for _, f in ipairs(files) do
        rex.fs.remove(dirname(f[1]) .. "/.in." .. basename(f[1]))
      end
      return
    end
    local recs = {}
    for _, f in ipairs(files) do
      if U.under(f[1], scratch_dir(h)) then
        c.scratch[f[1]] = f[2]
      end
      if f[3] then
        recs[f[2]] = f[3]
      end
    end
    known_put(h, recs)
    if open_after and open_file(st, files[1][1]) then
      if h.auto then
        status(st, "Opened " .. es[1].name .. ". Saves upload on their own", "success")
      else
        status(st, "Opened " .. es[1].name .. ". Turn on Upload on save (E) to send edits back")
      end
    end
  end, meta)
end

function M.exclude_args(h)
  local parts = {}
  for _, g in ipairs(U.excludes(h)) do
    push(parts, "--exclude-glob " .. q(g))
  end
  return table.concat(parts, " ")
end

local function upload_cmds(pairs_)
  local cmds, dirs = { "set cmd:fail-exit no" }, {}
  for _, p in ipairs(pairs_) do
    local d = dirname(p[2])
    if not dirs[d] and d ~= "." and d ~= "~" and d ~= "/" and d ~= "" then
      dirs[d] = true
      push(cmds, "mkdir -p -f " .. qp(d))
    end
  end
  push(cmds, "set cmd:fail-exit yes")
  for _, p in ipairs(pairs_) do
    push(cmds, "echo " .. q("Transferring file `" .. basename(p[2]) .. "'"))
    put_cmds(cmds, p[1], p[2])
  end
  return cmds
end

-- `pairs_` are { local, remote } files, `folders` the same for whole folders.
local function send(st, label, pairs_, folders)
  local c = st.conn
  local cmds = #pairs_ > 0 and upload_cmds(pairs_) or {}
  for _, f in ipairs(folders) do
    push(cmds, "mirror -R --verbose=1 " .. M.exclude_args(c.h) .. " " .. q(f[1]) .. " " .. qp(f[2]))
  end
  job(st, label, cmds, XFER_TIMEOUT, function(r)
    known_put(c.h, parse_stat(r.out))
    relist(st, c)
  end, {})
end

function M.upload(st, es)
  local c = st.conn
  local pairs_, folders, missing = {}, {}, {}
  for _, e in ipairs(es) do
    local remote = join(c.cwd, e.name)
    local src = local_copy(c, remote)
    if not src or not store.exists(src) then
      push(missing, e.name)
    else
      push(e.kind == "dir" and folders or pairs_, { src, remote })
    end
  end
  if #missing > 0 then
    local what = #missing == 1 and missing[1] or #missing .. " items"
    status(st, "No local copy of " .. what .. (U.local_root(c.h) and "" or ". Set a local folder for this host (E)"), "warning")
    return
  end
  guard_then(st, c.h, pairs_, function()
    if alive(st, c) then
      send(st, batch_label("Uploading", es), pairs_, folders)
    end
  end)
end

-- Files picked on the Mac go into the folder you're in.
function M.upload_new(st, paths)
  local c = st.conn
  if not c then
    return
  end
  local existing = {}
  for _, e in ipairs(c.entries) do
    existing[e.name] = true
  end
  local pairs_, folders, names, clash = {}, {}, {}, {}
  for _, p in ipairs(paths) do
    p = p:gsub("/+$", "")
    local s = p ~= "" and rex.fs.stat(p)
    if s then
      local name = basename(p)
      push(s.kind == "directory" and folders or pairs_, { p, join(c.cwd, name) })
      push(names, name)
      if existing[name] then
        push(clash, name)
      end
    end
  end
  if #names == 0 then
    status(st, "Nothing to upload", "warning")
    return
  end
  local cwd = c.cwd
  local function go()
    if alive(st, c) then
      send(st, "Uploading " .. (#names == 1 and names[1] or #names .. " items"), pairs_, folders)
    end
  end
  if #clash > 0 then
    local what = #clash == 1 and clash[1] or #clash .. " items"
    ask(st, "Replace " .. what .. "?", "Replace", go, function()
      status(st, "Upload cancelled")
    end, "Already in " .. cwd .. " on the server.")
  else
    go()
  end
end

local function osascript(st, lines, arg, cb)
  local argv = { "/usr/bin/osascript" }
  for _, l in ipairs(lines) do
    push(argv, "-e")
    push(argv, l)
  end
  push(argv, arg)
  local ok, err = proc.run(st, argv, { timeout = 600 }, cb)
  if not ok then
    status(st, "Can't open the file picker: " .. tostring(err), "error")
  end
  return ok
end

local CHOOSE_FILES = {
  "on run argv",
  'set picked to choose file with prompt "Upload to the server" with multiple selections allowed',
  'set out to ""',
  "repeat with f in picked",
  "set out to out & POSIX path of f & linefeed",
  "end repeat",
  "return out",
  "end run",
}

function M.pick_upload(st)
  local c = st.conn
  if c.picking then
    return
  end
  c.picking = osascript(st, CHOOSE_FILES, nil, function(r)
    c.picking = nil
    if r.status == 0 and alive(st, c) then
      local paths = {}
      for line in r.stdout:gmatch("[^\r\n]+") do
        push(paths, line)
      end
      M.upload_new(st, paths)
    end
  end)
end

local CHOOSE_FOLDER = {
  "on run argv",
  "set p to item 1 of argv",
  "try",
  "set d to (POSIX file p) as alias",
  'return POSIX path of (choose folder with prompt "Local folder for FTP Pane" default location d)',
  "on error number n",
  "if n is -128 then error number -128",
  "end try",
  'return POSIX path of (choose folder with prompt "Local folder for FTP Pane")',
  "end run",
}

function M.pick_local(st, current, cb)
  local start = U.expand_local(current)
  if start == "" or not store.exists(start) then
    start = U.home()
  end
  return osascript(st, CHOOSE_FOLDER, start, function(r)
    local path = r.status == 0 and U.trim(r.stdout)
    if path and path ~= "" then
      cb(U.short_local(#path > 1 and path:gsub("/+$", "") or path))
    else
      cb(nil)
    end
  end)
end

local function good_name(st, name)
  if name == "" then
    return false
  end
  if name:find("[/%c]") or name == "." or name == ".." then
    status(st, "That name can't be used", "warning")
    return false
  end
  return true
end

local function taken(st, name)
  for _, e in ipairs(st.conn.entries) do
    if e.name == name then
      status(st, name .. " already exists", "warning")
      return true
    end
  end
  return false
end

function M.rename(st, from, to)
  local c = st.conn
  to = U.trim(to)
  if to == from or not good_name(st, to) or taken(st, to) then
    return
  end
  job(st, "Renaming " .. from, { "mv " .. qp(join(c.cwd, from)) .. " " .. qp(join(c.cwd, to)) }, LIST_TIMEOUT, function()
    relist(st, c)
  end)
end

function M.make_dir(st, name)
  local c = st.conn
  name = U.trim(name)
  if not good_name(st, name) or taken(st, name) then
    return
  end
  job(st, "Creating " .. name, { "mkdir " .. qp(join(c.cwd, name)) }, LIST_TIMEOUT, function()
    relist(st, c)
  end)
end

function M.make_file(st, name)
  local c = st.conn
  name = U.trim(name)
  if not good_name(st, name) or taken(st, name) then
    return
  end
  local empty = store.dir .. "/empty"
  rex.fs.write(empty, "")
  local remote = join(c.cwd, name)
  local cmds = { "set cmd:fail-exit yes" }
  put_cmds(cmds, empty, remote)
  job(st, "Creating " .. name, cmds, LIST_TIMEOUT, function(r)
    known_put(c.h, parse_stat(r.out))
    if r.ok and alive(st, c) then
      M.download(st, { { name = name, kind = "file" } }, true)
    end
    relist(st, c)
  end)
end

function M.delete(st, es)
  local c = st.conn
  local cmds = {}
  for _, e in ipairs(es) do
    push(cmds, (e.kind == "dir" and "rm -r " or "rm ") .. qp(join(c.cwd, e.name)))
  end
  job(st, batch_label("Deleting", es), cmds, XFER_TIMEOUT, function()
    relist(st, c)
  end)
end

-- Fetches the server's copy beside the local one and shows a unified diff.
function M.compare_local(st, e)
  local c = st.conn
  if e.kind ~= "file" then
    status(st, "Compare works on files", "warning")
    return
  end
  local remote = join(c.cwd, e.name)
  local src = local_copy(c, remote)
  if not src or not store.exists(src) then
    status(st, "No local copy of " .. e.name, "warning")
    return
  end
  local dir = store.dir .. "/compare/" .. c.h.id
  rex.fs.mkdir(dir)
  local tmp = dir .. "/" .. e.name
  job(st, "Comparing " .. e.name, { "get " .. qp(remote) .. " -o " .. q(tmp) }, XFER_TIMEOUT, function(r)
    if not r.ok then
      return
    end
    local d = rex.exec({ "/usr/bin/diff", "-q", src, tmp }, { timeout = 20 })
    if d and d.code == 0 then
      status(st, e.name .. ": same as your local copy", "success")
    elseif d and d.code == 1 then
      local script = '/usr/bin/diff -u --color=always --label "local: $1" --label "remote: $3" "$1" "$2" | less -R'
      if split_run(st, { "/bin/sh", "-c", script, "sh", src, tmp, remote }, "horizontal") then
        status(st, "Compared " .. e.name .. " (local → remote)")
      end
    else
      status(st, "Compare failed: " .. (d and d.stderr:match("[^\n]+") or "diff error"), "error")
    end
  end)
end

function M.open_local(st, e)
  local c = st.conn
  local path = local_copy(c, join(c.cwd, e.name))
  if path and e.kind ~= "dir" and store.exists(path) then
    open_file(st, path)
  else
    status(st, "No local copy of " .. e.name .. ". Download it first", "warning")
  end
end

function M.activate(st, e)
  if e.kind == "file" then
    M.download(st, { e }, true)
  else
    list(st, join(st.conn.cwd, e.name))
  end
end

function M.sync(st, dir, dry)
  local c = st.conn
  local h = c.h
  local lr = U.local_root(h)
  if not lr then
    status(st, "Set a local folder for this host first (E)", "warning")
    return
  end
  rex.fs.mkdir(lr)
  local flags = "--verbose=1 " .. (dry and "--dry-run " or "") .. M.exclude_args(h)
  local down = dir == "down"
  local cmd, label
  if down then
    cmd = "mirror " .. flags .. " " .. qp(U.rroot(h)) .. " " .. q(lr)
    label = dry and "Compare (remote → local)" or "Download all"
  else
    cmd = "mirror -R --only-newer " .. flags .. " " .. q(lr) .. " " .. qp(U.rroot(h))
    label = dry and "Compare (local → remote)" or "Upload all"
  end
  if st.active[label] then
    return
  end
  log(st, "— " .. label .. " —")
  local guard = down and not dry and lr .. "/"
  if guard then
    c.incoming[guard] = (c.incoming[guard] or 0) + 1
  end
  job(st, label, { cmd }, XFER_TIMEOUT, function(r)
    if guard then
      c.incoming[guard] = c.incoming[guard] > 1 and c.incoming[guard] - 1 or nil
      rex.fs.write(c.stamp, "")
    end
    if dry and r.ok then
      local n = 0
      for line in r.out:gmatch("[^\r\n]+") do
        if line:find("Transferring", 1, true) or line:find("Making directory", 1, true) then
          n = n + 1
        end
      end
      st.compared[dir] = n
      if st.compared.down and st.compared.up then
        local a, b = st.compared.down, st.compared.up
        status(st, "To download: " .. a .. " · to upload: " .. b .. " (see log)", a + b > 0 and "warning" or "success")
      end
    elseif not dry and r.ok and not down then
      relist(st, c)
    end
  end, not dry and {} or nil)
end

function M.compare_all(st)
  st.compared = {}
  st.ui.show_log = true
  M.sync(st, "down", true)
  M.sync(st, "up", true)
end

local WATCH = [[
stamp="$1"; shift
[ -f "$stamp" ] || { touch "$stamp"; exit 0; }
touch "$stamp.new"
for d in "$@"; do
  [ -d "$d" ] && find "$d" -type f -newer "$stamp" ! -name ".in.*" ! -path "*/.git/*" ! -path "*/node_modules/*" 2>/dev/null
done
mv "$stamp.new" "$stamp"
]]

local function changed_files(st, c, out)
  local todo = {}
  local lr = U.local_root(c.h)
  for path in out:gmatch("[^\r\n]+") do
    -- A file still as the download left it isn't an edit.
    local was, is = c.fetched[path], rex.fs.stat(path)
    local busy = not is or (was and was.mtime == is.mtime and was.size == is.size)
    for p in pairs(c.incoming) do
      busy = busy or path == p or (p:sub(-1) == "/" and path:sub(1, #p) == p)
    end
    local remote = not busy and (c.scratch[path] or U.remote_for(c.h, path))
    if remote and not U.excluded(c.h, lr and U.under(path, lr) or basename(path)) then
      push(todo, { path, remote })
    end
  end
  return todo
end

local function watch(st, c)
  if not alive(st, c) then
    return
  end
  local h = c.h
  local function again()
    st.self:after(POLL, function()
      watch(st, c)
    end)
  end
  local argv = { "/bin/sh", "-c", WATCH, "sh", c.stamp }
  local lr = U.local_root(h)
  push(argv, lr)
  if next(c.scratch) then
    push(argv, scratch_dir(h))
  end
  if not h.auto or c.pushing or #argv == 5 then
    again()
    return
  end
  local ok = proc.run(st, argv, { timeout = 20 }, function(r)
    if not alive(st, c) then
      return
    end
    again()
    local todo = changed_files(st, c, r.stdout)
    if #todo == 0 then
      return
    end
    c.pushing = true
    local names = {}
    for _, p in ipairs(todo) do
      push(names, basename(p[1]))
    end
    local what = #names <= 3 and table.concat(names, ", ") or #names .. " files"
    guard_then(st, h, todo, function()
      if not alive(st, c) then
        return
      end
      log(st, "Upload on save: " .. table.concat(names, ", "))
      job(st, "Uploading " .. what, upload_cmds(todo), XFER_TIMEOUT, function(res)
        c.pushing = false
        known_put(h, parse_stat(res.out))
        if res.ok then
          status(st, "Uploaded " .. what, "success")
        end
      end, {})
    end, function()
      c.pushing = false
    end)
  end)
  if not ok then
    again()
  end
end

function M.connect(st, h, cwd)
  st.conn = {
    h = h,
    cwd = cwd or U.rroot(h),
    entries = {},
    loading = true,
    fetched = {},
    incoming = {},
    scratch = {},
    stamp = store.dir .. "/stamp-" .. h.id .. "-" .. st.self.id:gsub("%W", ""),
  }
  st.screen = "browse"
  st.log = {}
  st.ui.browse = nil
  st.ui.filter = nil
  st.self:set_title("FTP · " .. (h.name or h.host))
  save_place(st)
  rex.fs.remove(st.conn.stamp)
  list(st, st.conn.cwd)
  watch(st, st.conn)
end

function M.mark_used(h)
  h.used = os.time()
  store.save_hosts(store.hosts())
end

function M.disconnect(st)
  if st.conn then
    rex.fs.remove(st.conn.stamp)
  end
  st.conn = nil
  st.screen = "hosts"
  st.self:set_title("FTP")
  save_place(st)
  status(st, nil)
end

-- The subfolders of `dir`, for the folder picker and path completion.
function M.folders(st, h, pw, dir, cb)
  run(st, h, pw, { "cd " .. qp(dir), lftp.LIST }, LIST_TIMEOUT, function(r)
    local dirs = {}
    for _, e in ipairs(r.ok and lftp.parse_list(r.out) or {}) do
      if e.kind ~= "file" then
        push(dirs, e)
      end
    end
    table.sort(dirs, function(a, b)
      local x, y = a.name:lower(), b.name:lower()
      return x == y and a.name < b.name or x < y
    end)
    cb(dirs, not r.ok and r.message or nil)
    st.self:redraw()
  end)
end

local ASKPASS = store.dir .. "/askpass.sh"
local ASKPASS_SCRIPT = [[#!/bin/sh
ask() {
  printf '%s' "$1" > /dev/tty
  [ "$2" = secret ] && stty -echo < /dev/tty
  IFS= read -r a < /dev/tty
  [ "$2" = secret ] && { stty echo < /dev/tty; printf '\n' > /dev/tty; }
  printf '%s\n' "$a"
}
case "$1" in
  *assword:*)
    if [ -n "$FTP_PANE_MARK" ] && [ ! -e "$FTP_PANE_MARK" ]; then
      : > "$FTP_PANE_MARK"
      line=$(/usr/bin/security find-generic-password -s "$FTP_PANE_SERVICE" -a "$FTP_PANE_HOST" -g 2>&1 >/dev/null | grep '^password: ')
      case "$line" in
        'password: 0x'*) hex=${line#password: 0x}; printf '%s' "${hex%% *}" | /usr/bin/xxd -r -p; echo; exit 0 ;;
        'password: "'*) pw=${line#password: \"}; printf '%s\n' "${pw%\"}"; exit 0 ;;
      esac
    fi
    ask "$1" secret
    ;;
  *) ask "$1" ;;
esac
]]

-- A shell line that logs in over ssh and lands in `cwd`. The first password
-- prompt gets the Keychain password; anything else asks in the terminal.
function M.ssh_command(h, cwd)
  local sq = U.sq
  local dir = sq(cwd)
  if cwd == "~" then
    dir = "~"
  elseif cwd:sub(1, 2) == "~/" then
    dir = "~/" .. sq(cwd:sub(3))
  end
  local target = (h.user or "") ~= "" and h.user .. "@" .. h.host or h.host
  local known = 'UserKnownHostsFile=~/.ssh/known_hosts "' .. lftp.known_hosts .. '"'
  return table.concat({
    'm="$(mktemp -u "${TMPDIR:-/tmp}/ftp-pane.XXXXXX")";',
    "SSH_ASKPASS=" .. sq(ASKPASS),
    "SSH_ASKPASS_REQUIRE=force",
    "FTP_PANE_SERVICE=" .. sq(store.service),
    "FTP_PANE_HOST=" .. sq(h.id),
    'FTP_PANE_MARK="$m"',
    "ssh -t -o " .. sq(known) .. " -p " .. (h.port or 22) .. " -- " .. sq(target),
    sq("cd " .. dir .. ' && exec "$SHELL" -l') .. ';',
    's=$?; rm -f "$m"; [ $s -eq 0 ] || { printf "\\n[ssh ended with status %s, press Return]" $s; read -r _; }',
  }, " ")
end

function M.ssh(st)
  local c = st.conn
  if c.h.proto ~= "sftp" then
    status(st, "SSH needs an SFTP host", "warning")
    return
  end
  local ok, err = rex.fs.write(ASKPASS, ASKPASS_SCRIPT)
  local r = ok and rex.exec({ "/bin/chmod", "700", ASKPASS }, { timeout = 5 })
  if not r or not r.ok then
    status(st, "Couldn't write the SSH password helper" .. (err and ": " .. err or ""), "error")
    return
  end
  split_run(st, { "/bin/sh", "-c", M.ssh_command(c.h, c.cwd) }, "vertical")
end

function M.test(st, h, pw, cb)
  run(st, h, pw, { "cd " .. qp(U.rroot(h)), "cls -1" }, LIST_TIMEOUT, function(r)
    local n = 0
    for _ in r.out:gmatch("[^\r\n]+") do
      n = n + 1
    end
    cb(r.ok, r.ok and "Connected. " .. U.plural(n, "item", "items") .. " in " .. U.rroot(h) or r.message)
    st.self:redraw()
  end)
end

return M
