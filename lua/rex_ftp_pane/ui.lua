-- Draws the panel in text cells and routes keys, clicks and pastes.
local U = require("rex_ftp_pane.util")
local store = require("rex_ftp_pane.store")
local R = require("rex_ftp_pane.remote")
local M = {}

local S = rex.tui.style
local text = rex.text

local plain = S({})
local bold = S({ bold = true })
local dim = S({ dim = true })
local accent = S({ fg = "cyan", bold = true })
local folder = S({ fg = "blue", bold = true })
local linkst = S({ fg = "magenta" })
local btn = S({ bg = { light = 253, dark = 238 } })
local btn_main = S({ fg = "black", bg = "cyan" })
local btn_off = S({ dim = true })
local picked = S({ bg = { light = 153, dark = 24 } })
local box = S({ bg = { light = 254, dark = 236 } })
local box_bold = S({ bg = { light = 254, dark = 236 }, bold = true })
local box_dim = S({ bg = { light = 254, dark = 236 }, dim = true })
local box_on = S({ bg = "cyan", fg = "black" })
local danger = S({ bg = "red", fg = "bright_white", bold = true })
local TONES = {
  error = S({ fg = "red" }),
  warning = S({ fg = "yellow" }),
  success = S({ fg = "green" }),
  pending = S({ fg = "cyan" }),
}

