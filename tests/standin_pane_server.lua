--- A pane-server stand-in for unit tests: JSON-RPC with LSP framing on stdio,
--- no CodeTracer binary. Started as:
---   nvim --clean -u NONE -l tests/standin_pane_server.lua <mode> <pidfile> [delay_ms]
---
--- Modes:
---   error            answer `initialize` with an error, then stay alive
---   silent           never answer, stay alive
---   ok               protocol 1, answer `shutdown`, exit on `exit`
---   unknown          protocol 99, otherwise like `ok`
---   slow_shutdown    like `ok`, but answer `shutdown` after delay_ms
---   ignore_shutdown  protocol 1, never answer `shutdown`, stay alive
---   unknown_ignore   protocol 99, never answer `shutdown`, stay alive
---
--- The process stays alive after stdin closes, and leaves on SIGTERM, so a
--- test can tell a polite `shutdown` from ending the child through its handle.
--- The event loop runs throughout: a blocked `read` would keep Neovim from
--- seeing SIGTERM.

local mode = arg[1] or "ok"
local pidfile = arg[2]
local delay_ms = tonumber(arg[3] or "") or 0

if pidfile then
  local f = assert(io.open(pidfile, "w"))
  f:write(tostring(vim.fn.getpid()))
  f:close()
end

local stdin = assert(vim.uv.new_pipe(false))
local stdout = assert(vim.uv.new_pipe(false))
stdin:open(0)
stdout:open(1)

local buf = ""
local pending = {}
local closing = false

local function send(obj)
  local body = vim.json.encode(obj)
  stdout:write(("Content-Length: %d\r\n\r\n%s"):format(#body, body))
end

local function take_messages()
  while true do
    local header_end = buf:find("\r\n\r\n", 1, true)
    if not header_end then
      return
    end
    local header = buf:sub(1, header_end - 1)
    local n = tonumber(header:match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
    if not n then
      buf = buf:sub(header_end + 4)
    else
      local body_start = header_end + 4
      if #buf < body_start + n - 1 then
        return
      end
      local body = buf:sub(body_start, body_start + n - 1)
      buf = buf:sub(body_start + n)
      local ok, msg = pcall(vim.json.decode, body)
      if ok and type(msg) == "table" then
        pending[#pending + 1] = msg
      end
    end
  end
end

stdin:read_start(function(_, data)
  if data then
    buf = buf .. data
    take_messages()
  end
end)

local function handle(msg)
  local method = msg.method
  if mode == "silent" then
    return
  end
  if method == "initialize" then
    if mode == "error" then
      send({
        jsonrpc = "2.0",
        id = msg.id,
        error = { code = -32000, message = "stand-in refused initialize" },
      })
      return
    end
    local version = (mode == "unknown" or mode == "unknown_ignore") and 99 or 1
    send({
      jsonrpc = "2.0",
      id = msg.id,
      result = {
        protocolVersion = version,
        serverInfo = { name = "stand-in", version = "0" },
        capabilities = {},
      },
    })
    return
  end
  if method == "shutdown" then
    if mode == "error" or mode == "ignore_shutdown" or mode == "unknown_ignore" then
      return
    end
    local function reply()
      send({ jsonrpc = "2.0", id = msg.id, result = vim.NIL })
    end
    if mode == "slow_shutdown" and delay_ms > 0 then
      vim.defer_fn(reply, delay_ms)
    else
      reply()
    end
    return
  end
  if method == "exit" then
    if mode == "ok" or mode == "unknown" or mode == "slow_shutdown" then
      closing = true
    end
  end
end

while not closing do
  vim.wait(50, function()
    return #pending > 0 or closing
  end, 10)
  while #pending > 0 do
    local msg = table.remove(pending, 1)
    handle(msg)
  end
end

os.exit(0)
