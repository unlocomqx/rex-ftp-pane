local store = require("rex_ftp_pane.store")
local proc = require("rex_ftp_pane.proc")
local R = require("rex_ftp_pane.remote")
local ui = require("rex_ftp_pane.ui")

math.randomseed(math.floor(rex.time.now() * 1000) % 2 ^ 31)

local swept = false

local function state(self)
  local st = self.cache.st
  if not st then
    st = { self = self, screen = "hosts", ui = {}, asks = {}, keywait = {}, procs = {}, xfers = {}, active = {}, jobs = 0, log = {}, compared = {} }
    self.cache.st = st
    -- draw can't touch the disk or start commands, so loading waits a moment.
    self:after(0, function()
      if not swept then
        swept = true
        proc.sweep()
      end
      store.hosts()
      st.ready = true
      local h = self.state.host and store.find(self.state.host)
      if h then
        R.connect(st, h, self.state.cwd)
      end
      self:redraw()
    end)
  end
  return st
end

local function connected(self)
  local st = state(self)
  if not st.conn then
    error("not connected to a host", 0)
  end
  return st
end

rex.block_type({
  name = "com.unlocomqx.ftp.panel",
  title = "FTP",
  description = "SFTP, FTP and FTPS: saved hosts, transfers, folder sync and upload on save.",
  draw = function(self, frame)
    local st = state(self)
    if st.ready then
      ui.draw(st, frame)
    end
  end,
  key = function(self, ev)
    local st = state(self)
    if st.ready then
      ui.key(st, ev)
    end
  end,
  on = {
    mouse = function(self, ev)
      local st = state(self)
      if st.ready then
        ui.mouse(st, ev)
      end
    end,
    paste = function(self, ev)
      local st = state(self)
      if st.ready then
        ui.paste(st, ev)
      end
    end,
  },
  methods = {
    status = {
      description = "The host, folder, selection and last message",
      args = {},
      run = function(self)
        local st = state(self)
        local c = st.conn
        local names, sel = {}, {}
        for i, e in ipairs(c and c.entries or {}) do
          names[i] = e.name
        end
        if c and st.ui.browse then
          for i, e in ipairs(ui.selected(st)) do
            sel[i] = e.name
          end
        end
        return {
          screen = st.screen,
          host = c and (c.h.name or c.h.host),
          cwd = c and c.cwd,
          loading = c and c.loading or false,
          busy = st.jobs > 0,
          entries = rex.json.array(names),
          selected = rex.json.array(sel),
          message = st.msg,
          tone = st.tone,
          error = c and c.err,
          question = st.asks[1] and st.asks[1].title,
        }
      end,
    },
    connect = {
      description = "Connect to a saved host by name or ID",
      args = { host = "string" },
      run = function(self, args)
        for _, h in ipairs(store.hosts()) do
          if h.id == args.host or h.name == args.host then
            ui.connect(state(self), h.id)
            return {}
          end
        end
        error("no saved host named " .. args.host, 0)
      end,
    },
    go_to = {
      description = "Open a folder on the connected host",
      args = { path = "string" },
      run = function(self, args)
        local st = connected(self)
        R.list(st, require("rex_ftp_pane.util").resolve(st.conn.cwd, args.path))
        return {}
      end,
    },
    refresh = {
      description = "List the open folder again",
      args = {},
      run = function(self)
        local st = connected(self)
        R.list(st, st.conn.cwd)
        return {}
      end,
    },
  },
})
