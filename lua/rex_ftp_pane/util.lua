local M = {}

M.DEFAULT_EXCLUDE = ".git/, .idea/, .vscode/, node_modules/, .DS_Store"

function M.trim(s)
  return (s or ""):match("^%s*(.-)%s*$")
end

function M.now_ms()
  return rex.time.monotonic() * 1000
end

local home = rex.fs.home_dir() or ""

function M.home()
  return home
end

function M.expand_local(p)
  p = M.trim(p)
  if p == "~" then
    return M.home()
  elseif p:sub(1, 2) == "~/" then
    p = M.home() .. p:sub(2)
  end
  return (p:gsub("/+$", ""))
end

function M.rroot(h)
  local r = M.trim(h.remote)
  if r == "" then
    return "~"
  end
  if #r > 1 then
    r = r:gsub("/+$", "")
  end
  return r
end

function M.join(a, b)
  if b == "" then
    return a
  end
  if a:sub(-1) == "/" then
    return a .. b
  end
  return a .. "/" .. b
end

function M.parent(p)
  if p == "/" or p == "~" then
    return p
  end
  local up = p:match("^(.*)/[^/]+/?$")
  if up == nil then
    return p
  end
  return up == "" and "/" or up
end

-- The entry of `dir` that leads to `path`, or nil when `path` isn't below it.
function M.child_toward(dir, path)
  local root = dir:sub(-1) == "/" and dir or dir .. "/"
  if path:sub(1, #root) == root then
    return path:sub(#root + 1):match("^[^/]+")
  end
end

-- A typed address: absolute, ~-relative or relative to `cwd`; "." and ".." folded.
function M.resolve(cwd, input)
  local p = M.trim(input)
  if p == "" then
    return cwd
  end
  local first = p:sub(1, 1)
  if first ~= "/" and first ~= "~" then
    p = M.join(cwd, p)
  end
  local base = p:sub(1, 1) == "/" and "/" or "~"
  local rest = base == "/" and p:sub(2) or p:gsub("^~/?", "")
  local parts = {}
  for seg in rest:gmatch("[^/]+") do
    if seg == ".." then
      if #parts > 0 then
        table.remove(parts)
      elseif base == "~" then
        return p
      end
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end
  if #parts == 0 then
    return base
  end
  return (base == "/" and "/" or "~/") .. table.concat(parts, "/")
end

function M.dirname(p)
  return p:match("^(.*)/[^/]*$") or "."
end

function M.basename(p)
  return p:match("([^/]+)/?$") or p
end

-- The path of `p` under `root`, "" for the root itself, nil outside it.
function M.under(p, root)
  if p == root then
    return ""
  end
  local prefix = root:sub(-1) == "/" and root or root .. "/"
  if p:sub(1, #prefix) == prefix then
    return p:sub(#prefix + 1)
  end
  return nil
end

function M.local_root(h)
  local l = M.expand_local(h["local"])
  if l == "" then
    return nil
  end
  return l
end

function M.local_for(h, remote)
  local lr = M.local_root(h)
  local rel = M.under(remote, M.rroot(h))
  if rel and ("/" .. rel .. "/"):find("/../", 1, true) then
    return nil
  end
  if lr and rel then
    return M.join(lr, rel)
  end
  return nil
end

function M.remote_for(h, path)
  local lr = M.local_root(h)
  local rel = lr and M.under(path, lr)
  if rel and rel ~= "" then
    return M.join(M.rroot(h), rel)
  end
  return nil
end

local function excludes(h)
  local out = {}
  for g in (h.exclude or M.DEFAULT_EXCLUDE):gmatch("[^,]+") do
    g = M.trim(g)
    if g ~= "" then
      out[#out + 1] = g
    end
  end
  return out
end
M.excludes = excludes

local function glob_pattern(g)
  local p = g:gsub("[%^%$%(%)%%%.%[%]%+%-]", "%%%0")
  p = p:gsub("%*", ".*"):gsub("%?", ".")
  return "^" .. p .. "$"
end

function M.excluded(h, rel)
  local segs = {}
  for s in rel:gmatch("[^/]+") do
    segs[#segs + 1] = s
  end
  for _, g in ipairs(excludes(h)) do
    local dir = g:match("^(.-)/$")
    if dir then
      local pat = glob_pattern(dir)
      for i = 1, #segs - 1 do
        if segs[i]:match(pat) then
          return true
        end
      end
      if ("/" .. rel):find("/" .. dir .. "/", 1, true) then
        return true
      end
    elseif M.basename(rel):match(glob_pattern(g)) then
      return true
    end
  end
  return false
end

function M.human(n)
  if not n then
    return ""
  end
  local units = { "B", "KB", "MB", "GB", "TB" }
  local i, v = 1, n
  while v >= 1024 and i < #units do
    v = v / 1024
    i = i + 1
  end
  if i == 1 then
    return string.format("%d B", v)
  end
  return string.format("%.1f %s", v, units[i])
end

function M.when(t)
  return t and os.date("%Y-%m-%d %H:%M", t) or ""
end

function M.ago(t)
  if not t or t == 0 then
    return "Never"
  end
  local d = os.time() - t
  if d < 60 then
    return "Just now"
  elseif d < 3600 then
    return math.floor(d / 60) .. "m ago"
  elseif d < 86400 then
    return math.floor(d / 3600) .. "h ago"
  elseif d < 86400 * 30 then
    return math.floor(d / 86400) .. "d ago"
  end
  return os.date("%Y-%m-%d", t)
end

function M.addr(h)
  local port = h.port and (":" .. h.port) or ""
  return string.format("%s://%s@%s%s", h.proto, h.user or "", h.host or "", port)
end

function M.short_local(p)
  if not p or p == "" then
    return "—"
  end
  local hm = M.home()
  if hm ~= "" and (p == hm or p:sub(1, #hm + 1) == hm .. "/") then
    return "~" .. p:sub(#hm + 1)
  end
  return p
end

function M.sq(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

function M.plural(n, one, many)
  return n .. " " .. (n == 1 and one or many)
end

return M
