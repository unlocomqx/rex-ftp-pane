-- Hosts and settings in one JSON file; passwords in the macOS Keychain.
local U = require("rex_ftp_pane.util")
local M = {}

local settings = rex.settings or {}
M.dir = settings.data_dir or (U.home() .. "/Library/Application Support/rex-ftp-pane")
M.service = settings.service or "rex-ftp-pane"

local FILE = M.dir .. "/data.json"
local SECURITY = "/usr/bin/security"
local data

function M.exists(p)
  return rex.fs.exists(p) == true
end

local function load()
  if data then
    return data
  end
  rex.fs.mkdir(M.dir)
  local text, err = rex.fs.read(FILE)
  if text then
    data, err = rex.json.decode(text)
    if type(data) ~= "table" then
      -- Never write over a file that didn't parse.
      M.broken = "Can't read " .. FILE .. ": " .. tostring(err)
      data = {}
    end
  else
    if M.exists(FILE) then
      M.broken = "Can't read " .. FILE .. ": " .. tostring(err)
    end
    data = {}
  end
  return data
end

function M.get(key)
  return load()[key]
end

function M.set(key, value)
  local d = load()
  d[key] = value
  if M.broken then
    return nil, M.broken
  end
  local out = {}
  for k, v in pairs(d) do
    out[k] = v
  end
  out.hosts = rex.json.array(d.hosts or {})
  local text, err = rex.json.encode(out, { indent = true })
  if not text then
    return nil, err
  end
  return rex.fs.write(FILE, text)
end

function M.hosts()
  return load().hosts or {}
end

function M.save_hosts(hosts)
  return M.set("hosts", hosts)
end

function M.find(id)
  for i, h in ipairs(M.hosts()) do
    if h.id == id then
      return h, i
    end
  end
end

function M.new_id()
  local n = (M.get("seq") or 0) + 1
  M.set("seq", n)
  return "h" .. n .. "-" .. math.floor(rex.time.now()) % 100000
end

local cache = {}

-- `security -g` prints a password it can't show as text in hex.
function M.parse_password(text)
  local hex = text:match("password: 0x(%x+)")
  if hex then
    return (hex:gsub("%x%x", function(h)
      return string.char(tonumber(h, 16))
    end))
  end
  return text:match('password: "(.*)"')
end

local function read_secret(service, id)
  local r = rex.exec({ SECURITY, "find-generic-password", "-s", service, "-a", id, "-g" }, { stdout = false, timeout = 25 })
  if r and r.ok then
    return M.parse_password(r.stderr or "")
  end
  return nil
end

function M.password(id)
  if cache[id] == nil then
    cache[id] = read_secret(M.service, id) or ""
  end
  return cache[id]
end

local function quoted(s)
  return '"' .. s:gsub("[\\\"]", "\\%0") .. '"'
end

function M.set_password(id, label, pw)
  cache[id] = pw
  if pw == "" then
    rex.exec({ SECURITY, "delete-generic-password", "-s", M.service, "-a", id }, { stdout = false, stderr = false, timeout = 25 })
    return true
  end
  if pw:find("[%z\r\n]") then
    return false, "A password can't contain line breaks"
  end
  label = label:gsub("%c", " ")
  -- The command goes in on standard input, so the password is never an argument.
  local line = "add-generic-password -U -s " .. quoted(M.service) .. " -a " .. quoted(id) .. " -l " .. quoted("FTP Pane: " .. label) .. " -w " .. quoted(pw)
  local r, err = rex.exec({ SECURITY, "-i" }, { stdin = line .. "\n", stdout = false, timeout = 25 })
  if not r then
    return false, tostring(err)
  end
  if not r.ok or read_secret(M.service, id) ~= pw then
    return false, "Could not save the password in the Keychain"
  end
  return true
end

function M.forget_password(id)
  M.set_password(id, "", "")
  cache[id] = nil
end

-- Hosts saved by the Tern version of this plugin, with their passwords.
local TERN = U.home() .. "/Library/Application Support/Tern/plugin-data/ftp-pane/kv.json"

local importable = M.exists(TERN)

function M.can_import()
  return importable
end

function M.import_tern()
  local text, err = rex.fs.read(TERN)
  local kv = text and rex.json.decode(text)
  if type(kv) ~= "table" or type(kv.hosts) ~= "table" then
    return nil, "Can't read Tern's hosts" .. (err and ": " .. err or "")
  end
  local hosts, n, failed = M.hosts(), 0, 0
  for _, h in ipairs(kv.hosts) do
    if type(h) == "table" and h.id and h.host and not M.find(h.id) then
      hosts[#hosts + 1] = h
      n = n + 1
      local pw = read_secret("tern-ftp-pane", h.id)
      if pw and pw ~= "" and not M.set_password(h.id, h.name or h.host, pw) then
        failed = failed + 1
      end
    end
  end
  local ok, werr = M.save_hosts(hosts)
  if not ok then
    return nil, tostring(werr)
  end
  return n, failed
end

return M
