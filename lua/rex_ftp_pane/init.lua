local M = {}

-- opts.open: a program and arguments that open a file, such as { "zed" }.
-- Without it, files open in $VISUAL, $EDITOR or vi in a split. What the user
-- picks in the panel wins over this.
function M.setup(opts)
  if not rex.plugin then
    return
  end
  opts = opts or {}
  rex.plugin({
    name = "rex-ftp-pane",
    module = "rex_ftp_pane.block",
    settings = { open = opts.open, data_dir = opts.data_dir, service = opts.service },
  })
  rex.action({
    name = "ftp_open_panel",
    title = "FTP: Open panel",
    run = function(ctx)
      local _, err = rex.session.new_split({
        session_id = ctx.session_id,
        direction = "horizontal",
        side = "after",
        ratio = 0.55,
        focus = true,
        layout = rex.layout.block({ flavor = "com.unlocomqx.ftp.panel" }),
      })
      if err then
        error(type(err) == "table" and err.message or tostring(err), 0)
      end
    end,
  })
end

return M
