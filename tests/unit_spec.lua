--- Unit tests that need no pane server: key spellings, style → group names,
--- and layout pruning. Run: nvim --headless --clean -u NONE -c "luafile tests/unit_spec.lua"
vim.opt.runtimepath:prepend(vim.fn.getcwd())
package.path = vim.fn.getcwd() .. "/tests/?.lua;" .. package.path
local t = require("harness")
local keys = require("codetracer.keys")
local hl = require("codetracer.highlights")

t.case("CodeTracer key spellings become Neovim keys", function()
  local cases = {
    ["Ctrl+F5"] = "<C-F5>",
    ["Alt+Left"] = "<M-Left>",
    ["Shift+G"] = "G",
    ["g g"] = "gg",
    ["r c"] = "rc",
    ["Up"] = "<Up>",
    ["Enter"] = "<CR>",
    ["Escape"] = "<Esc>",
    ["PageDown"] = "<PageDown>",
    ["Ctrl+B"] = "<C-b>",
    ["Alt+Shift+I"] = "<M-S-i>",
    ["Ctrl+K Ctrl+Down"] = "<C-k><C-Down>",
    ["Shift+F10"] = "<S-F10>",
    ["/"] = "/",
    ["["] = "[",
    ["Ctrl+,"] = "<C-,>",
    ["Alt+`"] = "<M-`>",
    ["Ctrl+Tab"] = "<C-Tab>",
  }
  for from, to in pairs(cases) do
    t.eq(keys.to_lhs(from), to, from)
  end
  -- Keys Neovim cannot express are not installed rather than mistranslated.
  t.eq(keys.to_lhs("Alt"), nil, "a lone modifier")
  t.eq(keys.to_lhs("Ctrl+Shift+-"), nil, "Shift on a symbol")
  t.eq(keys.to_lhs(""), nil, "empty")
end)

t.case("a key is the same key however it is written", function()
  t.eq(keys.canonical("<c-f5>"), keys.canonical("<C-F5>"), "case of a key name")
  t.eq(keys.canonical(keys.to_lhs("Enter")), keys.canonical("<cr>"), "Enter is <CR>")
end)

t.case("a semantic style names a CodeTracer highlight group", function()
  t.eq((hl.group_of("ct.value-modified")), "CodeTracerValueModified", "group name")
  t.eq((hl.group_of("ct.surface-active-row")), "CodeTracerSurfaceActiveRow", "group name")
  t.eq(hl.default_link("value-modified"), "DiffChange", "exact rule")
  t.eq(hl.default_link("syntax-keyword-type"), "Keyword", "prefix rule")
  t.eq(hl.default_link("never-heard-of-it"), "Normal", "fallback")
  -- The group links by default, so a colour scheme can restyle it.
  local g = hl.group("ct.call-return")
  local def = vim.api.nvim_get_hl(0, { name = g })
  t.eq(def.link, "Type", "default link")
end)

