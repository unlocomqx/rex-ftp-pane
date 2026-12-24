local U = require("rex_ftp_pane.util")
local store = require("rex_ftp_pane.store")
local proc = require("rex_ftp_pane.proc")
local M = {}

M.bin = "lftp"
for _, d in ipairs({ "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin" }) do
  if store.exists(d .. "/lftp") then
    M.bin = d .. "/lftp"
    break
  end
end
M.known_hosts = store.dir .. "/known_hosts"

function M.q(s)
  return '"' .. s:gsub('[\\"]', "\\%0") .. '"'
end

function M.qp(p)
  if p == "~" then
    return "~"
  end
  if p:sub(1, 2) == "~/" then
    return "~/" .. M.q(p:sub(3))
  end
  return M.q(p)
end

local q = M.q

local function scrub(text, secret)
  if not secret or secret == "" then
    return text
  end
  local out, i = {}, 1
  while true do
    local a, b = text:find(secret, i, true)
    if not a then
      break
    end
    out[#out + 1] = text:sub(i, a - 1) .. "••••"
    i = b + 1
  end
  out[#out + 1] = text:sub(i)
  return table.concat(out)
end

local function preamble(h, pw)
  local lines = {
    "set cmd:interactive no",
    "set cmd:fail-exit yes",
    "set net:max-retries 2",
    "set net:timeout 20",
    "set net:reconnect-interval-base 3",
    "set xfer:clobber yes",
    "set xfer:use-temp-file yes",
    'set xfer:temp-file-name ".in.*"',
    "set sftp:auto-confirm no",
    "set ftp:passive-mode yes",
  }
  local function add(l)
    lines[#lines + 1] = l
  end
  if h.proto == "ftp" then
    add("set ftp:ssl-allow no")
  elseif h.proto == "ftps" then
    add("set ftp:ssl-force yes")
    add("set ftp:ssl-protect-data yes")
  end
  local has_pw = pw and pw ~= ""
  if h.proto == "sftp" then
    local ssh = "ssh -a -x -o StrictHostKeyChecking=yes -o 'UserKnownHostsFile=~/.ssh/known_hosts \"" .. M.known_hosts .. "\"'"
    if not has_pw then
      ssh = ssh .. " -o BatchMode=yes"
    end
    add("set sftp:connect-program " .. q(ssh))
  end
  local url = q((h.proto == "sftp" and "sftp" or "ftp") .. "://" .. h.host .. ":" .. (h.port or (h.proto == "sftp" and 22 or 21)))
  if has_pw then
    add("open " .. url)
    add("user " .. q(h.user) .. " " .. q(pw))
  else
    add("open -u " .. q(h.user .. ",") .. " " .. url)
  end
  return lines
end

local function last_line(s)
  local last
  for line in s:gmatch("[^\r\n]+") do
    if line:match("%S") then
      last = line
    end
  end
  return last
end

-- Runs lftp commands; `cb` gets { ok, out, err, message, hostkey, cancelled }.
function M.run(st, h, pw, cmds, timeout, cb, on_line)
  local lines = preamble(h, pw)
  for _, c in ipairs(cmds) do
    lines[#lines + 1] = c
  end
  lines[#lines + 1] = "bye"
  for _, l in ipairs(lines) do
    if l:find("[%z\r\n]") then
      cb({ ok = false, out = "", err = "", message = "Names can't contain line breaks" })
      return nil
    end
  end
  local handle, err = proc.run(st, { M.bin }, {
    stdin = table.concat(lines, "\n") .. "\n",
    timeout = timeout,
    on_line = on_line and function(line)
      on_line(scrub(line, pw))
    end,
  }, function(res)
    local o, e = scrub(res.stdout, pw):gsub("\n$", ""), scrub(res.stderr, pw):gsub("\n$", "")
    local ok = res.status == 0 and not res.cancelled and not res.timed_out
    local msg = "Done"
    if res.cancelled then
      msg = "Stopped"
    elseif res.timed_out then
      msg = "Timed out"
    elseif res.status == 127 then
      msg = "Can't start lftp. Install it with: brew install lftp"
    elseif not ok then
      msg = last_line(e) or last_line(o) or ("lftp exited " .. res.status)
    end
    cb({
      ok = ok,
      out = o,
      err = e,
      message = msg,
      cancelled = res.cancelled,
      hostkey = not ok and e:find("Host key verification failed", 1, true) ~= nil,
    })
  end)
  if not handle then
    cb({ ok = false, out = "", err = tostring(err), message = "Can't start lftp: " .. tostring(err) })
  end
  return handle
end

M.LIST = 'cls -1a --classify -s --block-size=1 --date "--time-style=+<%s>"'

function M.parse_list(out)
  local entries = {}
  for line in out:gmatch("[^\r\n]+") do
    local size, t, name = line:match("^%s*(%d+)%s+<(%-?%d+)>%s(.+)$")
    if not size then
      t, name = line:match("^%s*<(%-?%d+)>%s(.+)$")
    end
    if name then
      local kind = "file"
      local tail = name:sub(-1)
      if tail == "/" then
        kind, name = "dir", name:sub(1, -2)
      elseif tail == "@" then
        kind, name = "link", name:sub(1, -2)
      end
      if name ~= "." and name ~= ".." and name ~= "" and not name:find("[/%c]") then
        entries[#entries + 1] = { name = name, kind = kind, size = size and tonumber(size), mtime = tonumber(t) }
      end
    end
  end
  return entries
end

local KEY_PREF = { "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa" }

local function scan(st, h, v4, cb)
  local argv = { "/usr/bin/ssh-keyscan", "-T", "8", "-p", tostring(h.port or 22) }
  if v4 then
    argv[#argv + 1] = "-4"
  end
  argv[#argv + 1] = "--"
  argv[#argv + 1] = h.host
  local ok = proc.run(st, argv, { timeout = 20 }, function(r)
    local lines = {}
    for line in r.stdout:gmatch("[^\r\n]+") do
      if line:sub(1, 1) ~= "#" and line:find("%S") then
        lines[#lines + 1] = line
      end
    end
    if #lines == 0 and not v4 then
      scan(st, h, true, cb)
    else
      cb(lines)
    end
  end)
  if not ok then
    cb({})
  end
end

-- After "Host key verification failed": a changed key names the file that
-- holds the old one; an unknown key comes back scanned, with a fingerprint.
function M.check_key(st, h, cb)
  local port = h.port or 22
  local pattern = port == 22 and h.host or "[" .. h.host .. "]:" .. port
  for _, f in ipairs({ U.home() .. "/.ssh/known_hosts", M.known_hosts }) do
    if store.exists(f) then
      local r = rex.exec({ "/usr/bin/ssh-keygen", "-F", pattern, "-f", f }, { timeout = 10 })
      if r and r.ok and r.stdout:find("%S") then
        cb({ changed = f })
        return
      end
    end
  end
  scan(st, h, false, function(lines)
    if #lines == 0 then
      cb({})
      return
    end
    local best
    for _, t in ipairs(KEY_PREF) do
      for _, l in ipairs(lines) do
        if not best and l:find(" " .. t .. " ", 1, true) then
          best = l
        end
      end
    end
    local r = rex.exec({ "/usr/bin/ssh-keygen", "-lf", "-" }, { stdin = (best or lines[1]) .. "\n", timeout = 10 })
    local text = r and r.stdout or ""
    local fp = text:match("(SHA256:%S+)")
    cb({ lines = lines, fingerprint = fp and ((text:match("%((%w+)%)%s*$") or "") .. " " .. fp) })
  end)
end

function M.trust(lines)
  local old = rex.fs.read(M.known_hosts)
  if not old and store.exists(M.known_hosts) then
    return false
  end
  old = old or ""
  if old ~= "" and old:sub(-1) ~= "\n" then
    old = old .. "\n"
  end
  return rex.fs.write(M.known_hosts, old .. table.concat(lines, "\n") .. "\n") == true
end

return M
