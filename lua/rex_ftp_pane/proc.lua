-- Commands that outlive a callback. Rex ends a block's command when the
-- callback that started it returns, and stops timers' work after 30 seconds, so
-- a transfer runs in its own process group and reports through files in a
-- private folder. The block touches `beat` while it waits; when that stops
-- (pane closed, plugin gone), the runner ends the command.
local store = require("rex_ftp_pane.store")
local M = {}

local ROOT = store.dir .. "/jobs"
local FILES = { "out", "err", "pid", "code", "c", "beat" }
local seq = 0

local RUNNER = [[
umask 077
d=$1; shift
mkdir -p "$d" || exit 1
: >"$d/beat"
in=$(cat; printf x); in=${in%x}
set -m
(
  set +m
  printf '%s' "$in" | "$@" >"$d/out" 2>"$d/err" & p=$!
  echo $p >"$d/pid"
  (
    n=0
    while sleep 2 && kill -0 $p; do
      if [ -n "$(find "$d/beat" -mmin -1)" ]; then n=0; else n=$((n+1)); fi
      [ $n -ge 3 ] && kill $p
    done
  ) &
  wait $p
  echo $? >"$d/c"; mv "$d/c" "$d/code"
) >/dev/null 2>&1 </dev/null &
]]

local function clean(dir)
  for _, f in ipairs(FILES) do
    rex.fs.remove(dir .. "/" .. f)
  end
  rex.fs.remove(dir)
end

function M.sweep()
  for _, e in ipairs(rex.fs.list(ROOT) or {}) do
    local dir = ROOT .. "/" .. e.name
    local beat = rex.fs.stat(dir .. "/beat")
    if e.kind == "directory" and (not beat or rex.time.now() - beat.mtime > 600) then
      clean(dir)
    end
  end
end

local function kill(j)
  local pid = tonumber(rex.fs.read(j.dir .. "/pid") or "")
  if pid then
    rex.exec({ "/bin/kill", tostring(pid) }, { stdout = false, stderr = false, timeout = 5 })
    j.killed = true
  end
end

local function pump(j)
  local st = rex.fs.stat(j.dir .. "/out")
  if not j.on_line or not st or st.size == j.seen then
    return
  end
  j.seen = st.size
  local text = rex.fs.read(j.dir .. "/out") or ""
  while true do
    local nl = text:find("\n", j.at, true)
    if not nl then
      return
    end
    local line = text:sub(j.at, nl - 1)
    j.at = nl + 1
    j.on_line(line)
  end
end

local function step(st, j)
  local now = rex.time.monotonic()
  local code = rex.fs.read(j.dir .. "/code")
  pump(j)
  if code then
    local res = {
      status = tonumber(code:match("%d+")) or -1,
      stdout = rex.fs.read(j.dir .. "/out") or "",
      stderr = rex.fs.read(j.dir .. "/err") or "",
      cancelled = j.cancelled,
      timed_out = j.timed_out,
    }
    clean(j.dir)
    return res
  end
  if now - j.beat > 10 then
    j.beat = now
    rex.fs.write(j.dir .. "/beat", "")
  end
  if now - j.started > j.timeout and not j.timed_out then
    j.timed_out = true
  end
  if (j.cancelled or j.timed_out) and not j.killed then
    kill(j)
  end
  return nil
end

local function poll(st)
  if st.polling then
    return
  end
  st.polling = true
  local pending = st.procs
  st.procs = {}
  local finished = {}
  for _, j in ipairs(pending) do
    local ok, res = pcall(step, st, j)
    if not ok then
      rex.log("error", "ftp job: " .. tostring(res))
      res = { status = -1, stdout = "", stderr = tostring(res) }
    end
    if res then
      finished[#finished + 1] = { j, res }
    else
      table.insert(st.procs, j)
    end
  end
  for _, f in ipairs(finished) do
    local ok, err = pcall(f[1].done, f[2])
    if not ok then
      rex.log("error", "ftp job callback: " .. tostring(err))
      st.msg, st.tone = "Internal error: " .. tostring(err), "error"
    end
  end
  st.polling = false
  if #st.procs == 0 and st.proc_timer then
    st.proc_timer:stop()
    st.proc_timer = nil
  end
  if #finished > 0 then
    st.self:redraw()
  end
end

-- Runs argv in the background. `done` gets { status, stdout, stderr,
-- cancelled, timed_out }. Returns a handle with stop(), or nil and an error.
function M.run(st, argv, opts, done)
  seq = seq + 1
  local dir = string.format("%s/%d-%d-%d", ROOT, math.floor(rex.time.now() * 1000), seq, math.random(1e6))
  rex.fs.mkdir(ROOT)
  local cmd = { "/bin/sh", "-c", RUNNER, "sh", dir }
  for _, a in ipairs(argv) do
    cmd[#cmd + 1] = a
  end
  local r, err = rex.exec(cmd, { stdin = opts.stdin or "", timeout = 10 })
  if not r or not r.ok then
    return nil, err or (r and r.stderr ~= "" and r.stderr) or "could not start"
  end
  local now = rex.time.monotonic()
  local j = { dir = dir, done = done, on_line = opts.on_line, at = 1, seen = 0, started = now, beat = now, timeout = opts.timeout }
  table.insert(st.procs, j)
  if not st.proc_timer then
    st.proc_timer = st.self:every(0.1, function()
      poll(st)
    end)
  end
  return {
    stop = function()
      j.cancelled = true
    end,
  }
end

return M