t.case("a trace's outcome replaces its 'Tracing...' on the message line", function()
  local ct = require("codetracer")
  local shown = {}
  local notify = vim.notify
  vim.notify = function(msg, level)
    shown[#shown + 1] = { msg = msg, level = level }
  end
  ct.trace_settled({ session = 1, outcome = "failed", message = "tracing.nim(2, 16) Error: type mismatch" })
  ct.trace_settled({ session = 1, outcome = "done", message = "Trace static block: recorded trace.json" })
  ct.trace_settled({ session = 1, outcome = "failed", message = "" })
  vim.notify = notify
  t.eq(#shown, 3, "one message per outcome")
  t.eq(shown[1].msg, "codetracer: tracing.nim(2, 16) Error: type mismatch", "the refusal's words")
  t.eq(shown[1].level, vim.log.levels.WARN, "a refusal warns")
  t.eq(shown[2].level, vim.log.levels.INFO, "a recording informs")
  t.eq(shown[3].msg, "codetracer: the trace recorded nothing", "an empty message still says how it ended")
end)

t.case("a layout keeps only what the editor can show", function()
  local state = require("codetracer.state")
  state.conn = { info = { capabilities = { panes = { "calltrace", "state", "eventLog" } } } }
  local layout = require("codetracer.layout")
  local tree = layout.prune({
    kind = "row",
    children = {
      {
        kind = "stack",
        activeIndex = 2,
        weight = 10,
        children = {
          { kind = "pane", pane = "agentActivity" },
          { kind = "pane", pane = "state" },
          { kind = "pane", pane = "calltrace" },
        },
      },
      { kind = "pane", pane = "editor", weight = 30 },
      { kind = "pane", pane = "testResults", weight = 5 },
    },
  })
  t.eq(#tree.children, 2, "the undrawable leaf is dropped")
  t.eq(layout.shown_pane(tree.children[1]), "calltrace", "the stack's active child, counted among the kept")
  t.eq(#tree.children[1].children, 2, "the stack keeps its drawable children")
  local single = layout.prune({ kind = "column", weight = 7, children = { { kind = "pane", pane = "state" } } })
  t.eq(single.kind, "pane", "a container of one is that one")
  t.eq(single.weight, 7, "at the container's weight")
  state.conn = nil
end)

-- A stand-in for image.nvim, recording what the plugin asks of it. Justified:
-- the question here is the plugin's own logic (when to declare the image
-- medium, what to hand the image plugin), which a real image.nvim would
-- answer only through a terminal graphics protocol a headless Neovim lacks.
local function stub_image()
  local calls = {}
  package.loaded["image"] = nil
  package.preload["image"] = function()
    return {
      clear = function() end,
      from_file = function(path, opts)
        local f = io.open(path, "rb")
        local bytes = f and f:read("*a") or nil
        if f then
          f:close()
        end
        local img = { path = path, opts = opts, bytes = bytes, rendered = false, cleared = false }
        function img.render(self)
          self.rendered = true
        end
        function img.clear(self)
          self.cleared = true
        end
        calls[#calls + 1] = img
        return img
      end,
    }
  end
  return calls
end

local function no_image()
  package.loaded["image"] = nil
  package.preload["image"] = nil
end

t.case("the image medium is declared only with an image plugin installed", function()
  local state = require("codetracer.state")
  local images = require("codetracer.images")
  state.opts = {}
  no_image()
  t.eq(images.media(), { "text" }, "no image plugin: text only")
  stub_image()
  t.eq(images.media(), { "text", "image" }, "image.nvim installed: text and image")
  state.opts = { images = false }
  t.eq(images.media(), { "text" }, "images turned off: text only")
  state.opts = {}
  no_image()
end)

t.case("a frame is drawn through the image plugin, once per frame", function()
  local state = require("codetracer.state")
  local images = require("codetracer.images")
  state.opts = {}
  local calls = stub_image()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "Frame 1 of 3", "", "", "" })
  vim.api.nvim_win_set_buf(0, buf)
  local pane = { name = "frameViewer", buf = buf, rows = { [0] = { text = "Frame 1 of 3" } } }
  local png = "\137PNG\r\n\26\n-not-really-a-png"
  local image = { mediaType = "image/png", encoding = "base64", data = vim.base64.encode(png), frame = 0 }
  images.show({ id = 1 }, pane, image)
  t.eq(#calls, 1, "one image")
  t.eq(calls[1].bytes, png, "the decoded PNG bytes")
  t.eq(calls[1].opts.buffer, buf, "in the pane's buffer")
  t.eq(calls[1].opts.window, vim.api.nvim_get_current_win(), "in its window")
  t.eq(calls[1].opts.y, 1, "below the pane's text rows")
  t.check(calls[1].rendered, "rendered")
  images.show({ id = 1 }, pane, image)
  t.eq(#calls, 1, "the same frame is not drawn twice")
  images.show({ id = 1 }, pane, vim.tbl_extend("force", image, { frame = 1 }))
  t.eq(#calls, 2, "a new frame is drawn")
  t.check(calls[1].cleared, "the previous frame is cleared")
  images.clear(pane)
  t.check(calls[2].cleared, "and the last one on close")
  no_image()
end)

t.case("ceding the file tree role leaves CodeTracer's file pane out", function()
  local state = require("codetracer.state")
  local layout = require("codetracer.layout")
  state.conn = { info = { capabilities = { panes = { "calltrace", "fileTree" } } } }
  local lay = {
    kind = "row",
    children = {
      { kind = "pane", pane = "fileTree", weight = 1 },
      { kind = "pane", pane = "editor", weight = 3 },
      { kind = "pane", pane = "calltrace", weight = 2 },
    },
  }
  state.opts = { panels = { fileTree = "codetracer" } }
  t.eq(#layout.prune(lay).children, 3, "CodeTracer's file pane by default")
  state.opts = { panels = { fileTree = "editor" } }
  local pruned = layout.prune(lay)
  t.eq(#pruned.children, 2, "ceded: no file pane")
  t.eq(layout.shown_pane(pruned.children[1]), "editor", "the editor takes its place")
  state.opts = {}
  state.conn = nil
end)

-- A pane-server stand-in (tests/standin_pane_server.lua): speaks the same
-- JSON-RPC framing, needs no CodeTracer build. Each case gets its own
-- process and a pid file from `tempname()`, so the cases hold on Windows
-- and macOS, as a user or as root, without a shared fixed name.
local standin_script = vim.fn.getcwd() .. "/tests/standin_pane_server.lua"

local function standin_cmd(mode, pidfile, delay_ms)
  local cmd = { vim.v.progpath, "--clean", "-u", "NONE", "-l", standin_script, mode, pidfile }
  if delay_ms then
    cmd[#cmd + 1] = tostring(delay_ms)
  end
  return cmd
end

local function read_pid(pidfile)
  local f = io.open(pidfile, "r")
  if not f then
    return nil
  end
  local text = f:read("*a") or ""
  f:close()
  return tonumber(text)
end

local function pid_alive(pid)
  if not pid then
    return false
  end
  return vim.uv.kill(pid, 0) == 0
end

local function wait_pid(pidfile)
  local pid
  t.wait_for(function()
    pid = read_pid(pidfile)
    return pid ~= nil
  end, 5000, "the stand-in to write its pid")
  return pid
end

local function wait_gone(pid, timeout, what)
  return t.wait_for(function()
    return not pid_alive(pid)
  end, timeout or 5000, what or "the stand-in process to end")
end

local function start_opts(cmd)
  return {
    cmd = cmd,
    capabilities = { media = { "text" }, tabs = true, mouseResize = true },
    on_notification = function() end,
  }
end

local function cleanup_pid(pid, pidfile)
  if pid and pid_alive(pid) then
    pcall(vim.uv.kill, pid, 15)
    t.wait_for(function()
      return not pid_alive(pid)
    end, 2000)
    if pid_alive(pid) then
      pcall(vim.uv.kill, pid, 9)
    end
  end
  os.remove(pidfile)
end

t.case("initialize refused: on_ready once, then the child is ended", function()
  local rpc = require("codetracer.rpc")
  local pidfile = vim.fn.tempname()
  local ready_calls, ready_conn, ready_err = 0, "unset", nil
  local conn = rpc.start(start_opts(standin_cmd("error", pidfile)), function(c, err)
    ready_calls = ready_calls + 1
    ready_conn = c
    ready_err = err
  end)
  t.check(conn ~= nil and conn.client ~= nil, "start returns the connection")
  local pid = wait_pid(pidfile)
  t.check(pid_alive(pid), "the stand-in is running after initialize was refused")
  t.wait_for(function()
    return ready_calls > 0
  end, 5000, "on_ready after the initialize error")
  t.eq(ready_calls, 1, "on_ready is called exactly once")
  t.eq(ready_conn, nil, "on_ready gets no connection")
  t.check(
    type(ready_err) == "string" and ready_err:find("initialize failed:", 1, true) ~= nil,
    "the initialize error is reported: " .. tostring(ready_err)
  )
  wait_gone(pid, 5000, "the refused server's process to end")
  t.eq(ready_calls, 1, "on_ready is still called exactly once after the child ends")
  cleanup_pid(pid, pidfile)
end)

t.case("checkhealth: a server that never answers is ended after the wait", function()
  local health = require("codetracer.health")
  local ct = require("codetracer")
  local state = require("codetracer.state")
  local pidfile = vim.fn.tempname()
  ct.setup({ cmd = standin_cmd("silent", pidfile) })
  state.conn = nil
  -- The user's wait stays 10 s; the test shortens it when the check allows.
  health.INIT_WAIT_MS = 400
  local reports = {}
  local orig = {
    start = vim.health.start,
    ok = vim.health.ok,
    warn = vim.health.warn,
    error = vim.health.error,
    info = vim.health.info,
  }
  vim.health.start = function() end
  vim.health.ok = function(msg)
    reports[#reports + 1] = { kind = "ok", msg = msg }
  end
  vim.health.warn = function(msg)
    reports[#reports + 1] = { kind = "warn", msg = msg }
  end
  vim.health.error = function(msg)
    reports[#reports + 1] = { kind = "error", msg = msg }
  end
  vim.health.info = function(msg)
    reports[#reports + 1] = { kind = "info", msg = msg }
  end
  health.check()
  vim.health.start = orig.start
  vim.health.ok = orig.ok
  vim.health.warn = orig.warn
  vim.health.error = orig.error
  vim.health.info = orig.info
  health.INIT_WAIT_MS = 10000
  local pid = wait_pid(pidfile)
  local warned = false
  for _, r in ipairs(reports) do
    if r.kind == "warn" and r.msg == "the pane server did not answer within 10 s" then
      warned = true
    end
  end
  t.check(warned, "the unanswered wait still warns in the same words: " .. vim.inspect(reports))
  wait_gone(pid, 5000, "the unanswered health-check server to end")
  cleanup_pid(pid, pidfile)
end)

t.case("a successful start still hands back a live connection", function()
  local rpc = require("codetracer.rpc")
  local pidfile = vim.fn.tempname()
  local ready_calls, ready_conn, ready_err = 0, nil, "unset"
  local conn = rpc.start(start_opts(standin_cmd("ok", pidfile)), function(c, err)
    ready_calls = ready_calls + 1
    ready_conn = c
    ready_err = err
  end)
  local pid = wait_pid(pidfile)
  t.wait_for(function()
    return ready_calls > 0
  end, 5000, "on_ready after a successful initialize")
  t.eq(ready_calls, 1, "on_ready once")
  t.eq(ready_err, nil, "no error")
  t.check(ready_conn == conn, "the same connection")
  t.eq(conn.info.protocolVersion, 1, "protocol 1")
  t.check(pid_alive(pid), "the server stays up after a successful start")
  local stopped = false
  rpc.stop(conn, function()
    stopped = true
  end)
  t.wait_for(function()
    return stopped
  end, 5000, "shutdown")
  wait_gone(pid, 5000, "the server to exit after shutdown")
  cleanup_pid(pid, pidfile)
end)

t.case("stop waits for a slow shutdown answer", function()
  local rpc = require("codetracer.rpc")
  local pidfile = vim.fn.tempname()
  local ready = false
  local conn = rpc.start(start_opts(standin_cmd("slow_shutdown", pidfile, 800)), function(c)
    ready = c ~= nil
  end)
  local pid = wait_pid(pidfile)
  t.wait_for(function()
    return ready
  end, 5000, "initialize")
  local stopped = false
  local t0 = vim.uv.now()
  rpc.stop(conn, function()
    stopped = true
  end)
  t.wait_for(function()
    return stopped
  end, 5000, "slow shutdown")
  t.check(vim.uv.now() - t0 >= 700, "stop waited for the slow shutdown answer")
  wait_gone(pid, 5000, "the server to exit after the slow shutdown")
  cleanup_pid(pid, pidfile)
end)

t.case("an unknown protocol still stops the server", function()
  local rpc = require("codetracer.rpc")
  local pidfile = vim.fn.tempname()
  local ready_calls, ready_err = 0, nil
  rpc.start(start_opts(standin_cmd("unknown", pidfile)), function(_, err)
    ready_calls = ready_calls + 1
    ready_err = err
  end)
  local pid = wait_pid(pidfile)
  t.wait_for(function()
    return ready_calls > 0
  end, 5000, "on_ready for an unknown protocol")
  t.eq(ready_calls, 1, "on_ready once")
  t.check(
    type(ready_err) == "string" and ready_err:find("protocol 99", 1, true) ~= nil,
    "the protocol error: " .. tostring(ready_err)
  )
  wait_gone(pid, 5000, "the unknown-protocol server to end")
  cleanup_pid(pid, pidfile)
end)

t.case("checkhealth reports a stand-in that initializes", function()
  local health = require("codetracer.health")
  local ct = require("codetracer")
  local state = require("codetracer.state")
  local pidfile = vim.fn.tempname()
  ct.setup({ cmd = standin_cmd("ok", pidfile) })
  state.conn = nil
  local reports = {}
  local orig_ok, orig_warn, orig_error, orig_start, orig_info =
    vim.health.ok, vim.health.warn, vim.health.error, vim.health.start, vim.health.info
  vim.health.start = function() end
  vim.health.ok = function(msg)
    reports[#reports + 1] = msg
  end
  vim.health.warn = function() end
  vim.health.error = function(msg)
    reports[#reports + 1] = "ERROR " .. msg
  end
  vim.health.info = function() end
  health.check()
  vim.health.ok, vim.health.warn, vim.health.error, vim.health.start, vim.health.info =
    orig_ok, orig_warn, orig_error, orig_start, orig_info
  local pid = read_pid(pidfile)
  local text = table.concat(reports, "\n")
  t.check(text:find("protocol 1", 1, true) ~= nil, "protocol reported: " .. text)
  t.check(text:find("ERROR", 1, true) == nil, "no error: " .. text)
  if pid then
    wait_gone(pid, 5000, "the health-check server to end after a successful probe")
  else
    t.check(false, "the stand-in wrote its pid")
  end
  cleanup_pid(pid, pidfile)
end)

t.case("checkhealth: initialize refused ends the probe server", function()
  local health = require("codetracer.health")
  local ct = require("codetracer")
  local state = require("codetracer.state")
  local pidfile = vim.fn.tempname()
  ct.setup({ cmd = standin_cmd("error", pidfile) })
  state.conn = nil
  local reports = {}
  local orig_error, orig_start, orig_ok, orig_warn, orig_info =
    vim.health.error, vim.health.start, vim.health.ok, vim.health.warn, vim.health.info
  vim.health.start = function() end
  vim.health.ok = function() end
  vim.health.warn = function() end
  vim.health.info = function() end
  vim.health.error = function(msg)
    reports[#reports + 1] = msg
  end
  health.check()
  vim.health.error, vim.health.start, vim.health.ok, vim.health.warn, vim.health.info =
    orig_error, orig_start, orig_ok, orig_warn, orig_info
  local pid = wait_pid(pidfile)
  local text = table.concat(reports, "\n")
  t.check(
    text:find("the pane server did not initialize:", 1, true) ~= nil,
    "the initialize failure is reported: " .. text
  )
  wait_gone(pid, 5000, "the health-check server that refused initialize to end")
  cleanup_pid(pid, pidfile)
end)

t.case("an unknown protocol that ignores shutdown still ends", function()
  local rpc = require("codetracer.rpc")
  local pidfile = vim.fn.tempname()
  local ready_calls, ready_err = 0, nil
  rpc.start(start_opts(standin_cmd("unknown_ignore", pidfile)), function(_, err)
    ready_calls = ready_calls + 1
    ready_err = err
  end)
  local pid = wait_pid(pidfile)
  t.wait_for(function()
    return ready_calls > 0
  end, 5000, "on_ready for an unknown protocol")
  t.eq(ready_calls, 1, "on_ready once")
  t.check(
    type(ready_err) == "string" and ready_err:find("protocol 99", 1, true) ~= nil,
    "the protocol error: " .. tostring(ready_err)
  )
  wait_gone(pid, 5000, "the unknown-protocol server that ignored shutdown to end")
  cleanup_pid(pid, pidfile)
end)

t.case("checkhealth leaves a running session's server alone", function()
  local health = require("codetracer.health")
  local ct = require("codetracer")
  local state = require("codetracer.state")
  local rpc = require("codetracer.rpc")
  local pidfile = vim.fn.tempname()
  local ready = false
  local conn = rpc.start(start_opts(standin_cmd("ok", pidfile)), function(c)
    ready = c ~= nil
  end)
  local pid = wait_pid(pidfile)
  t.wait_for(function()
    return ready
  end, 5000, "initialize")
  ct.setup({ cmd = standin_cmd("silent", vim.fn.tempname()) })
  state.conn = conn
  local reports = {}
  local orig_ok, orig_start, orig_error, orig_warn, orig_info =
    vim.health.ok, vim.health.start, vim.health.error, vim.health.warn, vim.health.info
  vim.health.start = function() end
  vim.health.ok = function(msg)
    reports[#reports + 1] = msg
  end
  vim.health.error = function() end
  vim.health.warn = function() end
  vim.health.info = function() end
  health.check()
  vim.health.ok, vim.health.start, vim.health.error, vim.health.warn, vim.health.info =
    orig_ok, orig_start, orig_error, orig_warn, orig_info
  t.check(pid_alive(pid), "the running session server is not stopped by checkhealth")
  t.check(table.concat(reports, "\n"):find("running:", 1, true) ~= nil, vim.inspect(reports))
  rpc.stop(conn)
  wait_gone(pid, 5000, "the session server to stop after the case")
  state.conn = nil
  cleanup_pid(pid, pidfile)
end)

t.case("stop and abandon of a missing connection are no-ops", function()
  local rpc = require("codetracer.rpc")
  local stopped = false
  rpc.stop(nil, function()
    stopped = true
  end)
  t.check(stopped, "stop(nil) still calls on_done")
  rpc.abandon(nil)
  rpc.abandon({ closed = true })
end)

t.case("a missing server binary still fails start without a child", function()
  local rpc = require("codetracer.rpc")
  local ready_calls, ready_conn, ready_err = 0, "unset", nil
  local conn = rpc.start(start_opts({ vim.fn.tempname() .. "-no-such-codetracer-tui" }), function(c, err)
    ready_calls = ready_calls + 1
    ready_conn = c
    ready_err = err
  end)
  t.eq(conn, nil, "no connection")
  t.eq(ready_calls, 1, "on_ready once")
  t.eq(ready_conn, nil, "no conn")
  t.check(type(ready_err) == "string" and ready_err:find("could not start", 1, true) ~= nil, tostring(ready_err))
end)

t.run()