local function push(t, v)
  t[#t + 1] = v
end

local function cells(s, n, right)
  if n <= 0 then
    return ""
  end
  s = text.truncate(s, n)
  if right then
    return (" "):rep(n - text.width(s)) .. s
  end
  return text.pad(s, n)
end

-- The rectangle at x, y as its own frame, or nil when it doesn't fit.
local function sub(frame, x, y, w, h)
  w = math.min(w, frame.width - x + 1)
  h = math.min(h, frame.height - y + 1)
  if w < 1 or h < 1 or x < 1 or y < 1 then
    return nil
  end
  local f = frame
  if y > 1 then
    f = select(2, f:cut_top(y - 1))
  end
  if h < f.height then
    f = f:cut_top(h)
  end
  if x > 1 then
    f = select(2, f:cut_left(x - 1))
  end
  if w < f.width then
    f = f:cut_left(w)
  end
  return f
end

local function hit(st, x, y, w, h, fn)
  push(st.hits, { x = x, y = y, w = w, h = h, fn = fn })
end

-- Buttons left to right, wrapping. Each is { key, label, fn, off, main }.
-- Returns the first free row.
local function bar(st, frame, y, items)
  local x = 2
  for _, b in ipairs(items) do
    local key, label = b[1], b[2]
    local w = text.width(label) + 2 + (key and text.width(key) + 1 or 0)
    if x > 2 and x + w > frame.width then
      x, y = 2, y + 1
    end
    if y <= frame.height then
      local style = b.off and btn_off or (b.main and btn_main or btn)
      frame:print(x, y, style(" " .. (key and key .. " " or "") .. label .. " "))
      if not b.off then
        hit(st, x, y, w, 1, b[3])
      end
    end
    x = x + w + 1
  end
  return y + 1
end

local function bar_rows(width, items)
  local x, rows = 2, 1
  for _, b in ipairs(items) do
    local w = text.width(b[2]) + 2 + (b[1] and text.width(b[1]) + 1 or 0)
    if x > 2 and x + w > width then
      x, rows = 2, rows + 1
    end
    x = x + w + 1
  end
  return rows
end

local function draw_field(frame, x, y, w, field, secret)
  local f = sub(frame, x, y, w, 1)
  if not f then
    return
  end
  if secret then
    f:field(rex.tui.field({ text = ("•"):rep(text.width(field.text)) }))
  else
    f:field(field)
  end
end

---------------------------------------------------------------- selection

local function new_sel(id)
  return { set = id and { [id] = true } or {}, cursor = id, anchor = id, follow = id ~= nil, top = 1 }
end

local function index_of(rows, id)
  for i, r in ipairs(rows) do
    if r.id == id then
      return i
    end
  end
end

local function prune(s, rows)
  local keep = {}
  for _, r in ipairs(rows) do
    keep[r.id] = s.set[r.id]
  end
  s.set = keep
  if not index_of(rows, s.cursor) then
    s.cursor, s.anchor = nil, nil
  end
end

local function ids_of(s, rows)
  local out = {}
  for _, r in ipairs(rows) do
    if s.set[r.id] then
      push(out, r.id)
    end
  end
  if #out == 0 and s.cursor then
    push(out, s.cursor)
  end
  return out
end

local function extend_to(s, rows, i)
  local a = index_of(rows, s.anchor or s.cursor) or i
  s.set = {}
  for k = math.min(a, i), math.max(a, i) do
    s.set[rows[k].id] = true
  end
  s.anchor = rows[a].id
  s.cursor = rows[i].id
end

-- Plain moves select one row, unless rows were marked with Space or ⌘-click:
-- then the cursor moves and the marks stay.
local function move_to(s, rows, i, extend)
  if #rows == 0 then
    return
  end
  i = math.max(1, math.min(#rows, i))
  if extend then
    extend_to(s, rows, i)
  else
    s.cursor = rows[i].id
    if not s.marked then
      s.set = { [s.cursor] = true }
      s.anchor = s.cursor
    end
  end
  s.follow = true
end

local function toggle(s, id)
  if not s.marked then
    s.marked = true
    s.set = s.set[id] and { [id] = true } or s.set
  end
  s.set[id] = not s.set[id] or nil
  s.cursor, s.anchor = id, id
  if next(s.set) == nil then
    s.marked = false
  end
end

local function clear(s)
  local had = s.marked or next(s.set) ~= nil
  s.set, s.marked = {}, false
  return had
end

local STEP = { up = -1, k = -1, down = 1, j = 1, ["shift+up"] = -1, ["shift+down"] = 1, K = -1, J = 1 }

-- Movement and marking keys shared by every list. Returns true if handled.
local function list_key(s, rows, key, single)
  local at = index_of(rows, s.cursor)
  local extend = not single and (key:find("^shift%+") ~= nil or key == "J" or key == "K")
  local page = math.max(1, (s.height or 10) - 1)
  if STEP[key] then
    move_to(s, rows, at and at + STEP[key] or (STEP[key] > 0 and 1 or #rows), extend)
  elseif key == "pageup" or key == "ctrl+u" then
    move_to(s, rows, (at or 1) - page)
  elseif key == "pagedown" or key == "ctrl+d" then
    move_to(s, rows, (at or 1) + page)
  elseif key == "home" or key == "g" or key == "shift+home" then
    move_to(s, rows, 1, extend)
  elseif key == "end" or key == "G" or key == "shift+end" then
    move_to(s, rows, #rows, extend)
  elseif key == "space" and not single then
    if s.cursor then
      if s.marked then
        toggle(s, s.cursor)
      else
        s.marked, s.set, s.anchor = true, { [s.cursor] = true }, s.cursor
      end
      local i = index_of(rows, s.cursor)
      if i < #rows then
        s.cursor = rows[i + 1].id
      end
      s.follow = true
    end
  elseif (key == "a" or key == "cmd+a" or key == "ctrl+a") and not single then
    s.marked = true
    for _, r in ipairs(rows) do
      s.set[r.id] = true
    end
    s.cursor = s.cursor or (rows[1] and rows[1].id)
  else
    return false
  end
  return true
end

local DESC_FIRST = { used = true, mtime = true, size = true }

local function sort_by(st, name, col)
  local sorts = store.get("sorts") or {}
  local s = sorts[name]
  if s and s.col == col then
    s.dir = s.dir == "asc" and "desc" or "asc"
  else
    sorts[name] = { col = col, dir = DESC_FIRST[col] and "desc" or "asc" }
  end
  store.set("sorts", sorts)
end

local function sort_of(name)
  local s = (store.get("sorts") or {})[name]
  if s and s.col then
    return s
  end
  return name == "hosts" and { col = "used", dir = "desc" } or { col = "name", dir = "asc" }
end

local function sort_rows(rows, sort)
  local desc = sort.dir == "desc"
  table.sort(rows, function(a, b)
    if a.group ~= b.group then
      return a.group < b.group
    end
    local x, y = a.keys[sort.col], b.keys[sort.col]
    if x == y then
      if a.keys.name == b.keys.name then
        return a.id < b.id
      end
      return a.keys.name < b.keys.name
    end
    if desc then
      return x > y
    end
    return x < y
  end)
  return rows
end

-- A table with a header, in rows y..y+h-1. `cols` are { id, title, width,
-- right } where width 0 takes what's left. opts: sort, rows, empty, open(id),
-- menu(x, y), single.
local function draw_table(st, frame, y, h, s, cols, opts)
  local rows = opts.rows
  local width = frame.width - 2
  local fixed = 0
  for _, c in ipairs(cols) do
    fixed = fixed + (c.width > 0 and c.width + 2 or 0)
  end
  local widths = {}
  for i, c in ipairs(cols) do
    widths[i] = c.width > 0 and c.width or math.max(8, width - fixed)
  end

  local x = 2
  for i, c in ipairs(cols) do
    local on = opts.sort and opts.sort.col == c.id
    local label = c.title .. (on and (opts.sort.dir == "asc" and " ↑" or " ↓") or "")
    frame:print(x, y, (on and bold or dim)(cells(label, widths[i], c.right)))
    if opts.sort then
      hit(st, x, y, widths[i], 1, function()
        sort_by(st, opts.name, c.id)
      end)
    end
    x = x + widths[i] + 2
  end

  local height = math.max(1, h - 1)
  s.height = height
  if s.follow and s.cursor then
    local at = index_of(rows, s.cursor)
    if at then
      s.top = math.max(at - height + 1, math.min(s.top, at))
    end
    s.follow = false
  end
  s.top = math.max(1, math.min(s.top, #rows - height + 1))
  if #rows == 0 then
    frame:print(2, y + 1, dim(opts.empty or ""))
  end

  for line = 0, height - 1 do
    local row = rows[s.top + line]
    if not row then
      break
    end
    local ry = y + 1 + line
    local on = s.set[row.id]
    local parts = {}
    push(parts, (on and picked or plain)(s.cursor == row.id and "›" or " "))
    for i, c in ipairs(cols) do
      local style = i == 1 and row.style or (i > 1 and dim) or plain
      local value = cells(row.cells[c.id] or "", widths[i], c.right) .. (i < #cols and "  " or "")
      push(parts, (on and picked or style)(value))
    end
    frame:print(1, ry, unpack(parts))
    hit(st, 1, ry, frame.width, 1, function(ev)
      local mods = ev.mods or ""
      local now = U.now_ms()
      if ev.button == "right" then
        if not s.set[row.id] then
          s.marked, s.set, s.cursor, s.anchor = false, { [row.id] = true }, row.id, row.id
        end
        if opts.menu then
          opts.menu(ev.x, ev.y)
        end
      elseif not opts.single and mods:find("shift") then
        extend_to(s, rows, s.top + line)
      elseif not opts.single and (mods:find("cmd") or mods:find("super") or mods:find("ctrl")) then
        if not s.marked then
          s.marked = true
        end
        toggle(s, row.id)
      else
        local again = s.click == row.id and now - (s.clicked or 0) < 400
        s.marked, s.set, s.cursor, s.anchor = false, { [row.id] = true }, row.id, row.id
        s.click, s.clicked = row.id, now
        if again then
          s.click = nil
          opts.open(row.id)
        end
      end
    end)
  end
  st.wheel = function(dy)
    s.top = s.top + dy * 3
  end
end

---------------------------------------------------------------- overlays

local function draw_box(st, frame, w, lines, title)
  w = math.min(math.max(20, w), frame.width - 2)
  local h = math.min(#lines + 2, frame.height)
  local x = math.floor((frame.width - w) / 2) + 1
  local y = math.max(1, math.floor((frame.height - h) / 3) + 1)
  st.hits = {}
  st.wheel = nil
  local f = sub(frame, x, y, w, h)
  if not f then
    return nil
  end
  f:fill(box)
  f:print(2, 1, box_bold(cells(title, w - 2)))
  return f, x, y, w, h
end

local function draw_ask(st, frame)
  local a = st.asks[1]
  local w = math.min(64, frame.width - 2)
  local lines = {}
  for part in ((a.message or "") .. "\n"):gmatch("(.-)\n") do
    for _, l in ipairs(text.wrap(part, w - 2)) do
      push(lines, l)
    end
  end
  local body = #lines
  push(lines, "")
  push(lines, "")
  local f, x, y = draw_box(st, frame, w, lines, a.title)
  if not f then
    return
  end
  for i = 1, body do
    f:print(2, i + 1, box(lines[i]))
  end
  local yes, no = " y " .. a.confirm .. " ", " n Cancel "
  local by = math.min(body + 3, f.height)
  f:print(2, by, danger(yes), box("  "), btn_main(no))
  hit(st, x + 1, y + by - 1, text.width(yes), 1, function()
    R.answer(st, true)
  end)
  hit(st, x + 3 + text.width(yes), y + by - 1, text.width(no), 1, function()
    R.answer(st, false)
  end)
end

local function draw_prompt(st, frame)
  local p = st.ui.prompt
  local f = draw_box(st, frame, 56, { "", "", "" }, p.title)
  if f then
    draw_field(f, 2, 3, f.width - 2, p.field)
    f:print(2, math.min(5, f.height), box_dim("Return to confirm · Esc to cancel"))
  end
end

local function draw_menu(st, frame)
  local m = st.ui.menu
  local w = 0
  for _, it in ipairs(m.items) do
    w = math.max(w, text.width(it[2]) + text.width(it[1]) + 5)
  end
  local h = math.min(#m.items, frame.height)
  local x = math.max(1, math.min(m.x, frame.width - w + 1))
  local y = math.max(1, math.min(m.y, frame.height - h + 1))
  st.hits, st.wheel = {}, nil
  hit(st, 1, 1, frame.width, frame.height, function()
    st.ui.menu = nil
  end)
  for i = 1, h do
    local it = m.items[i]
    local style = i == m.at and box_on or box
    frame:print(x, y + i - 1, style(" " .. cells(it[2], w - text.width(it[1]) - 3) .. " " .. it[1] .. " "))
    hit(st, x, y + i - 1, w, 1, function()
      st.ui.menu = nil
      it[3]()
    end)
  end
end

local HELP = {
  { "Files", "" },
  { "↑ ↓  j k", "move (with Shift: extend)" },
  { "Space · a", "mark · mark all" },
  { "Return", "open folder, or edit file" },
  { "⌫  h", "parent folder" },
  { "l  :", "type a path (Tab completes)" },
  { "/", "filter this folder" },
  { "d · u", "download · upload local copy" },
  { "U", "upload files from your Mac" },
  { "e · c", "edit local copy · compare with local" },
  { "n · N", "new file · new folder" },
  { "R  F2 · x", "rename · delete" },
  { "y · Y", "copy path · copy folder path" },
  { "s", "SSH session in this folder" },
  { "D · P · C", "download all · upload all · compare all" },
  { "t · L", "stop transfers · show log" },
  { "1 2 3 · ,", "sort by column · settings" },
  { "E · r · ~", "edit host · refresh · host's root folder" },
  { "Esc", "clear marks, then filter, then hosts" },
}

local function draw_help(st, frame)
  local f = draw_box(st, frame, 58, HELP, "Keys")
  if not f then
    return
  end
  for i = 2, #HELP do
    if i > f.height then
      break
    end
    f:print(2, i, box_bold(text.pad(HELP[i][1], 12)), box(HELP[i][2]))
  end
  hit(st, 1, 1, frame.width, frame.height, function()
    st.ui.help = false
  end)
end

---------------------------------------------------------------- hosts

local function host_rows(sort)
  local rows = {}
  for _, h in ipairs(store.hosts()) do
    local used = h.used or 0
    push(rows, {
      id = h.id,
      style = plain,
      group = sort.col == "used" and used == 0 and 1 or 0,
      keys = { name = (h.name or h.host):lower(), addr = U.addr(h):lower(), map = U.short_local(U.local_root(h)):lower(), used = used },
      cells = { name = h.name or h.host, addr = U.addr(h), map = U.short_local(U.local_root(h)), used = U.ago(h.used) },
    })
  end
  return sort_rows(rows, sort)
end

local begin_edit

local function connect(st, id)
  local h = store.find(id)
  if h then
    R.mark_used(h)
    R.connect(st, h)
  end
end
M.connect = connect

local function delete_hosts(st, ids)
  if #ids == 0 then
    return
  end
  local one = #ids == 1 and store.find(ids[1])
  local title = one and "Delete host " .. (one.name or one.host) .. "?" or "Delete " .. #ids .. " hosts?"
  R.ask(st, title, "Delete", function()
    for _, id in ipairs(ids) do
      local _, i = store.find(id)
      if i then
        local hosts = store.hosts()
        table.remove(hosts, i)
        store.save_hosts(hosts)
        store.set("known:" .. id, nil)
        store.forget_password(id)
      end
    end
    R.status(st, "Deleted " .. U.plural(#ids, "host", "hosts"))
  end, nil, "The saved password is removed too. Nothing changes on the server.")
end

local function open_prompt(st, title, value, done)
  st.ui.prompt = { title = title, field = rex.tui.field({ text = value or "" }), done = done }
end

local APPS = { { "zed", "Zed" }, { "code", "VS Code" }, { "cursor", "Cursor" }, { "phpstorm", "PhpStorm" }, { "subl", "Sublime Text" } }
local EDITORS = { "nvim", "vim", "hx", "nano" }

local function set_opener(st, cmd, split)
  local ok, err = store.set("open", { cmd = cmd, split = split })
  if ok then
    R.status(st, "Files open with " .. (cmd == R.EDITOR and "$EDITOR" or cmd == "open" and "the default Mac app" or cmd) .. (split and " in a split" or ""), "success")
  else
    R.status(st, "Couldn't save: " .. tostring(err), "error")
  end
end

local function choose_opener(st)
  local now, items, at = R.opener(), {}, nil
  local function add(label, cmd, split)
    local on = now.cmd == cmd and now.split == split
    push(items, { on and "✓" or "", label, function()
      set_opener(st, cmd, split)
    end })
    at = on and #items or at
  end
  local names = {}
  for _, a in ipairs(APPS) do
    push(names, a[1])
  end
  for _, n in ipairs(EDITORS) do
    push(names, n)
  end
  local have = R.installed(names)
  add("Default Mac app", "open", false)
  for _, a in ipairs(APPS) do
    if have[a[1]] then
      add(a[2], a[1], false)
    end
  end
  add("$EDITOR in a split", R.EDITOR, true)
  for _, n in ipairs(EDITORS) do
    if have[n] then
      add(n .. " in a split", n, true)
    end
  end
  if not at then
    add(now.cmd .. (now.split and " in a split" or ""), now.cmd, now.split)
  end
  local function other(key, label, split)
    push(items, { key, label, function()
      open_prompt(st, split and "Terminal command that opens a file" or "App command that opens a file", now.split == split and now.cmd ~= R.EDITOR and now.cmd or "", function(v)
        v = U.trim(v)
        if v ~= "" then
          set_opener(st, v, split)
        end
      end)
    end })
  end
  other("a", "Other app…", false)
  other("t", "Other terminal command…", true)
  st.ui.menu = { x = 27, y = 3, items = items, at = at }
end

local open_settings

local function toggle_setting(key, default)
  return function(st)
    local v = store.get(key)
    if v == nil then
      v = default
    end
    local ok, err = store.set(key, not v)
    if ok then
      R.status(st, "Saved", "success")
    else
      R.status(st, "Couldn't save: " .. tostring(err), "error")
    end
  end
end

-- To add a setting, add a row: label, hint, value() for display, change(st).
local SETTINGS = {
  {
    label = "Open files with",
    hint = "The app or terminal editor that opens a file from the server",
    value = function()
      local o = R.opener()
      return (o.cmd == R.EDITOR and "$EDITOR" or o.cmd == "open" and "Default Mac app" or o.cmd) .. (o.split and " in a split" or "")
    end,
    change = choose_opener,
  },
  {
    label = "Upload on save",
    hint = "Whether new hosts start with it on. Change existing hosts with Edit",
    value = function()
      return store.get("new_auto") == true and "On for new hosts" or "Off for new hosts"
    end,
    change = toggle_setting("new_auto", false),
  },
  {
    label = "Warn before overwriting",
    hint = "Whether new hosts start with it on. Change existing hosts with Edit",
    value = function()
      return store.get("new_guard") ~= false and "On for new hosts" or "Off for new hosts"
    end,
    change = toggle_setting("new_guard", true),
  },
  {
    label = "Exclude",
    hint = "What new hosts skip in sync and upload on save. Comma-separated globs",
    value = function()
      local v = store.get("new_exclude") or U.DEFAULT_EXCLUDE
      return v == "" and "Nothing" or v
    end,
    change = function(st)
      open_prompt(st, "Exclude for new hosts", store.get("new_exclude") or U.DEFAULT_EXCLUDE, function(v)
        local ok, err = store.set("new_exclude", U.trim(v))
        if ok then
          R.status(st, "Saved", "success")
        else
          R.status(st, "Couldn't save: " .. tostring(err), "error")
        end
      end)
    end,
  },
}

open_settings = function(st)
  st.settings_at = 1
  st.screen = "settings"
  st.msg, st.tone = nil, nil
end

local function close_settings(st)
  st.screen = st.conn and "browse" or "hosts"
end

local function draw_settings(st, frame)
  frame:print(2, 1, accent("Settings"))
  local acts = {
    { "⏎", "Change", function()
      SETTINGS[st.settings_at].change(st)
    end, main = true },
    { "Esc", "Back", function()
      close_settings(st)
    end },
  }
  for i, item in ipairs(SETTINGS) do
    local y, on = 2 + i, i == st.settings_at
    if y <= frame.height - 4 then
      frame:print(1, y, on and accent("›") or " ", (on and bold or plain)(cells(item.label, 25)), dim(cells(item.value(), frame.width - 27)))
      hit(st, 1, y, frame.width, 1, function()
        st.settings_at = i
        item.change(st)
      end)
    end
  end
  frame:print(2, frame.height - 3, dim(cells(SETTINGS[st.settings_at].hint, frame.width - 2)))
  bar(st, frame, frame.height - 1, acts)
  local msg = st.msg or ""
  frame:print(2, frame.height, (TONES[st.tone] or dim)(cells(msg:gsub("%c", " "), frame.width - 2)))
end

local function key_settings(st, key)
  if key == "esc" or key == "," or key == "backspace" or key == "left" then
    close_settings(st)
  elseif key == "enter" or key == "space" or key == "right" then
    SETTINGS[st.settings_at].change(st)
  elseif key == "tab" or STEP[key] then
    st.settings_at = (st.settings_at - 1 + (STEP[key] or 1)) % #SETTINGS + 1
  end
end

local function host_actions(st, s, rows)
  local ids = ids_of(s, rows)
  local one = #ids == 1
  local acts = {
    { "⏎", "Connect", function()
      connect(st, ids[1])
    end, off = not one, main = one },
    { "+", "Add host", function()
      begin_edit(st)
    end, main = #rows == 0 },
    { "E", "Edit", function()
      begin_edit(st, store.find(ids[1]))
    end, off = not one },
    { "D", "Duplicate", function()
      begin_edit(st, store.find(ids[1]), true)
    end, off = not one },
    { "x", #ids > 1 and "Delete " .. #ids or "Delete", function()
      delete_hosts(st, ids)
    end, off = #ids == 0 },
    { ",", "Settings", function()
      open_settings(st)
    end },
  }
  return acts
end

local function status_line(st, frame, y)
  if y > frame.height then
    return
  end
  local msg = store.broken or st.msg or ""
  local style = store.broken and TONES.error or TONES[st.tone] or dim
  frame:print(2, y, style(cells(msg:gsub("%c", " "), frame.width - 2)))
end

local function draw_hosts(st, frame)
  local ui = st.ui
  local sort = sort_of("hosts")
  local rows = host_rows(sort)
  ui.hosts = ui.hosts or new_sel()
  local s = ui.hosts
  prune(s, rows)
  st.rows = rows
  frame:print(2, 1, accent("FTP hosts"))
  local acts = host_actions(st, s, rows)
  local below = bar_rows(frame.width, acts) + 1
  local cols = { { id = "name", title = "Name", width = 0 } }
  if frame.width >= 58 then
    push(cols, { id = "addr", title = "Address", width = math.min(40, math.floor(frame.width * 0.42)) })
  end
  if frame.width >= 100 then
    push(cols, { id = "map", title = "Local folder", width = 24 })
  end
  if frame.width >= 36 then
    push(cols, { id = "used", title = "Last used", width = 10, right = true })
  end
  draw_table(st, frame, 3, frame.height - 3 - below, s, cols, {
    name = "hosts",
    sort = sort,
    rows = rows,
    empty = "No hosts yet. Press + to add one.",
    open = function(id)
      connect(st, id)
    end,
    menu = function(x, y)
      local items = {}
      for _, a in ipairs(host_actions(st, s, rows)) do
        if not a.off then
          push(items, a)
        end
      end
      ui.menu = { x = x, y = y, items = items, at = 1 }
    end,
  })
  local y = bar(st, frame, frame.height - below + 1, acts)
  status_line(st, frame, y)
end

local function key_hosts(st, key)
  local s, rows = st.ui.hosts, st.rows
  if key == "enter" and s.cursor then
    connect(st, s.cursor)
  elseif key == "+" or key == "n" then
    begin_edit(st)
  elseif key == "," or key == "cmd+," then
    open_settings(st)
  elseif key == "esc" then
    clear(s)
  elseif key == "x" or key == "delete" or key == "cmd+backspace" then
    delete_hosts(st, ids_of(s, rows))
  elseif (key == "E" or key == "D") and s.cursor then
    begin_edit(st, store.find(s.cursor), key == "D")
  elseif key == "1" or key == "2" or key == "3" then
    sort_by(st, "hosts", ({ "name", "addr", "used" })[tonumber(key)])
  else
    list_key(s, rows, key)
  end
end

---------------------------------------------------------------- edit form

local FIELDS = {
  { "name", "Name", "Shown in the host list" },
  { "host", "Host", "" },
  { "port", "Port", "Blank: 22 for SFTP, 21 for FTP and FTPS" },
  { "user", "Username", "" },
  { "password", "Password", "Kept in the macOS Keychain. Blank with SFTP: use your SSH keys" },
  { "remote", "Remote folder", "Blank: the login folder. ctrl+r browses the server" },
  { "local", "Local folder", "Mapped to the remote folder for sync and upload on save. ctrl+o chooses one" },
  { "exclude", "Exclude", "Comma-separated globs that sync and upload on save skip" },
}
local PROTOS = { "sftp", "ftp", "ftps" }

begin_edit = function(st, h, copy)
  local f = {}
  for _, d in ipairs(FIELDS) do
    local v = h and h[d[1]]
    if d[1] == "exclude" and v == nil then
      v = not h and store.get("new_exclude") or U.DEFAULT_EXCLUDE
    elseif d[1] == "name" and copy then
      v = (h.name or h.host) .. " copy"
    end
    f[d[1]] = rex.tui.field({ text = v and tostring(v) or "" })
  end
  local auto, guard = store.get("new_auto"), store.get("new_guard")
  if h then
    auto, guard = h.auto, h.guard
  end
  st.edit = {
    id = h and not copy and h.id or nil,
    proto = h and h.proto or "sftp",
    fields = f,
    auto = auto == true,
    guard = guard ~= false,
    at = h and "name" or "proto",
    back = st.screen,
  }
  st.screen = "edit"
end

local function edited(st)
  local e = st.edit
  local function v(k)
    return U.trim(e.fields[k].text)
  end
  return {
    id = e.id or "test",
    name = v("name") ~= "" and v("name") or v("host"),
    proto = e.proto,
    host = v("host"),
    port = tonumber(v("port")),
    user = v("user"),
    remote = v("remote"),
    ["local"] = v("local"),
    exclude = e.fields.exclude.text,
    auto = e.auto,
    guard = e.guard,
  }
end

local function edit_problem(st, h)
  local e = st.edit
  local port = U.trim(e.fields.port.text)
  local msg, at
  if h.host == "" then
    msg, at = "Host is required", "host"
  elseif h.host:find("[%s/]") or h.host:sub(1, 1) == "-" then
    msg, at = "That host name can't be used", "host"
  elseif port ~= "" and not (port:find("^%d+$") and h.port >= 1 and h.port <= 65535) then
    msg, at = "Port must be a number from 1 to 65535", "port"
  end
  if msg then
    e.msg, e.tone, e.at = msg, "error", at
    return true
  end
  return false
end

local function edit_password(st)
  local e = st.edit
  if e.pw_touched or not e.id then
    return e.fields.password.text
  end
  return store.password(e.id)
end

local function leave_edit(st)
  st.screen = st.conn and "browse" or "hosts"
  st.edit = nil
end

local function save_edit(st)
  local e = st.edit
  local h = edited(st)
  if edit_problem(st, h) then
    return
  end
  local hosts = store.hosts()
  local old, i = store.find(e.id)
  if old then
    h.used = old.used
    hosts[i] = h
  else
    h.id = store.new_id()
    push(hosts, h)
  end
  local ok, err = store.save_hosts(hosts)
  if not ok then
    e.msg, e.tone = "Couldn't save: " .. tostring(err), "error"
    return
  end
  local pw_ok, pw_err = true, nil
  if e.pw_touched then
    pw_ok, pw_err = store.set_password(h.id, h.name, e.fields.password.text)
  end
  local touched = e.pw_touched
  leave_edit(st)
  st.ui.hosts = st.ui.hosts or new_sel()
  st.ui.hosts.set, st.ui.hosts.cursor, st.ui.hosts.follow = { [h.id] = true }, h.id, true
  local c = st.conn
  if c and c.h.id == h.id then
    local was = c.h
    c.h = h
    if h.auto and not was.auto then
      rex.fs.remove(c.stamp)
    end
    if was.proto ~= h.proto or was.host ~= h.host or was.port ~= h.port or was.user ~= h.user or touched then
      R.list(st, c.cwd)
    end
  end
  if pw_ok then
    R.status(st, "Saved " .. h.name, "success")
  else
    R.status(st, pw_err, "error")
  end
end

local function test_edit(st)
  local e = st.edit
  local h = edited(st)
  if e.testing or edit_problem(st, h) then
    return
  end
  e.testing, e.msg, e.tone = true, "Testing connection…", "pending"
  R.test(st, h, edit_password(st), function(ok, msg)
    e.testing, e.msg, e.tone = false, msg, ok and "success" or "error"
  end)
end

local function pick_go(st, dir)
  local p = st.pick
  p.rev = (p.rev or 0) + 1
  local rev = p.rev
  p.loading, p.err = true, nil
  R.folders(st, p.h, p.pw, dir, function(dirs, err)
    if st.pick ~= p or p.rev ~= rev then
      return
    end
    p.loading, p.err = false, err
    if not err then
      p.cwd, p.dirs, p.sel = dir, dirs, new_sel(U.child_toward(dir, p.cwd))
    end
  end)
end

local function pick_remote(st)
  local h = edited(st)
  if edit_problem(st, h) then
    return
  end
  st.pick = { h = h, pw = edit_password(st), cwd = U.rroot(h), dirs = {}, sel = new_sel() }
  st.screen = "pick"
  pick_go(st, st.pick.cwd)
end

local function pick_done(st, use)
  if use and st.pick.err == nil then
    local cwd = st.pick.cwd
    st.edit.fields.remote = rex.tui.field({ text = cwd == "~" and "" or cwd })
  end
  st.pick = nil
  st.ui.addr = nil
  st.screen = "edit"
end

local function pick_local(st)
  local e = st.edit
  if e.picking then
    return
  end
  e.picking = R.pick_local(st, e.fields["local"].text, function(path)
    e.picking = nil
    if path then
      e.fields["local"] = rex.tui.field({ text = path })
    end
  end)
end

local FORM = { "proto", "name", "host", "port", "user", "password", "remote", "local", "exclude", "auto", "guard" }
local CHECKS = {
  auto = { "Upload on save", "Send files to the server when you save them in the local folder, or files opened from here" },
  guard = { "Warn before overwriting", "Ask before an upload replaces a file that changed on the server since you downloaded it" },
}

local function cycle_proto(e, step)
  for i, p in ipairs(PROTOS) do
    if p == e.proto then
      e.proto = PROTOS[(i - 1 + step) % #PROTOS + 1]
      return
    end
  end
end

local function draw_edit(st, frame)
  local e = st.edit
  local title = e.id and "Edit host" or "New host"
  frame:print(2, 1, accent(title))
  local acts = {
    { "⏎", "Save", function()
      save_edit(st)
    end, main = true },
    { "^t", "Test connection", function()
      test_edit(st)
    end, off = e.testing },
    { "^r", "Browse remote", function()
      pick_remote(st)
    end },
    { "^o", "Choose local", function()
      pick_local(st)
    end, off = e.picking ~= nil },
    { "Esc", "Cancel", function()
      leave_edit(st)
    end },
  }
  local below = bar_rows(frame.width, acts) + 3
  local height = math.max(1, frame.height - 2 - below)
  local at = 1
  for i, id in ipairs(FORM) do
    if id == e.at then
      at = i
    end
  end
  local top = math.max(1, at - height + 1)
  local labels, hint = {}, ""
  for _, f in ipairs(FIELDS) do
    labels[f[1]] = f[2]
    if f[1] == e.at then
      hint = f[3]
    end
  end
  for line = 0, math.min(height, #FORM - top + 1) - 1 do
    local id = FORM[top + line]
    local y, on = 3 + line, id == e.at
    local x, w = 18, math.max(4, frame.width - 18)
    local mark = on and accent("›") or " "
    hit(st, 1, y, frame.width, 1, function()
      e.at = id
    end)
    if id == "proto" then
      frame:print(1, y, mark, (on and bold or dim)("Protocol"))
      for _, p in ipairs(PROTOS) do
        local label = " " .. p:upper() .. " "
        frame:print(x, y, (p == e.proto and btn_main or btn)(label))
        hit(st, x, y, #label, 1, function()
          e.at, e.proto = "proto", p
        end)
        x = x + #label + 1
      end
      hint = on and "← → or Space to change" or hint
    elseif CHECKS[id] then
      frame:print(1, y, mark, (e[id] and accent or dim)(e[id] and "[x] " or "[ ] "), (on and bold or plain)(CHECKS[id][1]))
      hit(st, 1, y, frame.width, 1, function()
        e.at = id
        e[id] = not e[id]
      end)
      hint = on and CHECKS[id][2] or hint
    else
      frame:print(1, y, mark, (on and bold or dim)(labels[id]))
      local field = e.fields[id]
      local secret = id == "password"
      if on then
        draw_field(frame, x, y, w, field, secret)
      elseif secret and field.text == "" and e.id and not e.pw_touched then
        frame:print(x, y, dim(cells("Saved in Keychain, or none. Type to replace", w)))
      else
        frame:print(x, y, cells(secret and ("•"):rep(text.width(field.text)) or field.text, w))
      end
    end
  end
  local y = frame.height - below + 1
  local lines = text.wrap(hint, math.max(10, frame.width - 2))
  frame:print(2, y, dim(lines[1] or ""))
  if y + 1 <= frame.height then
    frame:print(2, y + 1, dim(lines[2] or ""))
  end
  y = bar(st, frame, y + 2, acts)
  if y <= frame.height then
    frame:print(2, y, (TONES[e.tone] or dim)(cells((e.msg or ""):gsub("%c", " "), frame.width - 2)))
  end
end

local function key_edit(st, key, ev)
  local e = st.edit
  local step = (key == "down" or key == "tab") and 1 or ((key == "up" or key == "shift+tab") and -1)
  if key == "esc" then
    leave_edit(st)
  elseif key == "enter" then
    save_edit(st)
  elseif key == "ctrl+t" then
    test_edit(st)
  elseif key == "ctrl+r" then
    pick_remote(st)
  elseif key == "ctrl+o" then
    pick_local(st)
  elseif step then
    for i, id in ipairs(FORM) do
      if id == e.at then
        e.at = FORM[(i - 1 + step) % #FORM + 1]
        break
      end
    end
  elseif e.at == "proto" then
    if key == "right" or key == "space" then
      cycle_proto(e, 1)
    elseif key == "left" then
      cycle_proto(e, -1)
    end
  elseif CHECKS[e.at] then
    if key == "space" then
      e[e.at] = not e[e.at]
    end
  else
    local field = e.fields[e.at]
    local before = field.text
    field:key(ev)
    if e.at == "password" and field.text ~= before then
      e.pw_touched = true
    end
  end
end

---------------------------------------------------------------- address bar

local function split_typed(t)
  local base = t:match("^(.*/)") or ""
  return base, t:sub(#base + 1)
end

local function addr_matches(a)
  local _, prefix = split_typed(a.field.text)
  local p = prefix:lower()
  local starts, contains = {}, {}
  for _, it in ipairs(a.items or {}) do
    local n = it.name:lower()
    if n:sub(1, #p) == p then
      push(starts, it)
    elseif n:find(p, 1, true) then
      push(contains, it)
    end
  end
  for _, it in ipairs(contains) do
    push(starts, it)
  end
  return starts
end

local function addr_load(st, a)
  local base = split_typed(a.field.text)
  if a.base == base then
    return
  end
  a.base, a.items, a.err, a.loading, a.at = base, nil, nil, true, 1
  R.folders(st, a.h, a.pw, base == "" and a.cwd or U.resolve(a.cwd, base), function(dirs, err)
    if a.base == base then
      a.items, a.err, a.loading = dirs, err, false
    end
  end)
end

local function open_addr(st, h, pw, cwd, go)
  st.ui.addr = { h = h, pw = pw, cwd = cwd, go = go, field = rex.tui.field({ text = cwd }), at = 1 }
end

local function addr_accept(st, a)
  local m = addr_matches(a)[a.at]
  if m then
    a.field = rex.tui.field({ text = a.base .. m.name .. "/" })
    a.moved = false
    addr_load(st, a)
  end
end

local function key_addr(st, key, ev)
  local a = st.ui.addr
  local n = a.base and #addr_matches(a) or 0
  if key == "esc" then
    if a.base then
      a.base = nil
    else
      st.ui.addr = nil
    end
  elseif key == "enter" then
    if a.base and a.moved then
      addr_accept(st, a)
      return
    end
    st.ui.addr = nil
    a.go(U.resolve(a.cwd, a.field.text))
  elseif key == "tab" or key == "ctrl+space" then
    if not a.base then
      if a.field.text ~= "" and a.field.text:sub(-1) ~= "/" and a.field.text == a.cwd then
        a.field = rex.tui.field({ text = a.cwd .. "/" })
      end
      addr_load(st, a)
    else
      addr_accept(st, a)
    end
  elseif (key == "down" or key == "up") and n > 0 then
    a.at = (a.at - 1 + (key == "down" and 1 or -1)) % n + 1
    a.moved = true
  elseif a.field:key(ev) then
    a.at, a.moved = 1, false
    if a.base then
      addr_load(st, a)
    end
  end
end

-- The path row; while you type it, `list` rows below show matching folders.
-- Returns true when it covers the list.
local function draw_addr(st, frame, y, h, cwd, open)
  local a = st.ui.addr
  if not a then
    frame:print(2, y, bold(text.truncate_left(cwd, frame.width - 2)))
    hit(st, 1, y, frame.width, 1, open)
    return false
  end
  frame:print(2, y, accent("Go to "))
  draw_field(frame, 8, y, frame.width - 8, a.field)
  if not a.base then
    frame:print(2, y + 1, dim("Return to go · Tab to complete · Esc to cancel"))
    return true
  end
  local matches = addr_matches(a)
  if a.loading or a.err or #matches == 0 then
    frame:print(2, y + 1, (a.err and TONES.error or dim)(cells(a.loading and "Listing…" or a.err or "No matching folders", frame.width - 2)))
    return true
  end
  local top = math.max(0, a.at - h)
  for i = 1, math.min(h, #matches - top) do
    local m = matches[top + i]
    frame:print(2, y + i, (top + i == a.at and picked or folder)(cells(m.name .. "/", frame.width - 2)))
    hit(st, 1, y + i, frame.width, 1, function()
      a.at = top + i
      addr_accept(st, a)
    end)
  end
  return true
end

---------------------------------------------------------------- remote folder picker

local function open_pick_addr(st)
  local p = st.pick
  open_addr(st, p.h, p.pw, p.cwd, function(dir)
    pick_go(st, dir)
  end)
end

local function draw_pick(st, frame)
  local p = st.pick
  frame:print(2, 1, accent("Choose remote folder"), dim("  " .. p.h.host .. (p.loading and "  loading…" or "")))
  local acts = {
    { "w", "Use this folder", function()
      pick_done(st, true)
    end, main = true, off = p.loading or p.err ~= nil },
    { "⌫", "Up", function()
      pick_go(st, U.parent(p.cwd))
    end },
    { "~", "Login folder", function()
      pick_go(st, "~")
    end },
    { "/", "Root", function()
      pick_go(st, "/")
    end },
    { "l", "Type a path", function()
      open_pick_addr(st)
    end },
    { "Esc", "Cancel", function()
      pick_done(st, false)
    end },
  }
  local below = bar_rows(frame.width, acts) + 1
  local h = frame.height - 3 - below
  local covered = draw_addr(st, frame, 3, h, p.cwd, function()
    open_pick_addr(st)
  end)
  local rows = {}
  for _, d in ipairs(p.dirs) do
    push(rows, { id = d.name, style = d.kind == "link" and linkst or folder, cells = { name = d.name .. "/" } })
  end
  st.rows = rows
  prune(p.sel, rows)
  if not covered then
    draw_table(st, frame, 4, h, p.sel, { { id = "name", title = "Folder", width = 0 } }, {
      rows = rows,
      single = true,
      empty = p.loading and "" or "No subfolders",
      open = function(id)
        pick_go(st, U.join(p.cwd, id))
      end,
    })
  end
  local y = bar(st, frame, frame.height - below + 1, acts)
  if y <= frame.height then
    local note = p.err or (p.cwd == "~" and "Saves as blank: the login folder" or "Saves as " .. p.cwd)
    frame:print(2, y, (p.err and TONES.error or dim)(cells(note, frame.width - 2)))
  end
end

local function key_pick(st, key)
  local p = st.pick
  if key == "esc" then
    pick_done(st, false)
  elseif key == "w" then
    if not p.loading then
      pick_done(st, true)
    end
  elseif key == "enter" or key == "right" then
    if p.sel.cursor then
      pick_go(st, U.join(p.cwd, p.sel.cursor))
    end
  elseif key == "backspace" or key == "left" or key == "h" then
    pick_go(st, U.parent(p.cwd))
  elseif key == "~" or key == "/" then
    pick_go(st, key)
  elseif key == "l" or key == ":" or key == "cmd+l" then
    open_pick_addr(st)
  else
    list_key(p.sel, st.rows, key, true)
  end
end

---------------------------------------------------------------- browse

local function file_rows(st)
  local c = st.conn
  local sort = sort_of("browse")
  local needle = st.ui.filter and st.ui.filter.field.text:lower() or ""
  local key = sort.col .. sort.dir .. needle
  if c.rows_for == c.entries and c.rows_key == key then
    return c.rows, sort
  end
  local rows = {}
  for _, e in ipairs(c.entries) do
    if needle == "" or e.name:lower():find(needle, 1, true) then
      local dir = e.kind == "dir"
      push(rows, {
        id = e.name,
        entry = e,
        style = dir and folder or (e.kind == "link" and linkst or plain),
        group = dir and 0 or 1,
        keys = { name = e.name:lower(), size = dir and -1 or e.size or 0, mtime = e.mtime or 0 },
        cells = { name = e.name .. (dir and "/" or e.kind == "link" and " @" or ""), size = dir and "" or U.human(e.size), mtime = U.when(e.mtime) },
      })
    end
  end
  c.rows, c.rows_for, c.rows_key = sort_rows(rows, sort), c.entries, key
  return c.rows, sort
end

local function selected(st)
  local out = {}
  if not st.ui.browse then
    return out
  end
  local rows = file_rows(st)
  prune(st.ui.browse, rows)
  for _, id in ipairs(ids_of(st.ui.browse, rows)) do
    push(out, rows[index_of(rows, id)].entry)
  end
  return out
end
M.selected = selected

local ACTIONS = {}

local function act(st, name)
  local a = ACTIONS[name]
  local es = selected(st)
  if a.needs == "one" and #es ~= 1 then
    R.status(st, #es == 0 and "Select a file first" or "Select one file", "warning")
  elseif a.needs == "some" and #es == 0 then
    R.status(st, "Select a file first", "warning")
  else
    a.run(st, es)
  end
end

local function names_of(es)
  return #es == 1 and es[1].name or #es .. " items"
end

ACTIONS.open = { key = "⏎", label = "Open", needs = "one", run = function(st, es)
  R.activate(st, es[1])
end }
ACTIONS.download = { key = "d", label = "Download", needs = "some", run = function(st, es)
  R.download(st, es)
end }
ACTIONS.upload = { key = "u", label = "Upload local copy", needs = "some", run = function(st, es)
  R.upload(st, es)
end }
ACTIONS.openlocal = { key = "e", label = "Edit local", needs = "one", run = function(st, es)
  R.open_local(st, es[1])
end }
ACTIONS.diff = { key = "c", label = "Compare with local", needs = "one", run = function(st, es)
  R.compare_local(st, es[1])
end }
ACTIONS.rename = { key = "R", label = "Rename", needs = "one", run = function(st, es)
  local from = es[1].name
  open_prompt(st, "Rename " .. from, from, function(v)
    R.rename(st, from, v)
  end)
end }
ACTIONS.delete = { key = "x", label = "Delete", needs = "some", run = function(st, es)
  local c, cwd = st.conn, st.conn.cwd
  R.ask(st, "Delete " .. names_of(es) .. "?", "Delete", function()
    if st.conn == c and c.cwd == cwd then
      R.delete(st, es)
    else
      R.status(st, "Not deleted: the folder changed", "warning")
    end
  end, nil, "Removes it from the server, from " .. cwd .. ". This can't be undone.")
end }
ACTIONS.copypath = { key = "y", label = "Copy path", needs = "some", run = function(st, es)
  local paths = {}
  for _, e in ipairs(es) do
    push(paths, U.join(st.conn.cwd, e.name))
  end
  st.self:copy(table.concat(paths, "\n"))
  R.status(st, #paths == 1 and "Copied " .. paths[1] or "Copied " .. #paths .. " paths")
end }
ACTIONS.copycwd = { key = "Y", label = "Copy folder path", run = function(st)
  st.self:copy(st.conn.cwd)
  R.status(st, "Copied " .. st.conn.cwd)
end }
ACTIONS.mkfile = { key = "n", label = "New file", run = function(st)
  open_prompt(st, "New file", "", function(v)
    R.make_file(st, v)
  end)
end }
ACTIONS.mkdir = { key = "N", label = "New folder", run = function(st)
  open_prompt(st, "New folder", "", function(v)
    R.make_dir(st, v)
  end)
end }
ACTIONS.uploadnew = { key = "U", label = "Upload files", run = function(st)
  R.pick_upload(st)
end }
ACTIONS.refresh = { key = "r", label = "Refresh", run = function(st)
  R.list(st, st.conn.cwd)
end }
ACTIONS.up = { key = "⌫", label = "Up", run = function(st)
  R.list(st, U.parent(st.conn.cwd))
end }
ACTIONS.root = { key = "~", label = "Root", run = function(st)
  R.list(st, U.rroot(st.conn.h))
end }
ACTIONS.address = { key = "l", label = "Go to", run = function(st)
  local c = st.conn
  open_addr(st, c.h, store.password(c.h.id), c.cwd, function(dir)
    R.list(st, dir)
  end)
end }
ACTIONS.filter = { key = "/", label = "Filter", run = function(st)
  st.ui.filter = st.ui.filter or { field = rex.tui.field({ text = "" }) }
  st.ui.filter.typing = true
end }
ACTIONS.ssh = { key = "s", label = "SSH", run = R.ssh }
ACTIONS.edit = { key = "E", label = "Edit host", run = function(st)
  begin_edit(st, st.conn.h)
end }
ACTIONS.down = { key = "D", label = "Download all", run = function(st)
  R.sync(st, "down")
end }
ACTIONS.upall = { key = "P", label = "Upload all", run = function(st)
  R.sync(st, "up")
end }
ACTIONS.compare = { key = "C", label = "Compare", run = R.compare_all }
ACTIONS.log = { key = "L", label = "Log", run = function(st)
  st.ui.show_log = not st.ui.show_log
end }
ACTIONS.stop = { key = "t", label = "Stop", run = R.stop }
ACTIONS.help = { key = "?", label = "Keys", run = function(st)
  st.ui.help = true
end }
ACTIONS.settings = { key = ",", label = "Settings", run = open_settings }
ACTIONS.hosts = { key = "Esc", label = "Hosts", run = R.disconnect }

local KEYS = {
  enter = "open", right = "open", d = "download", u = "upload", e = "openlocal", c = "diff",
  R = "rename", f2 = "rename", ["shift+f6"] = "rename", x = "delete", delete = "delete", ["cmd+backspace"] = "delete",
  y = "copypath", ["cmd+c"] = "copypath", Y = "copycwd", n = "mkfile", N = "mkdir", U = "uploadnew", r = "refresh",
  backspace = "up", left = "up", h = "up", ["~"] = "root", l = "address", [":"] = "address", ["cmd+l"] = "address",
  ["/"] = "filter", ["cmd+f"] = "filter", ["ctrl+f"] = "filter", s = "ssh", E = "edit", D = "down", P = "upall",
  C = "compare", L = "log", t = "stop", ["?"] = "help", o = "open", [","] = "settings", ["cmd+,"] = "settings",
}

local function buttons(st, names, es)
  local out = {}
  for _, name in ipairs(names) do
    local a = ACTIONS[name]
    push(out, {
      a.key,
      a.label,
      function()
        act(st, name)
      end,
      off = es and ((a.needs == "one" and #es ~= 1) or (a.needs == "some" and #es == 0)),
    })
  end
  return out
end

local function draw_browse(st, frame)
  local c, ui = st.conn, st.ui
  local h = c.h
  if not ui.browse then
    ui.browse, ui.came_from = new_sel(ui.came_from), nil
  end
  local s = ui.browse
  local rows, sort = file_rows(st)
  prune(s, rows)
  st.rows = rows
  local es = selected(st)
  local mapped = U.local_root(h)

  local right = c.loading and "loading…" or (s.marked and #es .. " marked" or "")
  frame:print(2, 1, accent(h.name or h.host), dim("  " .. U.addr(h)))
  if right ~= "" then
    frame:print_right(1, TONES.pending(" " .. right .. " "))
  end
  local y = bar(st, frame, 2, buttons(st, { "hosts", "up", "refresh", "root", "address", "filter", "mkfile", "mkdir", "uploadnew", "ssh", "edit", "settings", "help" }))

  local bottom = buttons(st, { "open", "download", "upload", "openlocal", "diff", "rename", "delete", "copypath" }, es)
  local sync = buttons(st, mapped and { "down", "upall", "compare", "log" } or { "log" })
  local xfers = math.min(#st.xfers, 3)
  local logs = ui.show_log and math.min(10, math.max(3, math.floor(frame.height / 4))) or 0
  local below = bar_rows(frame.width, bottom) + bar_rows(frame.width, sync) + 1 + math.max(1, xfers) + logs
  local extra = (ui.filter and 1 or 0) + (c.err and 1 or 0)
  local list_h = math.max(2, frame.height - y - below - extra)

  local covered = draw_addr(st, frame, y, list_h, c.cwd, function()
    act(st, "address")
  end)
  y = y + 1
  if not covered then
    if ui.filter then
      frame:print(2, y, accent("Filter "))
      if ui.filter.typing then
        draw_field(frame, 9, y, frame.width - 9, ui.filter.field)
      else
        frame:print(9, y, cells(ui.filter.field.text, frame.width - 9))
      end
      hit(st, 1, y, frame.width, 1, function()
        ui.filter.typing = true
      end)
      y = y + 1
    end
    if c.err then
      frame:print(2, y, TONES.error(cells(c.err:gsub("%c", " "), frame.width - 2)))
      y = y + 1
    end
    local cols = { { id = "name", title = "Name", width = 0 } }
    if frame.width >= 34 then
      push(cols, { id = "size", title = "Size", width = 9, right = true })
    end
    if frame.width >= 56 then
      push(cols, { id = "mtime", title = "Modified", width = 16 })
    end
    draw_table(st, frame, y, list_h, s, cols, {
      name = "browse",
      sort = sort,
      rows = rows,
      empty = c.loading and "" or (ui.filter and ui.filter.field.text ~= "" and "No matches" or c.err and "" or "Empty folder"),
      open = function()
        act(st, "open")
      end,
      menu = function(mx, my)
        local names = #selected(st) == 1 and { "open", "openlocal", "download", "upload", "diff", "rename", "copypath", "delete" } or { "download", "upload", "copypath", "delete" }
        ui.menu = { x = mx, y = my, items = buttons(st, names), at = 1 }
      end,
    })
  end

  y = frame.height - below + 1
  y = bar(st, frame, y, bottom)
  if y <= frame.height then
    local map = (mapped and U.short_local(mapped) or "No local folder") .. "  ⇄  " .. U.rroot(h) .. (h.auto and "  · upload on save" or "")
    frame:print(2, y, dim(cells(map, frame.width - 2)))
  end
  y = bar(st, frame, y + 1, sync)
  if xfers == 0 then
    status_line(st, frame, y)
    y = y + 1
  end
  for i = 1, xfers do
    if y <= frame.height then
      local x = st.xfers[i]
      local stop = " t Stop "
      frame:print(2, y, TONES.pending(cells(R.xfer_text(x), frame.width - #stop - 3)))
      frame:print(frame.width - #stop, y, btn(stop))
      hit(st, frame.width - #stop, y, #stop, 1, function()
        if x.handle then
          x.handle.stop()
        end
      end)
    end
    y = y + 1
  end
  for i = 1, logs do
    local line = st.log[#st.log - logs + i]
    if line and y <= frame.height then
      frame:print(2, y, dim(cells(line, frame.width - 2)))
    end
    y = y + 1
  end
end

local function key_browse(st, key)
  local ui, s = st.ui, st.ui.browse
  if key == "esc" then
    if clear(s) then
      return
    elseif ui.filter then
      ui.filter = nil
    else
      R.disconnect(st)
    end
  elseif key == "1" or key == "2" or key == "3" then
    sort_by(st, "browse", ({ "name", "size", "mtime" })[tonumber(key)])
  elseif KEYS[key] then
    act(st, KEYS[key])
  else
    list_key(s, st.rows, key)
  end
end

---------------------------------------------------------------- routing

function M.draw(st, frame)
  st.hits, st.wheel = {}, nil
  if frame.width < 20 or frame.height < 8 then
    frame:print(1, 1, dim("Too small"))
    return
  end
  if st.screen == "edit" and st.edit then
    draw_edit(st, frame)
  elseif st.screen == "pick" and st.pick then
    draw_pick(st, frame)
  elseif st.screen == "settings" then
    draw_settings(st, frame)
  elseif st.screen == "browse" and st.conn then
    draw_browse(st, frame)
  else
    draw_hosts(st, frame)
  end
  if st.asks[1] then
    draw_ask(st, frame)
  elseif st.ui.prompt then
    draw_prompt(st, frame)
  elseif st.ui.menu then
    draw_menu(st, frame)
  elseif st.ui.help then
    draw_help(st, frame)
  end
end

local function key_menu(st, key)
  local m = st.ui.menu
  if STEP[key] then
    m.at = (m.at - 1 + STEP[key]) % #m.items + 1
  elseif key == "enter" then
    st.ui.menu = nil
    m.items[m.at][3]()
  else
    st.ui.menu = nil
    for _, it in ipairs(m.items) do
      if it[1] == key then
        it[3]()
        return
      end
    end
  end
end

function M.key(st, ev)
  local key, ui = ev.key, st.ui
  if st.asks[1] then
    if key == "y" then
      R.answer(st, true)
    elseif key == "n" or key == "esc" or key == "enter" then
      R.answer(st, false)
    end
  elseif ui.prompt then
    local p = ui.prompt
    if key == "esc" then
      ui.prompt = nil
    elseif key == "enter" then
      ui.prompt = nil
      p.done(p.field.text)
    else
      p.field:key(ev)
    end
  elseif ui.menu then
    key_menu(st, key)
  elseif ui.help then
    ui.help = false
  elseif ui.addr then
    key_addr(st, key, ev)
  elseif st.screen == "browse" and ui.filter and ui.filter.typing then
    if key == "esc" then
      ui.filter = nil
    elseif key == "enter" or key == "down" then
      ui.filter.typing = false
      if #st.rows > 0 then
        move_to(ui.browse, st.rows, 1)
      end
    else
      ui.filter.field:key(ev)
    end
  elseif st.screen == "edit" then
    key_edit(st, key, ev)
  elseif st.screen == "pick" then
    key_pick(st, key)
  elseif st.screen == "settings" then
    key_settings(st, key)
  elseif st.screen == "browse" then
    key_browse(st, key)
  else
    key_hosts(st, key)
  end
  st.self:redraw()
end

function M.paste(st, ev)
  local ui = st.ui
  local value = (ev.text or ""):gsub("[\r\n]+$", ""):gsub("%c", " ")
  local field
  if st.asks[1] then
    return
  elseif ui.prompt then
    field = ui.prompt.field
  elseif ui.addr then
    field = ui.addr.field
  elseif st.screen == "browse" and ui.filter and ui.filter.typing then
    field = ui.filter.field
  elseif st.screen == "edit" and st.edit.fields[st.edit.at] then
    field = st.edit.fields[st.edit.at]
    if st.edit.at == "password" then
      st.edit.pw_touched = true
    end
  end
  if field then
    field:insert(value)
    if ui.addr and ui.addr.base then
      addr_load(st, ui.addr)
    end
    st.self:redraw()
  end
end

function M.mouse(st, ev)
  if ev.kind == "wheel" then
    if st.wheel then
      st.wheel(ev.dy or 0)
      st.self:redraw()
    end
    return
  end
  if ev.kind ~= "press" or (ev.button ~= "left" and ev.button ~= "right") then
    return
  end
  for i = #(st.hits or {}), 1, -1 do
    local r = st.hits[i]
    if ev.x >= r.x and ev.x < r.x + r.w and ev.y >= r.y and ev.y < r.y + r.h then
      r.fn(ev)
      st.self:redraw()
      return
    end
  end
end

return M
