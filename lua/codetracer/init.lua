--- codetracer.nvim — CodeTracer's panes in Neovim.
---
--- The plugin is a view over CodeTracer's pane server (`codetracer-tui
--- --pane-server`): the server owns the recording, the debugging session,
--- what is loaded, the layout of each mode and the key bindings; Neovim owns
--- the windows, the source buffers and the user's own configuration. See
--- `:help codetracer`.
local state = require("codetracer.state")
local rpc = require("codetracer.rpc")
local panes = require("codetracer.panes")
local layout = require("codetracer.layout")
local source = require("codetracer.source")
local hl = require("codetracer.highlights")
local images = require("codetracer.images")
local files = require("codetracer.files")
local persist = require("codetracer.persist")
local controls = require("codetracer.controls")
local source_keys = require("codetracer.source_keys")
local tests = require("codetracer.tests")

local M = {}

M.defaults = {
  --- The pane server: a command line, or nil to find `codetracer-tui` on PATH.
  cmd = nil,
  --- Extra environment for the server process.
  env = nil,
  --- Your own bindings in CodeTracer panes, which win over CodeTracer's
  --- keymap: `{ calltrace = { ["<Down>"] = fn_or_rhs }, ["*"] = { … } }`.
  mappings = {},
  --- `j`/`k` do what Down/Up do in a pane, unless you bind them yourself.
  vim_motions = true,
  --- Draw images (the frame viewer's frames and nested panel graphics) through
  --- image.nvim or built-in terminal graphics backends; `false` stays text-only.
  images = true,
  --- Graphics backend: `"auto" | "image.nvim" | "sixel" | "kitty" | "iterm2" | "octant"`.
  images_backend = "auto",
  --- Optional path to CodeTracer's Rich HTML renderer (`ct-md-tui` / `ct-rich-render`).
  graphics_renderer = nil,
  --- Wrap terminal graphics escapes in DEC Synchronized Output (`CSI ? 2026 h/l`).
  sync_output = true,
  --- Optional persistent native frame host command (e.g. `ct-gfx-host`) piped over `jobstart`.
  host_cmd = nil,
  --- Panel roles (§E8): `fileTree = "editor"` cedes the file tree to your own
  --- (netrw, nvim-tree, neo-tree, oil.nvim): CodeTracer's file pane is then
  --- left out of the layouts, and `:CodeTracer sources` lists the recording's
  --- files, opening those not on disk as read-only buffers.
  panels = { fileTree = "codetracer" },
  --- The debugger controls (`:help codetracer-controls`): `"tabline"` draws
  --- them at the right of the tab line when you have not set 'tabline';
  --- `"component"` leaves the tab line to you, with
  --- `require("codetracer").controls()` to place; `"none"` shows none.
  controls = "tabline",
  --- How a control is drawn: `"unicode"` (symbols every font has),
  --- `"nerd"` (Nerd Font Codicons) or `"text"` (labels).
  controls_glyphs = "unicode",
  --- CodeTracer's debugger keys (F10 and the other function-key chords of
  --- your CodeTracer keymap) in the session's source buffer while its tab
  --- page is current; your own mappings win (`:help codetracer-keys`).
  source_keys = true,
  --- Where a test's control goes in the source (`:help codetracer-tests`):
  --- `"gutter"` (a sign, click to record), `"above-line"` (a virtual line
  --- above the test) or `"both"`.
  tests_placement = "gutter",
}

--- The debugger operations offered as `<Plug>(codetracer-…)` mappings.
M.PLUG = {
  "debugger.continue",
  "debugger.reverse-continue",
  "debugger.step-over",
  "debugger.reverse-step-over",
  "debugger.step-into",
  "debugger.reverse-step-into",
  "debugger.step-out",
  "debugger.reverse-step-out",
  "debugger.run-to-entry",
  "debugger.stop",
  "editor.toggle-breakpoint",
}

local function server_cmd()
  if state.opts.cmd then
    return state.opts.cmd
  end
  local exe = vim.env.CODETRACER_TUI or "codetracer-tui"
  return { exe, "--pane-server" }
end
M.server_cmd = server_cmd

-- ---------------------------------------------------------------------------
-- Notifications
-- ---------------------------------------------------------------------------

local session_opened -- defined with the sessions, below

--- `trace/settled`: how a Nim trace ended (Editor-Hosted-Front-Ends §E12).
--- Its start was the answer to the operation ("Tracing macro expansion...");
--- a trace that records nothing opens no session, so without this the
--- message line kept saying "Tracing..." after the compiler had refused.
--- A recording that opened is announced by `session/opened` as well.
function M.trace_settled(params)
  local message = params.message ~= nil and params.message ~= "" and params.message
    or (params.outcome == "done" and "the trace is recorded" or "the trace recorded nothing")
  vim.notify("codetracer: " .. message, params.outcome == "done" and vim.log.levels.INFO or vim.log.levels.WARN)
end

local function on_notification(method, params)
  local session = params.session and state.sessions[params.session]
  if method == "pane/content" then
    if session then
      panes.apply_content(session, params)
    end
  elseif method == "pane/keymap" then
    if session and params.pane == "editor" then
      source_keys.apply(session, params)
    elseif session then
      panes.apply_keymap(session, params)
    end
  elseif method == "layout/changed" then
    if session and session.pending_adopt then
      -- A restored session (`:mksession`): its windows are the editor's.
      session.mode = params.mode
      session.layout = params.layout
      if params.mode == session.pending_adopt.mode then
        local adopt = session.pending_adopt
        session.pending_adopt = nil
        persist.adopt(session, adopt)
      end
    elseif session then
      local same = session.mode == params.mode and vim.deep_equal(session.layout, params.layout)
      session.mode = params.mode
      if not same or session.tab == nil or not vim.api.nvim_tabpage_is_valid(session.tab) then
        layout.realise(session, params.layout)
      end
    end
  elseif method == "session/position" then
    if session then
      source.apply_position(session, params)
    end
  elseif method == "source/show" then
    if session then
      files.show(session, params.file, params.line, params.column)
    end
  elseif method == "source/decorations" then
    if session then
      source.apply_decorations(session, params)
    end
  elseif method == "session/opened" then
    session_opened(params)
  elseif method == "controls/state" then
    if session then
      controls.apply(session, params)
    end
  elseif method == "collab/status" then
    if session then
      session.collab = params
      controls.sync()
      vim.cmd.redrawtabline()
      pcall(vim.cmd, 'echon ""')
    end
  elseif method == "source/tests" then
    if session then
      tests.apply(session, params)
    end
  elseif method == "trace/settled" then
    M.trace_settled(params)
  end
  vim.api.nvim_exec_autocmds(
    "User",
    { pattern = "CodeTracerNotification", data = { method = method, params = params } }
  )
end

-- ---------------------------------------------------------------------------
-- The connection
-- ---------------------------------------------------------------------------

--- Run `fn(conn)` once the server is up, starting it if needed.
function M.with_server(fn)
  if state.conn and not state.conn.closed then
    fn(state.conn)
    return
  end
  table.insert(state.waiting, fn)
  if state.starting then
    return
  end
  state.starting = true
  rpc.start({
    cmd = server_cmd(),
    env = state.opts.env,
    capabilities = { media = images.media(), tabs = true, mouseResize = true },
    on_notification = on_notification,
    on_exit = function(code)
      state.conn = nil
      state.sessions = {}
      if code ~= 0 and not M._stopping then
        vim.notify("codetracer: the pane server exited with status " .. tostring(code), vim.log.levels.WARN)
      end
      M._stopping = false
    end,
  }, function(conn, err)
    state.starting = false
    local waiting = state.waiting
    state.waiting = {}
    if conn == nil then
      vim.notify("codetracer: " .. tostring(err), vim.log.levels.ERROR)
      return
    end
    state.conn = conn
    for _, f in ipairs(waiting) do
      f(conn)
    end
  end)
end

--- Stop the server (and with it every session).
function M.stop(on_done)
  M._stopping = true
  for _, s in pairs(state.sessions) do
    if s.tab and vim.api.nvim_tabpage_is_valid(s.tab) and #vim.api.nvim_list_tabpages() > 1 then
      pcall(vim.cmd, "tabclose " .. vim.api.nvim_tabpage_get_number(s.tab))
    end
  end
  state.sessions = {}
  controls.sync()
  rpc.stop(state.conn, on_done)
end

-- ---------------------------------------------------------------------------
-- Sessions
-- ---------------------------------------------------------------------------

--- The plugin's record of a session the server opened (`session/open`'s
--- answer, or `session/opened`).
function M.new_session(trace, result)
  local session = {
    id = result.session,
    trace = trace,
    mode = result.mode,
    layout = result.layout,
    panes = {},
    windows = {},
    expected_sizes = {},
    realising = false,
    graphics = result.graphics,
    title = result.title,
  }
  state.sessions[session.id] = session
  M.operations(function() end)
  return session
end

--- A recording the server opened itself — a test recorded from the Test
--- Results pane or the source, a Nim trace — shown in a tab page of its own.
--- With `replaces` (the "current tab" placement) the session it replaces is
--- closed once the new one is shown.
session_opened = function(params)
  if state.sessions[params.session] then
    return
  end
  local session = M.new_session(params.trace, params)
  layout.realise(session, params.layout)
  local old = params.replaces and state.sessions[params.replaces]
  if old then
    M.close(old)
  end
  vim.notify("codetracer: opened " .. (params.title ~= "" and params.title or params.trace), vim.log.levels.INFO)
end

--- Open a recording, or a project, in a new session, in its own tab page.
--- A folder is sent as a `project` (Editor-Hosted-Front-Ends §E9): the
--- server opens the recording when the folder holds one, as `ct` does, and
--- otherwise an Edit-mode session on the project, with no recording.
---@param trace string the recording's or the project's folder
---@param cb fun(session: codetracer.Session|nil, err: string|nil)|nil
---@param adopt {tab: integer, windows: table<integer, string>, mode: string}|nil
---  windows a restored session file kept for it (`persist`), adopted instead
---  of building the layout afresh
function M.open(trace, cb, adopt)
  trace = vim.fn.fnamemodify(vim.fn.expand(trace), ":p"):gsub("/$", "")
  local params = vim.fn.isdirectory(trace) == 1 and { project = trace } or { trace = trace }
  M.with_server(function(conn)
    rpc.request(conn, "session/open", params, function(err, result)
      if err then
        vim.notify(
          "codetracer: cannot open " .. trace .. ": " .. (err.message or vim.inspect(err)),
          vim.log.levels.ERROR
        )
        if cb then
          cb(nil, err.message)
        end
        return
      end
      local session = M.new_session(trace, result)
      if adopt and adopt.tab and vim.api.nvim_tabpage_is_valid(adopt.tab) then
        session.pending_adopt = adopt
        if result.mode == adopt.mode then
          session.pending_adopt = nil
          persist.adopt(session, adopt)
        else
          M.run("session.toggle-product-mode", nil, session)
        end
      else
        layout.realise(session, result.layout)
      end
      if cb then
        cb(session, nil)
      end
    end)
  end)
end

--- Make `session` the one the server acts on and show its tab page.
function M.activate(session)
  if session.tab and vim.api.nvim_tabpage_is_valid(session.tab) then
    if vim.api.nvim_get_current_tabpage() ~= session.tab then
      vim.api.nvim_set_current_tabpage(session.tab)
      return -- TabEnter activates it
    end
  end
  rpc.request(state.conn, "session/activate", { session = session.id })
end

--- Close a session and its tab page.
function M.close(session)
  session = session or state.current_session()
  if session == nil then
    return
  end
  rpc.request(state.conn, "session/close", { session = session.id })
  state.sessions[session.id] = nil
  controls.sync()
  if session.tab and vim.api.nvim_tabpage_is_valid(session.tab) and #vim.api.nvim_list_tabpages() > 1 then
    pcall(vim.cmd, "tabclose " .. vim.api.nvim_tabpage_get_number(session.tab))
  end
end

--- Pick a session to show (`vim.ui.select`).
function M.pick_session()
  rpc.request(state.conn, "session/list", nil, function(err, list)
    if err or list == nil or #list == 0 then
      vim.notify("codetracer: no sessions", vim.log.levels.INFO)
      return
    end
    vim.ui.select(list, {
      prompt = "CodeTracer session",
      format_item = function(s)
        return ("%s%s [%s]"):format(s.active and "* " or "  ", s.title ~= "" and s.title or s.trace, s.mode)
      end,
    }, function(choice)
      if choice and state.sessions[choice.session] then
        M.activate(state.sessions[choice.session])
      end
    end)
  end)
end

--- Run a catalogued operation on the current session (`:CodeTracer
--- step-over`), or a pane operation with its arguments.
function M.run(operation, argument, session)
  session = session or state.current_session()
  if session == nil then
    vim.notify("codetracer: this tab page shows no CodeTracer session", vim.log.levels.WARN)
    return
  end
  local _, pane = state.pane_of_buf(vim.api.nvim_get_current_buf())
  local params = { session = session.id, operation = M.resolve_operation(operation) }
  if argument and argument ~= "" then
    params.argument = argument
  end
  if pane then
    params.pane = pane.name
  end
  rpc.request(state.conn, "operation/run", params, function(err, result)
    if err then
      vim.notify("codetracer: " .. operation .. ": " .. (err.message or vim.inspect(err)), vim.log.levels.WARN)
    elseif result and result.ok == false then
      -- Refused: disabled now, or nothing this session can do; the reason
      -- is the server's (`:help codetracer-commands`).
      vim.notify("codetracer: " .. operation .. ": " .. tostring(result.detail), vim.log.levels.WARN)
    elseif result and result.detail and result.detail ~= "" then
      vim.notify("codetracer: " .. result.detail, vim.log.levels.INFO)
    end
  end)
end

--- `step-over` → `debugger.step-over`: a short name is the catalogue entry it
--- uniquely ends.
function M.resolve_operation(name)
  local ops = state.operations or {}
  for _, o in ipairs(ops) do
    if o.name == name then
      return name
    end
  end
  local found = nil
  for _, o in ipairs(ops) do
    if o.name:sub(-#name - 1) == "." .. name then
      if found then
        return name -- ambiguous: let the server say so
      end
      found = o.name
    end
  end
  return found or name
end

--- The operation catalogue, asked once.
function M.operations(cb)
  if state.operations then
    cb(state.operations)
    return
  end
  M.with_server(function(conn)
    rpc.request(conn, "operations/list", nil, function(err, result)
      if not err then
        state.operations = result
      end
      cb(state.operations or {})
    end)
  end)
end

--- An nvim-dap adapter for the active session (§Q3): the server's DAP
--- endpoint drives the same session the panes show.
function M.dap_adapter()
  local info = state.conn and state.conn.info
  local dap = info and info.capabilities and info.capabilities.dap
  if dap == nil or dap == vim.NIL then
    return nil
  end
  return { type = "server", host = dap.host, port = dap.port }
end

-- ---------------------------------------------------------------------------
-- The command
-- ---------------------------------------------------------------------------

local SUBCOMMANDS = {
  open = function(args)
    M.open(args[1] or vim.fn.getcwd())
  end,
  close = function()
    M.close()
  end,
  sessions = function()
    M.pick_session()
  end,
  mode = function()
    M.run("session.toggle-product-mode")
  end,
  ["stack-next"] = function()
    local s = state.current_session()
    if s then
      layout.stack_next(s, vim.api.nvim_get_current_win(), 1)
    end
  end,
  ["stack-previous"] = function()
    local s = state.current_session()
    if s then
      layout.stack_next(s, vim.api.nvim_get_current_win(), -1)
    end
  end,
  stop = function()
    M.stop()
  end,
  frames = function()
    local s = state.current_session()
    if s then
      images.toggle_frames(s)
    end
  end,
  graphics = function(args)
    require("codetracer.graphics_panel").open(args[1])
  end,
  -- Generated-Code-Listing §13.4: the generated C of the line under the
  -- cursor, and the stop's machine code, in the Low Level Code pane (the
  -- server places it beside the source).
  ["generated-c"] = function()
    require("codetracer.menu").run("view.generated-c-source")
  end,
  ["low-level"] = function()
    M.run("view.low-level-code")
  end,
  -- Editor-Hosted-Front-Ends §E15: Toggle Macro Expansion on the macro call
  -- under the cursor. The server places the Macro Expansion pane beside the
  -- source when the expansion opens; a step inside it is that pane's `▸` row.
  ["macro-expansion"] = function()
    require("codetracer.menu").run("editor.toggle-macro-expansion")
  end,
  ["test-at-cursor"] = function(args)
    tests.at_cursor(args[1] == "here")
  end,
  sources = function()
    local s = state.current_session()
    if s then
      files.pick_source(s)
    end
  end,
  join = function(args)
    local url = args[1]
    if url == nil or url == "" then
      vim.notify("codetracer: usage :CodeTracer join <room-url> [trace-folder]", vim.log.levels.WARN)
      return
    end
    M.join(url, args[2])
  end,
  follow = function(args)
    local want = nil
    if args[1] == "on" or args[1] == "true" then
      want = true
    elseif args[1] == "off" or args[1] == "false" then
      want = false
    end
    M.follow(want)
  end,
}

--- Join a live cross-surface collaborative debugging room (`ws://` or `http://`).
function M.join(url, trace, cb)
  local function do_join(session)
    M.with_server(function(conn)
      rpc.request(conn, "session/collab-join", {
        session = session.id,
        url = url,
        surface = "nvim",
        name = "Neovim",
      }, function(err, res)
        if err then
          vim.notify("codetracer join failed: " .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
          if cb then
            cb(nil, err)
          end
          return
        end
        session.collab = res
        controls.sync()
        vim.cmd.redrawtabline()
        vim.notify("codetracer: " .. (res.summary or ("joined room " .. tostring(res.roomId))), vim.log.levels.INFO)
        if cb then
          cb(res)
        end
      end)
    end)
  end

  local current = state.current_session()
  if trace ~= nil and trace ~= "" then
    M.open(trace, function(session)
      if session then
        do_join(session)
      end
    end)
  elseif current ~= nil then
    do_join(current)
  else
    vim.notify("codetracer: open a trace first or pass :CodeTracer join <url> <trace-folder>", vim.log.levels.WARN)
  end
end

--- Toggle or set Follow mode in the active collaborative debugging room.
function M.follow(following, cb)
  local session = state.current_session()
  if session == nil then
    vim.notify("codetracer: no active session", vim.log.levels.WARN)
    return
  end
  local params = { session = session.id }
  if following ~= nil then
    params.following = following
  end
  M.with_server(function(conn)
    rpc.request(conn, "session/collab-follow", params, function(err, res)
      if err then
        vim.notify("codetracer follow failed: " .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
        if cb then
          cb(nil, err)
        end
        return
      end
      session.collab = res
      controls.sync()
      vim.cmd.redrawtabline()
      vim.notify("codetracer: " .. (res.summary or "follow updated"), vim.log.levels.INFO)
      if cb then
        cb(res)
      end
    end)
  end)
end

function M.command(opts)
  local args = opts.fargs
  local sub = table.remove(args, 1)
  if sub == nil then
    M.pick_session()
    return
  end
  local f = SUBCOMMANDS[sub]
  if f then
    f(args)
    return
  end
  M.run(sub, table.concat(args, " "))
end

function M.complete(arglead, cmdline)
  local words = vim.split(cmdline, "%s+", { trimempty = true })
  if #words > 2 or (#words == 2 and arglead == "") then
    if words[2] == "open" then
      return vim.fn.getcompletion(arglead, "dir")
    end
    return {}
  end
  local out = vim.tbl_keys(SUBCOMMANDS)
  for _, o in ipairs(state.operations or {}) do
    out[#out + 1] = o.name
    local short = o.name:match("%.([^%.]+)$")
    if short then
      out[#out + 1] = short
    end
  end
  table.sort(out)
  return vim.tbl_filter(function(c)
    return c:sub(1, #arglead) == arglead
  end, vim.fn.uniq(out))
end

-- ---------------------------------------------------------------------------
-- Setup
-- ---------------------------------------------------------------------------

local group = nil

function M.setup(opts)
  state.opts = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  hl.setup()
  group = vim.api.nvim_create_augroup("codetracer", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = hl.setup })
  -- The source buffer's debugger keys follow the tab page and its source
  -- window (`source_keys.sync`).
  -- Nim's compile-time tracing in the right-click menu (`menu.lua`).
  vim.api.nvim_create_autocmd("MenuPopup", {
    group = group,
    callback = function()
      require("codetracer.menu").on_popup()
    end,
  })
  -- A source buffer shown: its tests (`source/tests`), if a session holds
  -- them.
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    callback = function(ev)
      tests.on_buf(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "TabEnter", "TabLeave", "BufWinEnter", "WinEnter" }, {
    group = group,
    callback = function()
      vim.schedule(source_keys.sync)
    end,
  })
  for _, op in ipairs(M.PLUG) do
    local short = op:match("%.([^%.]+)$")
    vim.keymap.set("n", "<Plug>(codetracer-" .. short .. ")", function()
      M.run(op)
    end, { desc = "codetracer: " .. op })
  end
  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      local s = state.current_session()
      if s then
        layout.check_sizes(s)
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      local win = tonumber(ev.match)
      for _, s in pairs(state.sessions) do
        if s.windows and s.windows[win] then
          layout.window_closed(s, win)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = group,
    callback = function()
      local s = state.current_session()
      if s and state.conn then
        rpc.request(state.conn, "session/activate", { session = s.id })
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "WinScrolled", "CursorMoved", "BufWinEnter" }, {
    group = group,
    callback = function()
      local s = state.current_session()
      if s and s.editor_win == vim.api.nvim_get_current_win() then
        source.report_viewport(s)
        source.report_cursor(s)
      end
    end,
  })
  vim.api.nvim_create_autocmd("SessionWritePost", {
    group = group,
    callback = function()
      persist.write(vim.v.this_session)
    end,
  })
  files.attach(group)
  images.attach(group)
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      images.clear_all()
      if state.conn then
        M._stopping = true
        rpc.stop(state.conn)
      end
    end,
  })
end

--- The debugger controls of the current tab page's session, as a status line
--- or tab line component (`:help codetracer-controls`): "" outside a session.
function M.controls()
  return controls.component()
end

return M
